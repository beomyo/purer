"""刮削主流程：扫描目录、并发生成缩略图/雪碧图。"""
from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import threading
import time
import unicodedata
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from dataclasses import dataclass, field

from . import compress, durations, runtime, upstream
from .aviwindow import (
    AviCodecUnsupported,
    AviWindowUnavailable,
    extract_dv_frames,
    prepare_avi_info,
)
from .cache import (
    cache_listing_with_retry,
    cleanup_stale_sprites,
    delete_cache_dir,
    delete_marker,
    delete_thumbnail,
    orphan_cache_dirs,
    marker_file_name,
    put_ensured,
    shorten_left,
    utc_stamp,
    stale_sprite_files,
    thumbnail_is_orphan,
    write_failure_marker,
)
from .console import (
    StatusBoard,
    cyan,
    dim,
    green,
    log,
    log_failure,
    log_short,
    log_success,
    progress_bar,
    red,
)
from .constants import (
    AVI_SAFE_DURATION,
    DEFAULT_UNSUPPORTED_CODECS,
    LARGE_VIDEO_BYTES,
    AVI_SAFE_POSITIONS,
    DEFAULT_MIN_VIDEO_SECONDS,
    DEFAULT_REST_MINUTES,
    DEFAULT_RUN_MINUTES,
    DEFAULT_SERVER_PAUSE_FACTOR,
    DEFAULT_SERVER_PAUSE_MINUTES,
    DEFAULT_SPRITE_MIN_DURATION,
    DEFAULT_SPRITE_MIN_SECONDS,
    DEFAULT_SPRITE_WIDTH,
    EXTRACT_TIMEOUT,
    GOOD_THUMBNAIL_BYTES,
    MAX_RETRY_TIMEOUT,
    MAX_SPRITE_BYTES,
    MIN_THUMBNAIL_BYTES,
    PROBE_TIMEOUT,
    RECORDED_FAILURES,
    SPRITE_END,
    SPRITE_QUALITIES,
    SPRITE_START,
    STALL_TIMEOUT,
    DEFAULT_SCAN_RATE,
    WINDOW_BYTES,
)
from .errors import (
    VideoError,
    VideoSkipped,
    VideoUnsupported,
    failure_label,
    is_upstream_block,
)
from .failure_report import collect_failure_details, log_failure_details
from .ffmpeg import extract_frame, probe_duration
from .httpcache import start_cache_proxy
from .mp4sprite import SpriteIndexUnavailable, prepare_sprite_index
from .mp4window import extract_frame_window
from .pacing import SpritePacer, hold_min_seconds
from .pauses import RestScheduler
from .tswindow import TsWindowUnavailable, extract_ts_frames, prepare_ts_window
from .paths import DEFAULT_FAILED
from .progress import TaskProgress, TaskTracker
from .rate import RateLimiter, ScanPacer
from .retry import retry
from .scancache import ScanCache
from .urls import (
    _url_key,
    cache_base_name,
    cache_bust,
    display_url,
    duration_from_name,
    is_avi_url,
    is_hls_url,
    is_under,
    mirror_folder,
    normalize_folder,
    parent_folder,
    quote_name,
    same_location,
    split_sprite_suffix,
    sprite_filename,
    sprite_positions,
    video_mime,
)
from .webdav import Resource, WebDav, WebDavError

# ---------------------------------------------------------------------------
# 刮削
# ---------------------------------------------------------------------------

# 「已有缩略图」集合同时在主线程（补图/清理判断）和雪碧图工作线程（写完后
# 登记）里访问；加锁保证两边看到一致的结果。
_existing_thumbnails_lock = threading.Lock()


@dataclass
class Stats:
    """本次刮削的统计。

    工作线程与终端刷新线程会同时访问，所有修改都经过 :meth:`bump` /
    :meth:`add_failure` / :meth:`counts`，避免并发下进度数字忽大忽小。
    """

    generated: int = 0
    skipped: int = 0
    skipped_failed: int = 0
    skipped_short: int = 0
    skipped_unsupported: int = 0
    failed: int = 0
    recorded: int = 0
    recorded_local: int = 0
    removed: int = 0
    folders: int = 0
    started_at: float = 0.0
    timed: int = 0
    total_seconds: float = 0.0
    failures: list[tuple[str, str]] = field(default_factory=list)
    _lock: threading.Lock = field(default_factory=threading.Lock, repr=False)

    def bump(self, **deltas: int) -> None:
        with self._lock:
            for name, delta in deltas.items():
                setattr(self, name, getattr(self, name) + delta)

    def add_failure(self, url: str, reason: str, count: int = 1) -> None:
        with self._lock:
            self.failed += count
            self.failures.append((url, reason))

    def add_elapsed(self, seconds: float) -> None:
        """记录一个实际处理的视频用时，用于动态平均（进度区和结束汇总）。

        跳过（时长不足、编码不支持）的视频不计入，平均只反映真正需要处理的视频。
        """
        if seconds < 0:
            return
        with self._lock:
            self.timed += 1
            self.total_seconds += float(seconds)

    def average_seconds(self) -> float:
        with self._lock:
            return self.total_seconds / self.timed if self.timed else 0.0

    def counts(self) -> dict[str, float | int]:
        with self._lock:
            return {
                "generated": self.generated,
                "skipped": self.skipped,
                "skipped_failed": self.skipped_failed,
                "skipped_short": self.skipped_short,
                "skipped_unsupported": self.skipped_unsupported,
                "failed": self.failed,
                "recorded": self.recorded,
                "recorded_local": self.recorded_local,
                "removed": self.removed,
                "folders": self.folders,
                "timed": self.timed,
                "average": self.total_seconds / self.timed if self.timed else 0.0,
            }


def _abort_on_server_errors(streak: int) -> None:
    """连续多个视频都是服务器 5xx 时停止本轮，避免把 115/OpenList 打到更严重的限流。"""
    log(
        red(
            f"连续 {streak} 个视频都返回服务器 5xx，可能是 115 限流/WAF 拦截或 OpenList 后端故障，"
            "已停止本轮。"
        )
    )
    log("  建议：等待一段时间后先用单次 Range 请求确认恢复，再降低 --rate / --jobs 重试。")
    runtime.run_summary = "连续服务器 5xx，已停止"
    runtime.cancel_running()


def _probe_duration_cached(
    ffprobe: str,
    url: str,
    token: str | None,
    insecure: bool,
    *,
    cache_url: str,
    cache_size: int | None,
    **kwargs,
) -> float | None:
    """读时长前先查本地缓存（按 URL + 文件大小），成功后写回。

    远程读一次时长要读索引，常见 5–10 秒；同一文件的时长不会变，重跑时直接用
    缓存可以省掉这一步。缓存文件损坏或大小变化都会自动失效。
    """
    cached = durations.get(cache_url, cache_size)
    if cached is not None:
        label = kwargs.get("label")
        log(f"  {label}：使用缓存的时长 {cached:.0f}s" if label else f"  使用缓存的时长 {cached:.0f}s")
        return cached
    value = probe_duration(ffprobe, url, token, insecure, **kwargs)
    if value is not None:
        durations.put(cache_url, cache_size, value)
    return value


def scrape_one(
    video: Resource,
    folder: str,
    mirror_dir: str,
    cache_root: str,
    cache_client: WebDav,
    ffmpeg: str,
    ffprobe: str,
    token: str | None,
    insecure: bool,
    percent: float,
    width: int,
    fallback_seconds: float,
    retries: int,
    limiter: RateLimiter,
    probe_timeout: float = PROBE_TIMEOUT,
    extract_timeout: float = EXTRACT_TIMEOUT,
    fallback_retry: bool = True,
    source_client: WebDav | None = None,
    stall_timeout: float = STALL_TIMEOUT,
    window_fallback: bool = True,
    task: TaskProgress | None = None,
    unsupported_codecs: frozenset[str] | None = None,
) -> tuple[str, float | None]:
    """生成并上传一个视频的缩略图，返回缓存文件名与时长。

    与 App 一致：一次抽帧占用该文件夹的一个限速名额；失败直接上报，
    由调用方决定是否写失败标记。

    - 只使用输入端定位（HTTP Range），不从头解码，绝不下载整个源文件。
    - 支持 HTTP Range 的服务器上，不会在输出端从头解码。
    - 超大 AVI：只读 1MB 文件头解析时长，并加 `-use_odml 0` 取帧；
      在 3/120/180/300 秒几个靠前位置里选一张非黑屏画面。
    - 封装格式用文件头（RIFF 魔数）判断，不信任扩展名：改名的 MP4 只按普通视频处理。
    - HLS（.m3u8）：播放列表本身很小，不做 Range 探测，始终读取时长；
      ffmpeg 打开列表后只拉取目标时间点附近的分片，同样不下载整个视频。
    - ffprobe 读不到时长时，文件名不带时长前缀。
    - 网络类失败由 retry() 统一再试一次，第二次使用更长的超时（上限 300 秒）。
    - 运行中定期写心跳日志；连续 stall_timeout 秒没有进展就中止该视频，
      不会让一个卡住的视频拖住整次刮削。
    """

    log(f"  {cyan('▶')} {video.name}：开始处理")
    if task is not None:
        task.set_phase("探测格式")
    avi = is_avi_url(video.url)
    hls = is_hls_url(video.url)
    range_ok = True
    # 播放列表只有几 KB，Range 探测既没有意义也会误判：直接按可定位处理
    if source_client is not None and not hls:
        range_ok = source_client.supports_range(video.url)

    # .avi 扩展名不可靠：先读文件头判断封装和编码。CUVC 等 ffmpeg 没有解码器的
    # 编码直接跳过，不要等到远程抽帧卡 75 秒；改名的 MP4 取消 AVI 标记。
    avi_info = None
    if avi and range_ok and source_client is not None and video.size:
        try:
            avi_info = prepare_avi_info(
                source_client, video.url, video.size, unsupported_codecs
            )
        except AviCodecUnsupported as exc:
            raise VideoUnsupported(str(exc), codec=exc.codec) from exc
        except AviWindowUnavailable as exc:
            if getattr(exc, "not_avi", False):
                avi = False
                log(f"  {video.name}：扩展名是 .avi，但封装不是 AVI，改用普通方式取帧")
        except VideoError:
            # 上游读取失败：后面的正常流程会再次请求并给出完整分类
            pass

    # 地址带查询参数：IDM 等下载器按扩展名接管 .ts/.avi/.mp4 请求时就会放行
    remote_url = cache_bust(video.url)
    ffmpeg_token = token
    # 缩略图模式也走本地 Range 代理：ffprobe/ffmpeg 的上游读取统一经过
    # httpcache 的全局 1 路限速，重复的头部/尾部索引只读一次。
    frame_proxy = None
    if source_client is not None and video.size and range_ok and not hls:
        try:
            frame_proxy = start_cache_proxy(source_client, video.url, video.size)
            remote_url = cache_bust(frame_proxy.url)
            log(f"  {video.name}：使用本地 Range 缓存代理（上游读取统一限速）")
        except Exception as exc:  # noqa: BLE001
            log(f"  {video.name}：本地缓存代理启动失败（{exc}），直接远程读取")
            frame_proxy = None
            remote_url = cache_bust(video.url)

    def grab_frame(position: float, timeout: float, label: str) -> bytes:
        """抽一帧；经过本地代理时把上游真实失败（5xx/403 等）还原出来。

        代理已经回了 206、读一半才断开时，ffmpeg 只看到 I/O 错误；真实原因
        记录在代理里，按它分类才能触发 5xx 暂停/认证提示。
        """
        version = frame_proxy.error_version() if frame_proxy is not None else 0
        try:
            return extract_frame(
                ffmpeg,
                remote_url,
                position,
                width,
                ffmpeg_token,
                insecure,
                timeout=timeout,
                seek_modes=(True,),
                label=label,
                stall_timeout=stall_timeout,
                task=task,
                force_avi=avi,
            )
        except VideoError as exc:
            upstream_error = (
                frame_proxy.error_since(version) if frame_proxy is not None else None
            )
            if upstream_error is None or not is_upstream_block(upstream_error):
                raise
            context = dict(exc.context)
            context["upstream_error"] = str(upstream_error)
            context["upstream_reason"] = upstream_error.reason
            raise VideoError(
                upstream_error.reason,
                f"本地缓存代理读取上游失败：{upstream_error}",
                retryable=upstream_error.reason not in ("auth", "notfound"),
                phase=exc.phase or "抽帧",
                context=context,
            ) from exc

    attempt_no = 0
    probe_done = False
    duration: float | None = None
    probe_error: VideoError | None = None
    header_duration = False

    def remote() -> tuple[bytes, float | None]:
        nonlocal attempt_no, probe_done, duration, probe_error, header_duration, avi
        attempt_no += 1
        limiter.wait(folder)
        current_extract_timeout = min(extract_timeout * (2 ** (attempt_no - 1)), MAX_RETRY_TIMEOUT)
        current_probe_timeout = min(probe_timeout * (2 ** (attempt_no - 1)), MAX_RETRY_TIMEOUT)
        if attempt_no > 1:
            log(f"  {video.name}：第 {attempt_no} 次尝试，抽帧超时上限 {current_extract_timeout:g}s")

        if not probe_done:
            if task is not None:
                task.set_phase("读时长")
            header_value: float | None = None
            name_duration = duration_from_name(video.name)
            if name_duration is not None and not avi and range_ok:
                # 预处理过的视频把时长写在文件名里：直接用，省掉一次远程读时长。
                # .avi 例外：扩展名可能不准，仍要读文件头顺便确认封装格式；
                # 服务器不支持 Range 时也不用：此时按时长跳到 80% 会顺序读整个大文件。
                duration = name_duration
                log(f"  {video.name}：文件名带时长 {name_duration:.0f}s，跳过读时长")
            else:
                if avi and range_ok and source_client is not None and hasattr(source_client, "probe_avi_duration"):
                    header_reader = getattr(source_client, "probe_avi_header", None)
                    if avi_info is not None and avi_info.duration:
                        real_avi, header_value = True, avi_info.duration
                    elif header_reader is not None:
                        with upstream.UPSTREAM_LIMIT:
                            real_avi, header_value = header_reader(video.url)
                    else:
                        with upstream.UPSTREAM_LIMIT:
                            real_avi, header_value = True, source_client.probe_avi_duration(video.url)
                    if not real_avi:
                        # 扩展名是 .avi，但封装不是 AVI：AVI 专属参数会失效，按普通视频处理
                        avi = False
                        header_value = None
                        log(f"  {video.name}：扩展名是 .avi，但封装不是 AVI，改用普通方式取帧")
                if header_value is not None:
                    duration = header_value
                    header_duration = True
                    log(f"  {video.name}：从 AVI 文件头读取时长 {header_value:.0f}s")
                elif range_ok:
                    try:
                        duration = _probe_duration_cached(
                            ffprobe,
                            remote_url,
                            ffmpeg_token,
                            insecure,
                            cache_url=video.url,
                            cache_size=video.size,
                            timeout=current_probe_timeout,
                            label=f"{video.name} 读时长",
                            stall_timeout=stall_timeout,
                            task=task,
                            force_avi=avi,
                        )
                    except VideoError as exc:
                        # 卡死（不可重试）直接放弃远端读取：马上改走局部窗口兜底，
                        # 不必再花一个卡死周期去尝试抽帧。
                        if (
                            runtime.cancel_event.is_set()
                            or not exc.retryable
                            or exc.reason in ("notfound", "auth")
                            or not fallback_retry
                        ):
                            raise
                        probe_error = exc
                        duration = None
                else:
                    duration = None
            probe_done = True

        safe_avi = (
            avi
            and range_ok
            and (header_duration or duration is None or (duration is not None and duration > AVI_SAFE_DURATION))
        )

        def safe_avi_frame(timeout: float) -> bytes:
            if task is not None:
                task.set_phase("抽帧")
            positions: list[float] = []
            for position in (fallback_seconds, *AVI_SAFE_POSITIONS):
                if position in positions:
                    continue
                if duration is not None and position >= duration - 1:
                    continue
                positions.append(position)
            if not positions:
                # 视频比所有候选位置都短：取靠中间的位置，绝不能落到文件末尾之后（那样取不到任何帧）
                positions = [max(0.0, (duration - 0.5) / 2) if duration else fallback_seconds]
            candidates: list[tuple[float, bytes]] = []
            errors: list[VideoError] = []
            for position in positions:
                if runtime.cancel_event.is_set():
                    raise VideoError("timeout", "已取消")
                limiter.wait(folder)
                try:
                    jpeg = grab_frame(
                        position, timeout, f"{video.name} 抽帧 {position:g}s"
                    )
                except VideoError as exc:
                    errors.append(exc)
                    continue
                candidates.append((position, jpeg))
                if len(jpeg) >= GOOD_THUMBNAIL_BYTES:
                    log(f"  {video.name}：在 {position:g}s 取到画面")
                    return jpeg
            if candidates:
                position, best = max(candidates, key=lambda item: len(item[1]))
                if len(best) >= MIN_THUMBNAIL_BYTES:
                    log(f"  {video.name}：使用 {position:g}s 的画面")
                    return best
                # 有候选但都像黑屏；如果某个位置是超时，留给上层重试
                transient = next(
                    (e for e in errors if e.reason in ("timeout", "server", "ratelimited")), None
                )
                if transient is not None:
                    raise transient
                raise VideoError(
                    "noframe",
                    "只取到黑屏/空白画面",
                    phase="抽帧",
                    context={"url": video.url, "avi_positions": positions},
                )
            if errors:
                for reason in ("timeout", "server", "ratelimited", "unknown", "noframe", "notfound", "auth"):
                    for error in errors:
                        if error.reason == reason:
                            raise error
            raise VideoError(
                "noframe",
                "没有取到画面",
                phase="抽帧",
                context={"url": video.url, "avi_positions": positions},
            )

        if safe_avi:
            try:
                jpeg = safe_avi_frame(current_extract_timeout)
            except VideoError as exc:
                if runtime.cancel_event.is_set():
                    raise
                if probe_error is not None:
                    context = dict(exc.context)
                    context["probe_error"] = {
                        "reason": probe_error.reason,
                        "message": str(probe_error),
                        "context": probe_error.context,
                    }
                    merged = VideoError(
                        exc.reason,
                        f"读取视频时长失败（{probe_error}）；{exc}",
                        retryable=exc.retryable,
                        phase="抽帧",
                        context=context,
                    )
                    merged.attempts = exc.attempts
                    raise merged from exc
                raise
            if probe_error is not None:
                log(f"  {video.name}：读取时长失败（{probe_error}），已用靠前位置取帧")
            return jpeg, duration

        timestamp = duration * percent / 100.0 if duration and duration > 0 else fallback_seconds
        if task is not None:
            task.set_phase("抽帧")
        if duration is not None:
            log(f"  {video.name}：时长 {duration:.0f}s · 取帧位置 {timestamp:.0f}s（{percent:g}%）")
        else:
            log(f"  {video.name}：未读到时长 · 取帧位置 {fallback_seconds:g}s")
        try:
            jpeg = grab_frame(
                timestamp,
                current_extract_timeout,
                f"{video.name} 抽帧 {timestamp:.0f}s",
            )
        except VideoError as exc:
            if runtime.cancel_event.is_set():
                raise
            can_retry_near_start = (
                fallback_retry
                and timestamp > fallback_seconds + 0.01
                and exc.reason in ("timeout", "server", "ratelimited", "unknown", "noframe")
            )
            if can_retry_near_start:
                try:
                    jpeg = grab_frame(
                        fallback_seconds,
                        current_extract_timeout,
                        f"{video.name} 抽帧 {fallback_seconds:g}s（兜底）",
                    )
                    log(f"  {video.name}：目标位置抽帧失败，改用 {fallback_seconds:g}s 位置成功")
                except VideoError as retry_exc:
                    if runtime.cancel_event.is_set():
                        raise retry_exc
                    detail = f"抽帧失败（{exc}）；开头重试失败（{retry_exc}）"
                    if probe_error is not None:
                        detail = f"读取视频时长失败（{probe_error}）；" + detail
                    # 目标位置没有画面时，开头兜底也失败才判断为永久失败；
                    # 如果兜底是网络/服务器错误，保留那个临时原因，避免误写永久标记。
                    reason = exc.reason
                    if reason in ("unknown", "noframe"):
                        reason = retry_exc.reason
                    context = dict(retry_exc.context)
                    context["first_attempt"] = {
                        "reason": exc.reason,
                        "message": str(exc),
                        "context": exc.context,
                    }
                    if probe_error is not None:
                        context["probe_error"] = {
                            "reason": probe_error.reason,
                            "message": str(probe_error),
                            "context": probe_error.context,
                        }
                    merged = VideoError(
                        reason,
                        detail,
                        retryable=exc.retryable and retry_exc.retryable,
                        phase="抽帧",
                        context=context,
                    )
                    merged.attempts = retry_exc.attempts
                    raise merged from retry_exc
            else:
                if probe_error is not None:
                    context = dict(exc.context)
                    context["probe_error"] = {
                        "reason": probe_error.reason,
                        "message": str(probe_error),
                        "context": probe_error.context,
                    }
                    merged = VideoError(
                        exc.reason,
                        f"读取视频时长失败（{probe_error}）；抽帧失败（{exc}）",
                        retryable=exc.retryable,
                        phase="抽帧",
                        context=context,
                    )
                    merged.attempts = exc.attempts
                    raise merged from exc
                raise
        if probe_error is not None:
            log(f"  {video.name}：读取时长失败（{probe_error}），已用 {fallback_seconds:g}s 位置取帧")
        return jpeg, duration

    try:
        try:
            jpeg, duration = retry(f"抽帧 {video.name}", retries, remote)
        except VideoError as exc:
            # 只有「卡死」（不可重试的超时）才走局部窗口兜底；
            # 404、认证失败、无法解码等换一种读法也不会成功。
            if not window_fallback or source_client is None or exc.reason != "timeout" or exc.retryable:
                raise
            log(
                f"  {video.name}：远端读取卡住，改用局部窗口补图"
                f"（只读索引和 {percent:g}% 附近约 {WINDOW_BYTES // 1048576}MB）"
            )
            started = time.monotonic()
            try:
                jpeg, duration = extract_frame_window(
                    ffmpeg,
                    source_client,
                    video.url,
                    percent,
                    width,
                    timeout=extract_timeout,
                    label=f"{video.name} 本地窗口",
                    task=task,
                    file_size=video.size,
                )
            except VideoError as fallback_error:
                log(f"  {video.name}：局部窗口补图失败（{fallback_error}），保留原失败原因")
                exc.context.setdefault(
                    "window_fallback",
                    {
                        "reason": fallback_error.reason,
                        "message": str(fallback_error),
                        "context": fallback_error.context,
                    },
                )
                raise exc from fallback_error
            log(f"  {video.name}：局部窗口取帧成功（用时 {time.monotonic() - started:.1f}s）")
    finally:
        if frame_proxy is not None:
            frame_proxy.close()
    jpeg = compress.optimize_jpeg(jpeg)
    filename = cache_base_name(video.name, duration) + ".jpg"
    file_url = normalize_folder(mirror_dir) + quote_name(filename)
    if task is not None:
        task.set_phase("上传")
        task.begin(filename)

    def upload() -> None:
        if runtime.cancel_event.is_set():
            raise VideoError("timeout", "已取消")
        try:
            put_ensured(cache_client, file_url, jpeg, "image/jpeg", cache_root)
        except WebDavError as exc:
            raise VideoError(
                "upload",
                f"上传缩略图失败：{exc}",
                phase="上传",
                context={"url": file_url, "size": len(jpeg), "http_status": exc.status},
            ) from exc

    retry(f"上传 {filename}", retries, upload)
    return filename, duration


def compose_sprite(
    ffmpeg: str,
    frames: list[bytes],
    cols: int,
    rows: int,
    max_bytes: int = MAX_SPRITE_BYTES,
) -> bytes:
    """用本地 ffmpeg 把多帧 JPEG 拼成一张雪碧图（不引入额外依赖）。

    先用质量 3 拼图；超过 max_bytes（默认 1MB）时依次降质量，仍超出再按比例
    缩小整张图。App 只需按列/行均分实际图片尺寸，不需要在文件名里记录尺寸。
    """
    tmpdir = tempfile.mkdtemp(prefix="purer-sprite-")
    try:
        for index, data in enumerate(frames, 1):
            with open(os.path.join(tmpdir, f"f{index:03d}.jpg"), "wb") as fh:
                fh.write(data)
        output = os.path.join(tmpdir, "sprite.jpg")
        tile = f"tile={cols}x{rows}:margin=0:padding=0"

        def encode(quality: int, scale: float | None = None) -> bytes:
            vf = tile
            if scale is not None and scale < 1:
                vf += f",scale=trunc(iw*{scale:.3f}/2)*2:trunc(ih*{scale:.3f}/2)*2"
            cmd = [
                ffmpeg,
                "-hide_banner",
                "-loglevel",
                "error",
                "-nostdin",
                "-y",
                "-framerate",
                "1",
                "-start_number",
                "1",
                "-i",
                os.path.join(tmpdir, "f%03d.jpg"),
                "-vf",
                vf,
                "-frames:v",
                "1",
                "-q:v",
                str(quality),
                output,
            ]
            proc = subprocess.run(cmd, capture_output=True, timeout=120)
            if proc.returncode != 0 or not os.path.exists(output):
                detail = (proc.stderr or b"").decode("utf-8", "replace").strip()
                raise VideoError(
                    "noframe",
                    "拼接雪碧图失败：" + (detail[:300] or f"exit {proc.returncode}"),
                )
            with open(output, "rb") as fh:
                data = fh.read()
            if not data.startswith(b"\xff\xd8"):
                raise VideoError(
                    "noframe",
                    "拼接雪碧图没有返回 JPEG",
                    phase="拼接",
                )
            return data

        limit_kb = max_bytes // 1024
        best = b""
        for quality in SPRITE_QUALITIES:
            data = encode(quality)
            if not best or len(data) < len(best):
                best = data
            if len(data) <= max_bytes:
                if quality != SPRITE_QUALITIES[0]:
                    log(f"  雪碧图超过 {limit_kb}KB，已降质量到 q={quality}（{len(data) // 1024}KB）")
                return data

        # 质量降到最低仍超出：按面积比例缩小整张图，再试几次
        ratio = 0.8
        while ratio >= 0.05:
            data = encode(8, ratio)
            if len(data) < len(best):
                best = data
            if len(data) <= max_bytes:
                log(
                    f"  雪碧图超过 {limit_kb}KB，已缩小到 {ratio:.0%}"
                    f"（{len(data) // 1024}KB）"
                )
                return data
            ratio *= 0.8
        log(f"  雪碧图压缩后仍有 {len(best) // 1024}KB（上限 {limit_kb}KB）")
        return best
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


def _encode_thumbnail(ffmpeg: str, image: bytes, vf: str, phase: str) -> bytes:
    """用本地 ffmpeg 把一张 JPEG 处理成缩略图。

    stdin/stdout 走管道，不落临时文件；-nostdin 避免后台运行时去读终端输入。
    """
    cmd = [
        ffmpeg,
        "-hide_banner",
        "-loglevel",
        "error",
        "-nostdin",
        "-y",
        "-i",
        "pipe:0",
        "-vf",
        vf,
        "-frames:v",
        "1",
        "-q:v",
        "3",
        "-f",
        "mjpeg",
        "pipe:1",
    ]
    try:
        proc = subprocess.run(cmd, input=image, capture_output=True, timeout=60)
    except subprocess.TimeoutExpired as exc:
        raise VideoError("timeout", f"{phase}超时", phase=phase) from exc
    if proc.returncode != 0 or not proc.stdout:
        detail = (proc.stderr or b"").decode("utf-8", "replace").strip()
        raise VideoError(
            "noframe",
            f"{phase}失败：" + (detail[:300] or f"exit {proc.returncode}"),
            phase=phase,
        )
    if not proc.stdout.startswith(b"\xff\xd8"):
        raise VideoError("noframe", f"{phase}没有返回 JPEG", phase=phase)
    return proc.stdout


def scale_thumbnail(ffmpeg: str, frame: bytes, width: int) -> bytes:
    """把一帧 JPEG 缩放到缩略图模式的尺寸（最长边不超过 width，与远程抽帧一致）。"""
    vf = f"scale={width}:{width}:force_original_aspect_ratio=decrease,format=yuvj420p"
    return _encode_thumbnail(ffmpeg, frame, vf, "缩放缩略图")


def sprite_last_cell(
    ffmpeg: str, sprite: bytes, cols: int, rows: int, width: int | None = None
) -> bytes:
    """从雪碧图裁出最后一个格子（右下角），作为普通缩略图。

    按列/行均分图片尺寸，与 App 解析雪碧图的方式一致，不依赖图片的实际像素值
    （雪碧图超限时会被整体缩小，单格尺寸并不固定）；width 不为空时顺便缩放到
    缩略图模式的尺寸。
    """
    if cols < 1 or rows < 1:
        raise VideoError("noframe", "雪碧图行列参数无效", phase="裁缩略图")
    # 最后一帧在 tile 拼图的右下角；按列/行均分，并让右/下边缘对齐整张图
    # （雪碧图可能被整体缩放到不能整除的尺寸）
    vf = (
        f"crop=trunc(iw/{cols}):trunc(ih/{rows}):"
        f"iw-trunc(iw/{cols}):ih-trunc(ih/{rows})"
    )
    if width and width > 0:
        vf += f",scale={width}:{width}:force_original_aspect_ratio=decrease"
    vf += ",format=yuvj420p"
    return _encode_thumbnail(ffmpeg, sprite, vf, "裁缩略图")


def thumbnail_name_for_sprite(sprite_name: str) -> str | None:
    """雪碧图文件名对应的普通缩略图文件名：去掉 `~列x行` 后缀，时长前缀不变。"""
    base, grid = split_sprite_suffix(
        sprite_name[:-4] if sprite_name.lower().endswith(".jpg") else sprite_name
    )
    if grid is None:
        return None
    return base + ".jpg"


def backfill_thumbnail_from_sprite(
    ffmpeg: str,
    cache_client: WebDav,
    sprite: Resource,
    cache_root: str,
    retries: int,
    limiter: RateLimiter,
    folder: str,
    width: int,
    label: str,
) -> bool:
    """已有雪碧图但没有普通缩略图：下载雪碧图，裁最后一格上传为缩略图。

    旧版雪碧图模式只写雪碧图；雪碧图文件名里的时长前缀和目录都可以直接复用，
    补出来的缩略图与普通模式生成的缩略图同名，App 能直接识别。不需要重新读视频。
    """
    name = sprite.name
    _, grid = split_sprite_suffix(name[:-4] if name.lower().endswith(".jpg") else name)
    if grid is None:
        return False
    thumb_name = thumbnail_name_for_sprite(name)
    if thumb_name is None:
        return False
    folder_url = sprite.url.rsplit("/", 1)[0]
    thumb_url = folder_url + "/" + quote_name(thumb_name)

    def download() -> bytes:
        limiter.wait(folder)
        with upstream.UPSTREAM_LIMIT:
            return cache_client.get_bytes(sprite.url)

    def upload(data: bytes) -> None:
        put_ensured(cache_client, thumb_url, data, "image/jpeg", cache_root)

    try:
        sheet = retry(f"下载雪碧图 {label}", retries, download)
        data = sprite_last_cell(ffmpeg, sheet, grid[0], grid[1], width)
        data = compress.optimize_jpeg(data)
        retry(f"上传缩略图 {label}", retries, lambda: upload(data))
    except Exception as exc:  # noqa: BLE001 - 补缩略图是顺手的事，失败不能中断扫描
        log(f"  {label}：从雪碧图补缩略图失败（{exc}），下次运行再试")
        return False
    log(f"  {label}：已从雪碧图补上缩略图（取最后一帧，{len(data) // 1024}KB）")
    return True


def scrape_one_sprite(
    video: Resource,
    folder: str,
    mirror_dir: str,
    cache_root: str,
    cache_client: WebDav,
    ffmpeg: str,
    ffprobe: str,
    token: str | None,
    insecure: bool,
    cols: int,
    rows: int,
    cell_width: int,
    retries: int,
    limiter: RateLimiter,
    probe_timeout: float = PROBE_TIMEOUT,
    extract_timeout: float = EXTRACT_TIMEOUT,
    source_client: WebDav | None = None,
    stall_timeout: float = STALL_TIMEOUT,
    min_duration: float = DEFAULT_SPRITE_MIN_DURATION,
    min_seconds: float = DEFAULT_SPRITE_MIN_SECONDS,
    sprite_index: bool = True,
    sprite_window: bool = True,
    unsupported_codecs: frozenset[str] | None = None,
    thumb_width: int | None = None,
    existing_thumbnails: set[str] | None = None,
    task: TaskProgress | None = None,
    pending_thumb: list[str] | None = None,
) -> tuple[str, float | None]:
    """生成雪碧图并上传，返回缓存文件名与时长。

    pending_thumb 不为空时，如果随附的普通缩略图上传失败，会把文件名记进去；
    调用方据此不把该文件夹记为「已完成」，下次运行会从雪碧图补缩略图。

    与普通缩略图唯一的区别是取帧次数：在视频 10%–95% 区间内均匀取 cols*rows 个
    时间点（含两端）。优先走 MP4 索引快速路径：只读一次 moov，按样本表只取每帧
    真正需要的字节，再拼成稀疏本地文件在本地抽帧；格式不支持或索引不完整时退回
    逐帧远程读取（每帧仍然只做输入端定位，不会顺序读取整个文件）。
    时长不超过 min_duration（默认 300 秒）的视频主动跳过，不计入失败。
    min_seconds 控制节奏：每个视频至少处理这么久（默认 75 秒），各帧的上游读取
    按时间均匀铺开；本来就超过这个时长的视频不会额外等待。0 表示关闭。
    """
    count = cols * rows
    # 节奏从视频开始处理时计时；下面的索引/文件头读取花掉的时间会让后面的
    # 时间点自然顺延，帧本身仍按绝对时间均匀发出。
    pacer = SpritePacer(count, min_seconds)
    pace_note = (
        f"，每 {pacer.interval():.1f}s 一帧、至少 {min_seconds:g}s"
        if pacer.enabled
        else ""
    )
    log(
        f"  {cyan('▶')} {video.name}：开始生成雪碧图（{cols}x{rows}，{count} 帧{pace_note}）"
    )
    large_video = bool(video.size and video.size >= LARGE_VIDEO_BYTES)
    if large_video:
        log(
            f"  {video.name}：文件 {video.size / 1_000_000_000:.1f}GB ≥ 8GB，"
            "本地解码改为串行（避免大视频把 CPU 打满卡死）"
        )
    if task is not None:
        task.set_phase("探测格式")
    avi = is_avi_url(video.url)
    hls = is_hls_url(video.url)
    range_ok = True
    if source_client is not None and not hls:
        range_ok = source_client.supports_range(video.url)
    if not range_ok:
        # 不支持 Range 时每次取帧都会从头顺序读，N 帧等于读 N 遍，不能这么做
        raise VideoError(
            "timeout",
            "服务器不支持 Range，雪碧图需要多次定位读取",
            phase="探测格式",
            context={"url": video.url},
        )

    # 预处理过的视频把时长写在文件名里：直接采用，后面可以省掉读索引/ffprobe
    name_duration = duration_from_name(video.name)
    if name_duration is not None and min_duration > 0 and name_duration <= min_duration:
        # 短片：不读索引、不 ffprobe，连 TS/AVI 探测都省掉
        raise VideoSkipped(
            f"时长 {name_duration:.0f}s 未超过雪碧图下限 {min_duration:g}s",
            duration=name_duration,
        )
    duration: float | None = name_duration
    frames: list[bytes] | None = None

    # ---- TS/M2TS：先花 4KB 判断是不是 TS，是的话跳过 MP4 索引 ----
    ts_packet: int | None = None
    if (
        sprite_window
        and source_client is not None
        and bool(video.size)
        and not avi
        and not hls
    ):
        try:
            ts_packet = prepare_ts_window(source_client, video.url, video.size)
        except VideoError as exc:
            # 上游被 WAF/限流拦截时，后面的索引和逐帧读取也会同样失败：
            # 直接上报，让连续 5xx 的保护生效，不要换条路径再打一轮请求。
            if runtime.cancel_event.is_set() or is_upstream_block(exc):
                raise
            ts_packet = None

    # ---- AVI：读 256KB 头部判断编码（DV 可走快速路径，CUVC 直接失败） ----
    avi_info = None
    avi_codec_error: AviCodecUnsupported | None = None
    if (
        sprite_window
        and source_client is not None
        and bool(video.size)
        and avi
        and not hls
    ):
        try:
            avi_info = prepare_avi_info(
                source_client,
                video.url,
                video.size,
                unsupported_codecs,
            )
        except AviCodecUnsupported as exc:
            avi_codec_error = exc
        except AviWindowUnavailable as exc:
            avi_info = None
            if getattr(exc, "not_avi", False):
                # 扩展名是 .avi，但文件头不是 AVI（多半是改名的 MP4）：
                # 取消 AVI 标记，让下面的 MP4 索引快速路径继续尝试。
                avi = False
                log(f"  {video.name}：扩展名是 .avi，但封装不是 AVI，改用普通方式取帧")
        except VideoError as exc:
            if runtime.cancel_event.is_set() or is_upstream_block(exc):
                raise
            avi_info = None

    # ---- 优先：MP4 索引快速路径（读一次索引，只取各帧所需的字节） ----
    index_error: str | None = None
    index_ready = (
        sprite_index
        and ts_packet is None
        and source_client is not None
        and bool(video.size)
        and not avi
        and not hls
    )
    if index_ready:
        try:
            index = prepare_sprite_index(source_client, video.url, video.size, task=task)
            duration = index.duration
            durations.put(video.url, video.size, duration)
            if min_duration > 0 and duration <= min_duration:
                raise VideoSkipped(
                    f"时长 {duration:.0f}s 未超过雪碧图下限 {min_duration:g}s",
                    duration=duration,
                )
            log(
                f"  {video.name}：时长 {duration:.0f}s · 已读取 MP4 索引，"
                "只取各帧所需数据后在本地抽帧"
            )
            frames = index.frames(
                ffmpeg,
                source_client,
                video.url,
                count,
                cell_width,
                folder,
                limiter,
                extract_timeout=extract_timeout,
                serial=large_video,
                task=task,
                pacer=pacer,
            )
        except VideoSkipped:
            raise
        except SpriteIndexUnavailable as exc:
            index_error = str(exc)
        except VideoError as exc:
            if runtime.cancel_event.is_set() or is_upstream_block(exc):
                # 服务器错误/认证失败：退回逐帧远程读取只会把请求打得更密，
                # 结果仍然是 5xx。原样上报，交给连续 5xx 的保护。
                raise
            index_error = str(exc)
        if index_error is not None:
            log(f"  {video.name}：MP4 索引快速路径不可用（{index_error}），改用远程抽帧")
            frames = None
            duration = name_duration

    # ---- 兜底：逐帧远程读取（行为与旧版一致） ----
    if (
        duration is None
        and avi
        and source_client is not None
        and hasattr(source_client, "probe_avi_header")
    ):
        real_avi, header_value = source_client.probe_avi_header(video.url)
        if real_avi:
            duration = header_value
            if duration:
                durations.put(video.url, video.size, duration)
        else:
            # 关闭快速路径时才会走到这里：.avi 实际不是 AVI，后面不要再加 AVI 参数
            avi = False
            log(f"  {video.name}：扩展名是 .avi，但封装不是 AVI，改用普通方式取帧")
    if duration is None:
        if task is not None:
            task.set_phase("读时长")

        def probe() -> float | None:
            return _probe_duration_cached(
                ffprobe,
                cache_bust(video.url),
                token,
                insecure,
                cache_url=video.url,
                cache_size=video.size,
                timeout=probe_timeout,
                label=f"{video.name} 读时长",
                stall_timeout=stall_timeout,
                task=task,
                force_avi=avi,
            )

        duration = retry(f"雪碧图 {video.name} 读时长", retries, probe)
    if not duration or duration <= 0:
        raise VideoError(
            "noframe",
            "雪碧图需要视频时长，但读取时长失败",
            phase="读时长",
            context={"url": video.url},
        )
    if min_duration > 0 and duration <= min_duration:
        # 主动跳过，不算失败：既不写失败标记，也不写本地失败记录。
        raise VideoSkipped(
            f"时长 {duration:.0f}s 未超过雪碧图下限 {min_duration:g}s",
            duration=duration,
        )

    interval = duration * (SPRITE_END - SPRITE_START) / max(1, count - 1)
    if frames is None and ts_packet is not None and source_client is not None and video.size:
        ts_error: str | None = None
        try:
            log(f"  {video.name}：TS 窗口快速路径（包长 {ts_packet} 字节）")
            frames = extract_ts_frames(
                ffmpeg,
                source_client,
                video.url,
                video.size,
                duration,
                count,
                cell_width,
                ts_packet,
                folder,
                limiter,
                extract_timeout=extract_timeout,
                serial=large_video,
                task=task,
                pacer=pacer,
            )
        except TsWindowUnavailable as exc:
            ts_error = str(exc)
        except VideoError as exc:
            if runtime.cancel_event.is_set() or is_upstream_block(exc):
                raise
            ts_error = str(exc)
        if ts_error is not None:
            log(f"  {video.name}：TS 窗口快速路径不可用（{ts_error}），改用远程抽帧")
            frames = None

    if frames is None and avi_codec_error is not None:
        # 不支持编码：主动跳过，不计失败，也别再去远程按 75 秒卡死
        raise VideoUnsupported(str(avi_codec_error), codec=avi_codec_error.codec)
    if frames is None and avi_info is not None and source_client is not None and video.size:
        avi_error: str | None = None
        try:
            log(f"  {video.name}：AVI(DV) 快速路径（{avi_info.chunk_id.decode('ascii', 'replace')} 定长帧）")
            frames = extract_dv_frames(
                ffmpeg,
                source_client,
                video.url,
                video.size,
                duration,
                count,
                cell_width,
                avi_info,
                folder,
                limiter,
                extract_timeout=extract_timeout,
                serial=large_video,
                task=task,
                pacer=pacer,
            )
        except AviWindowUnavailable as exc:
            avi_error = str(exc)
        except VideoError as exc:
            if runtime.cancel_event.is_set() or is_upstream_block(exc):
                raise
            avi_error = str(exc)
        if avi_error is not None:
            log(f"  {video.name}：AVI(DV) 快速路径不可用（{avi_error}），改用远程抽帧")
            frames = None

    if frames is None:
        positions = sprite_positions(duration, count)
        log(
            f"  {video.name}：时长 {duration:.0f}s · 在 10%–95% 区间每 {interval:.1f}s 取一帧 · "
            f"单格上限 {cell_width}px"
        )
        remote_url = video.url
        frame_proxy = None
        if sprite_window and source_client is not None and video.size:
            try:
                frame_proxy = start_cache_proxy(source_client, video.url, video.size)
                remote_url = frame_proxy.url
                log(f"  {video.name}：使用本地 Range 缓存代理（重复索引读取不再请求上游）")
            except Exception as exc:  # noqa: BLE001
                log(f"  {video.name}：本地缓存代理启动失败（{exc}），直接远程抽帧")
                frame_proxy = None
        frames = []
        if task is not None:
            task.set_phase("取帧", steps=count)
        try:
            for index, position in enumerate(positions, 1):
                if runtime.cancel_event.is_set():
                    raise VideoError("timeout", "已取消", phase="取帧")
                if task is not None:
                    task.advance(index, count)
                # 每帧一次时间点；重试不再额外等待
                pacer.wait()

                def grab(position: float = position, index: int = index) -> bytes:
                    limiter.wait(folder)
                    version = frame_proxy.error_version() if frame_proxy is not None else 0
                    try:
                        return extract_frame(
                            ffmpeg,
                            cache_bust(remote_url),
                            position,
                            cell_width,
                            token,
                            insecure,
                            timeout=extract_timeout,
                            seek_modes=(True,),
                            label=f"{video.name} 第 {index}/{count} 帧",
                            stall_timeout=stall_timeout,
                            task=task,
                            force_avi=avi,
                        )
                    except VideoError as exc:
                        # 代理已经回了 206、取到中途才断开时，ffmpeg 只看到
                        # “Input/output error”。真实原因是代理记下的上游失败
                        # （HTTP 500/403 等），按它分类，别当成未知错误继续重试。
                        upstream_error = (
                            frame_proxy.error_since(version)
                            if frame_proxy is not None
                            else None
                        )
                        if upstream_error is None or not is_upstream_block(upstream_error):
                            raise
                        context = dict(exc.context)
                        context["upstream_error"] = str(upstream_error)
                        context["upstream_reason"] = upstream_error.reason
                        raise VideoError(
                            upstream_error.reason,
                            f"本地缓存代理读取上游失败：{upstream_error}",
                            retryable=upstream_error.reason not in ("auth", "notfound"),
                            phase=exc.phase or "抽帧",
                            context=context,
                        ) from exc

                try:
                    frames.append(retry(f"雪碧图 {video.name} 第 {index}/{count} 帧", retries, grab))
                except VideoError as exc:
                    exc.context.setdefault("frame_index", index)
                    exc.context.setdefault("frame_count", count)
                    exc.context.setdefault("frame_position", round(position, 3))
                    replaced = None
                    if exc.reason == "noframe":
                        # 95% 的位置可能已经越过视频轨的最后一帧（容器/文件名时长
                        # 往往比视频轨长，片尾可能只有音频）。依次往前退一/两/三帧
                        # 重取；还不行就复用上一帧，不让一格没画面作废整个雪碧图。
                        for step in (1, 2, 3):
                            fallback = position - interval * step
                            if fallback < positions[0] - 0.01:
                                break
                            pacer.wait()
                            try:
                                replaced = retry(
                                    f"雪碧图 {video.name} 第 {index}/{count} 帧"
                                    f"（回退 {fallback:.1f}s）",
                                    retries,
                                    lambda pos=fallback: grab(pos, index),
                                )
                            except VideoError as fallback_error:
                                if runtime.cancel_event.is_set() or is_upstream_block(fallback_error):
                                    raise
                                continue
                            log(
                                f"  {video.name}：第 {index}/{count} 帧在 {position:.1f}s "
                                f"没有画面，改用 {fallback:.1f}s"
                            )
                            break
                        if replaced is None and frames:
                            replaced = frames[-1]
                            log(
                                f"  {video.name}：第 {index}/{count} 帧在 {position:.1f}s "
                                "及其前方都没有画面，用上一帧代替"
                            )
                    if replaced is not None:
                        frames.append(replaced)
                        continue
                    # 卡死（不可重试）立即放弃整个雪碧图，不再为后面每一帧重复等超时
                    if exc.reason in ("notfound", "auth", "noframe") or not exc.retryable:
                        raise
                    wrapped = VideoError(
                        exc.reason,
                        f"第 {index}/{count} 帧取帧失败（{exc}）",
                        retryable=exc.retryable,
                        phase=f"取帧 {index}/{count}",
                        context=exc.context,
                    )
                    wrapped.attempts = exc.attempts
                    raise wrapped from exc
        finally:
            if frame_proxy is not None:
                frame_proxy.close()
    else:
        log(
            f"  {video.name}：时长 {duration:.0f}s · 本地数据窗口已取到 {len(frames)} 帧"
            f"（每 {interval:.1f}s 一帧）"
        )

    if task is not None:
        task.set_phase("拼接")
        task.begin(f"{count} 帧拼成 {cols}x{rows}")
    try:
        sprite = compose_sprite(ffmpeg, frames, cols, rows)
    except VideoError as exc:
        exc.context.setdefault("frames", len(frames))
        exc.context.setdefault("cols", cols)
        exc.context.setdefault("rows", rows)
        exc.context.setdefault("cell_width", cell_width)
        raise
    sprite_before = len(sprite)
    sprite = compress.optimize_jpeg(sprite)
    filename = sprite_filename(video.name, duration, cols, rows)
    file_url = normalize_folder(mirror_dir) + quote_name(filename)
    if task is not None:
        task.set_phase("上传")
        task.begin(filename)

    def upload() -> None:
        if runtime.cancel_event.is_set():
            raise VideoError("timeout", "已取消")
        try:
            put_ensured(cache_client, file_url, sprite, "image/jpeg", cache_root)
        except WebDavError as exc:
            raise VideoError(
                "upload",
                f"上传雪碧图失败：{exc}",
                phase="上传",
                context={"url": file_url, "size": len(sprite), "http_status": exc.status},
            ) from exc

    retry(f"上传 {filename}", retries, upload)
    saved_note = (
        f"，压缩前 {sprite_before // 1024}KB" if len(sprite) < sprite_before else ""
    )
    log(f"  {video.name}：雪碧图完成（{len(sprite) // 1024}KB{saved_note}）")

    # 同时写一张普通缩略图：取雪碧图最后一帧，省得用户再跑一遍缩略图模式。
    # 目标路径已有缩略图时不覆盖；失败也不影响雪碧图本身，下次运行会自动补上。
    thumb_name = cache_base_name(video.name, duration) + ".jpg"
    if existing_thumbnails is None:
        # 调用方不知道缓存里有没有缩略图（重试模式且读不到目录）：不覆盖也不补，
        # 交给后续扫描的补图逻辑；正常扫描/重试读到了目录会传一个 set 进来。
        already_cached = True
    else:
        with _existing_thumbnails_lock:
            already_cached = thumb_name in existing_thumbnails
    if already_cached:
        if existing_thumbnails is None:
            log(f"  {video.name}：未知缩略图状态，不覆盖、不补（后续扫描会补上）")
        else:
            log(f"  {video.name}：已有缩略图，保留不覆盖")
    else:
        thumb_url = normalize_folder(mirror_dir) + quote_name(thumb_name)

        def upload_thumb(data: bytes) -> None:
            if runtime.cancel_event.is_set():
                raise VideoError("timeout", "已取消")
            try:
                put_ensured(cache_client, thumb_url, data, "image/jpeg", cache_root)
            except WebDavError as exc:
                raise VideoError(
                    "upload",
                    f"上传缩略图失败：{exc}",
                    phase="上传缩略图",
                    context={"url": thumb_url, "size": len(data), "http_status": exc.status},
                ) from exc

        try:
            target_width = thumb_width if thumb_width and thumb_width > 0 else cell_width
            thumb_frame = frames[-1]
            if target_width != cell_width:
                # 单格是按 --sprite-width 抽的；缩略图要跟 --width 一致时再缩一次
                thumb_frame = scale_thumbnail(ffmpeg, thumb_frame, target_width)
            thumb_frame = compress.optimize_jpeg(thumb_frame)
            retry(f"上传 {thumb_name}", retries, lambda: upload_thumb(thumb_frame))
            log(
                f"  {video.name}：缩略图完成（取雪碧图最后一帧，"
                f"{len(thumb_frame) // 1024}KB）"
            )
            if existing_thumbnails is not None:
                # 本文件夹后续判断「缩略图是否已存在」时也看得到这一张
                with _existing_thumbnails_lock:
                    existing_thumbnails.add(thumb_name)
        except Exception as exc:  # noqa: BLE001 - 雪碧图已经上传成功，缩略图失败下次再补
            if pending_thumb is not None:
                pending_thumb.append(thumb_name)
            log(f"  {video.name}：缩略图生成失败（{exc}），下次运行会从雪碧图补上")
    waited = pacer.finish()
    if waited > 0.5:
        log(
            f"  {video.name}：按每视频至少 {min_seconds:g}s 的节奏等待 {waited:.1f}s"
        )
    return filename, duration

def scrape(
    source_client: WebDav,
    cache_client: WebDav,
    source_folder: str,
    source_base: str,
    cache_root: str,
    ffmpeg: str,
    ffprobe: str,
    source_token: str | None,
    insecure: bool,
    percent: float,
    rate: float,
    width: int,
    jobs: int,
    retries: int,
    fallback_seconds: float,
    limit: int | None,
    dry_run: bool,
    probe_timeout: float = PROBE_TIMEOUT,
    extract_timeout: float = EXTRACT_TIMEOUT,
    fallback_retry: bool = True,
    stall_timeout: float = STALL_TIMEOUT,
    window_fallback: bool = True,
    mode: str = "thumb",
    sprite_grid: tuple[int, int] = (3, 3),
    sprite_width: int = DEFAULT_SPRITE_WIDTH,
    sprite_min_duration: float = DEFAULT_SPRITE_MIN_DURATION,
    sprite_min_seconds: float = DEFAULT_SPRITE_MIN_SECONDS,
    min_video_seconds: float = DEFAULT_MIN_VIDEO_SECONDS,
    run_minutes: float = DEFAULT_RUN_MINUTES,
    rest_minutes: float = DEFAULT_REST_MINUTES,
    server_pause_minutes: float = DEFAULT_SERVER_PAUSE_MINUTES,
    server_pause_factor: float = DEFAULT_SERVER_PAUSE_FACTOR,
    sprite_index: bool = True,
    sprite_window: bool = True,
    unsupported_codecs: frozenset[str] | None = None,
    scan_rate: float = DEFAULT_SCAN_RATE,
    scan_cache: ScanCache | None = None,
    scan_ignore_cache: bool = False,
) -> Stats:
    runtime.cancel_event.clear()
    runtime.clear_pause()
    stats = Stats(started_at=time.monotonic())
    skip_codecs = frozenset(
        (item.upper() for item in (unsupported_codecs or DEFAULT_UNSUPPORTED_CODECS))
    )
    limiter = RateLimiter(rate)
    scan_pacer = ScanPacer(scan_rate)
    source_folder = normalize_folder(source_folder)
    cache_root = normalize_folder(cache_root)

    # 进度区：第 1 行是文件夹汇总，之后每个并发任务一行；由 TaskTracker 统一刷新。
    board = StatusBoard()
    runtime.board = board
    state_lock = threading.Lock()
    status_state = {"folder": "", "done": 0, "total": 0}

    def summary_line() -> str:
        if dry_run:
            return ""
        with state_lock:
            folder_url = status_state["folder"]
            done = status_state["done"]
            total = status_state["total"]
        if not folder_url:
            return ""
        counts = stats.counts()
        elapsed = int(time.monotonic() - stats.started_at)
        clock = time.strftime("%H:%M:%S", time.gmtime(elapsed))
        average = counts["average"]
        avg_text = f"均 {average:.0f}s/个 · " if counts["timed"] else ""
        return (
            f"{progress_bar(done, total)} {done}/{total} · "
            f"新增 {counts['generated']} · 失败 {counts['failed']} · "
            f"{avg_text}{clock} · "
            f"{shorten_left(display_url(folder_url), 48)}"
        )

    tracker = TaskTracker(board, summary_line)
    scheduler = RestScheduler(
        run_minutes,
        rest_minutes,
        server_pause_minutes,
        server_pause_factor,
    )

    def show_status(folder_url: str, done: int, total: int) -> None:
        with state_lock:
            status_state["folder"] = folder_url
            status_state["done"] = done
            status_state["total"] = total
        tracker.refresh(heartbeat=False)

    cache_is_server_root = same_location(cache_root, source_base)
    use_scan_cache = scan_cache is not None and not scan_ignore_cache

    def remember_folder(
        folder_url: str,
        done: bool,
        dirs: list[str],
        failed_keys: list[str] | None = None,
    ) -> None:
        """把本轮检查结果写入目录缓存；dry-run 只读不写。

        failed_keys 是这个文件夹里被失败清单跳过的记录键：记为已完成时一并保存，
        下次只有这些记录都还在清单里才跳过；删掉 failed_videos.json 后自动重扫。
        """
        if scan_cache is None or dry_run:
            return
        scan_cache.mark(folder_url, done, dirs, failed_keys or ())

    def list_source(folder_url: str) -> list[Resource]:
        """列源目录；5xx/网络类临时错误按扫描节奏再试一次。

        缓存镜像目录已有重试（cache_listing_with_retry），源目录没有的话，
        一次 115 抖动就会让整个文件夹本轮被跳过、所有视频都处理不到。
        """
        try:
            return source_client.list(folder_url)
        except WebDavError as exc:
            if exc.status in (401, 403, 404) or runtime.cancel_event.is_set():
                raise
            if not scan_pacer.wait():
                raise
            time.sleep(1.0)
            return source_client.list(folder_url)

    def scan() -> Stats:
        store = runtime.failure_store
        stack = [source_folder]
        visited: set[tuple[str, str, str]] = set()
        submitted = 0
        cached_folders = 0
        # 连续服务器 5xx 保护：115 WAF/OpenList 故障时不要把所有视频都打一遍
        server_streak = 0
        server_streak_limit = 5
        # 旧缓存只有雪碧图、没有普通缩略图：先记下来，等所有视频处理完再统一补，
        # 避免补图（每个都要先下载一次雪碧图）把视频处理的启动拖慢。
        backfills: list[tuple[str, Resource, Resource | None, str, str]] = []
        cache_auth_failed = False
        source_auth_failed = False

        log(f"开始刮削：{display_url(source_folder)}")
        log(f"缓存根目录：{display_url(cache_root)}")
        if scan_pacer.enabled:
            log(
                f"目录扫描限速：{scan_rate:g} 次/秒"
                f"（源目录与缓存目录共用，两次列目录至少相隔 {scan_pacer.interval:.1f}s）"
            )
        else:
            log("目录扫描限速已关闭：列目录请求会连续发出。")
        if mode == "sprite":
            cols, rows = sprite_grid
            log(
                f"雪碧图 {cols}x{rows}（{cols * rows} 帧）· 单格上限 {sprite_width}px · "
                f"限速 {rate:g} 次/秒（按文件夹）· 并发 {jobs}"
            )
            log(
                "同时写入普通缩略图（取雪碧图最后一帧）；已有雪碧图但缺缩略图时会自动补上。"
            )
            log("提示：雪碧图需要对每个视频取多帧，流量和耗时约为普通缩略图的多倍。")
            if sprite_index:
                log(
                    "MP4 视频会先读一次索引，只取每帧所需数据后在本地抽帧"
                    "（--no-sprite-index 可关闭）"
                )
            if sprite_window:
                log(
                    "TS/M2TS 按码率取数据窗口、AVI(DV) 按定长帧直接读取，本地抽帧"
                    "（--no-sprite-window 可关闭）"
                )
            if skip_codecs:
                log("不支持的编码直接跳过： " + ", ".join(sorted(skip_codecs)))
            if sprite_min_seconds > 0:
                log(
                    f"取帧节奏：每个视频至少 {sprite_min_seconds:g}s，帧读取按时间均匀铺开"
                    "（可用 --sprite-min-seconds 调整，0 表示关闭）"
                )
            if sprite_min_duration > 0:
                log(
                    f"只处理时长超过 {sprite_min_duration:g}s 的视频"
                    "（时长不超过该值的视频直接跳过；可用 --sprite-min-duration 调整，0 表示不限制）"
                )
                if dry_run:
                    log("dry-run 不读取视频时长，时长不足的视频也会出现在待处理列表中。")
        else:
            log(f"取帧位置 {percent:g}% · 限速 {rate:g} 次/秒（按文件夹）· 缩略图 {width}px · 并发 {jobs}")
        stall_note = f"卡死判定 {stall_timeout:g}s 无进展即中止" if stall_timeout > 0 else "卡死判定关闭"
        log(
            f"失败兜底：{'开启' if fallback_retry else '关闭'} · "
            f"读时长超时 {probe_timeout:g}s · 抽帧超时 {extract_timeout:g}s · {stall_note}"
        )
        log(
            "卡死兜底："
            + (
                f"开启（远端卡住时只读索引和取帧位置附近约 {WINDOW_BYTES // 1048576}MB，"
                "拼成本地文件抽帧）"
                if window_fallback
                else "关闭"
            )
        )
        if scheduler.enabled:
            log(f"运行保护：{scheduler.describe()}。")

        while stack:
            if runtime.cancel_event.is_set():
                break
            if limit is not None and submitted >= limit:
                log(f"已达到本次上限 {limit} 个视频，停止扫描。")
                break

            folder = normalize_folder(stack.pop())
            key = _url_key(folder)
            if key in visited:
                continue
            visited.add(key)

            # 不进入缓存镜像本身，避免把缓存当视频目录再刮一遍
            if is_under(folder, cache_root) and not cache_is_server_root:
                continue

            # 上次已经检查完、没有待处理视频且还在有效期内的文件夹：直接沿缓存的
            # 子目录继续往下走，不发任何列目录请求。
            if use_scan_cache:
                record = scan_cache.skip(
                    folder,
                    failed_still_present=store.has_key if store is not None else None,
                )
                if record is not None:
                    cached_folders += 1
                    for child in record.dirs:
                        stack.append(normalize_folder(child))
                    continue

            if not scan_pacer.wait():
                break
            try:
                entries = list_source(folder)
            except WebDavError as exc:
                if exc.status in (401, 403):
                    # 和缓存目录一样：认证/权限失败时继续列其余文件夹只会
                    # 把更多 401/403 请求打到已经被拦截的账号上，直接停止本轮。
                    log(f"源 WebDAV 认证/权限失败，停止本次刮削：{exc}")
                    runtime.run_summary = "源 WebDAV 认证失败，已停止"
                    source_auth_failed = True
                    break
                if exc.status == 404 and use_scan_cache:
                    # 目录缓存里记的目录已经在源端删除：作废它的记录，并把父
                    # 目录重新列一次（子目录的增减都发生在父目录里）。这不是
                    # 本次运行的失败，不该计入 folders_failed。根目录不存在时
                    # parent_folder 返回 None，照旧按失败记录。
                    scan_cache.mark(folder, False, ())
                    parent = parent_folder(folder, source_base)
                    if parent is None:
                        stats.add_failure(folder, f"列目录失败：{exc}")
                        log(f"列目录失败 {display_url(folder)}：{exc}")
                    else:
                        scan_cache.mark(parent, False, ())
                        visited.discard(_url_key(parent))
                        stack.append(normalize_folder(parent))
                        log(f"目录已不存在，改为重新检查 {display_url(parent)}")
                    continue
                stats.add_failure(folder, f"列目录失败：{exc}")
                log(f"列目录失败 {display_url(folder)}：{exc}")
                continue

            stats.bump(folders=1)
            dirs = [entry for entry in entries if entry.is_dir]
            videos = [entry for entry in entries if not entry.is_dir and video_mime(entry.name, entry.mime)]
            dir_urls = [normalize_folder(directory.url) for directory in dirs]
            for directory_url in dir_urls:
                stack.append(directory_url)
            # 本文件夹在扫描阶段排队的补图数量（待处理完再补，不能算作「已完成」）
            backfills_before = len(backfills)

            mirror_dir = normalize_folder(mirror_folder(cache_root, folder, source_base))
            if not scan_pacer.wait():
                break
            try:
                listing = cache_listing_with_retry(cache_client, mirror_dir, pacer=scan_pacer)
            except WebDavError as exc:
                # 不能把「读取失败」当成「没有缓存」，否则会把整个目录重新抽帧上传
                stats.add_failure(folder, f"读取缓存目录失败：{exc}", count=max(1, len(videos)))
                log(f"读取缓存目录失败 {display_url(mirror_dir)}：{exc}；跳过该文件夹（不会重新抽帧已有缩略图）")
                if exc.status in (401, 403):
                    log("缓存 WebDAV 认证失败，停止本次刮削。")
                    cache_auth_failed = True
                    break
                continue

            # 有缩略图但源视频已经不存在：缩略图无效，直接删除。
            # 只有成功列出源目录时才这样做，避免因网络/认证问题误删。
            source_files = {unicodedata.normalize("NFC", entry.name).casefold() for entry in entries if not entry.is_dir}
            orphans = [
                thumbnail for thumbnail in listing.thumbnails
                if thumbnail_is_orphan(thumbnail.name, source_files)
            ]
            if orphans:
                if dry_run:
                    for thumbnail in orphans:
                        log(f"  待删除无效缩略图（源视频已删除）：{thumbnail.name}")
                else:
                    removed_here = sum(
                        1 for thumbnail in orphans if delete_thumbnail(cache_client, thumbnail)
                    )
                    stats.bump(removed=removed_here)
                    if removed_here:
                        log(f"  已删除 {removed_here} 个无效缩略图（源视频已删除）")

            # 源子文件夹已经不存在：对应的缓存镜像子目录整体无效，递归删除。
            # 只在源目录成功列出时比较，避免网络/认证问题导致误删。
            source_dirs = {entry.name for entry in entries if entry.is_dir}
            orphan_dirs = orphan_cache_dirs(listing, source_dirs)
            if orphan_dirs:
                if dry_run:
                    for directory in orphan_dirs:
                        log(f"  待删除无效缓存目录（源文件夹已删除）：{directory.name}")
                else:
                    removed_dirs = 0
                    for directory in orphan_dirs:
                        if delete_cache_dir(cache_client, directory):
                            removed_dirs += 1
                    if removed_dirs:
                        stats.bump(removed=removed_dirs)
                        log(f"  已删除 {removed_dirs} 个无效缓存目录（源文件夹已删除）")

            if not videos:
                remember_folder(folder, True, dir_urls)
                continue

            todo: list[Resource] = []
            skipped_here = 0
            skipped_short_scan = 0
            failed_here = 0
            failed_keys: list[str] = []
            existing_label = "雪碧图" if mode == "sprite" else "缩略图"
            # 按文件名精确判断缩略图是否已在目标路径上（listings.frames 会同时接受
            # 带/不带时长前缀两种写法，不能用来判断某个具体路径有没有文件）
            cache_file_names = {entry.name for entry in listing.thumbnails}
            for video in videos:
                if mode == "sprite":
                    # 雪碧图与缩略图的失败记录互不影响：只看雪碧图文件是否存在，
                    # 按格子判断，改了 --sprite-grid 会重新生成。
                    if sprite_grid in listing.sprites.get(video.name, ()):
                        skipped_here += 1
                        sprite_resource = next(
                            (
                                resource
                                for grid, resource in listing.sprite_files.get(video.name, ())
                                if grid == sprite_grid
                            ),
                            None,
                        )
                        thumb_name = (
                            thumbnail_name_for_sprite(sprite_resource.name)
                            if sprite_resource is not None
                            else None
                        )
                        with _existing_thumbnails_lock:
                            thumb_known = thumb_name is not None and thumb_name in cache_file_names
                        if not thumb_known:
                            # 旧版雪碧图模式只写了雪碧图：等扫描完再下载雪碧图补缩略图
                            if dry_run:
                                log(f"  待补缩略图（取雪碧图最后一帧）：{thumb_name}")
                            elif not runtime.cancel_event.is_set():
                                backfills.append(
                                    (
                                        folder,
                                        sprite_resource,
                                        listing.failures.get(video.name),
                                        video.url,
                                        video.name,
                                    )
                                )
                        stale = stale_sprite_files(listing, video.name, sprite_grid)
                        if stale:
                            if dry_run:
                                log(f"  待清理旧格子雪碧图 {len(stale)} 个：{video.name}")
                            else:
                                removed_here = sum(
                                    1 for resource in stale if delete_thumbnail(cache_client, resource)
                                )
                                if removed_here:
                                    stats.bump(removed=removed_here)
                                    log(f"  已清理旧格子雪碧图 {removed_here} 个：{video.name}")
                        if store is not None and not dry_run:
                            item = store.get(video.url)
                            if item is not None and str(item.get("mode") or "thumb") == "sprite":
                                # 雪碧图已经存在（可能由其他设备生成）：失败清单里的记录作废
                                store.remove(video.url)
                    else:
                        stored = False
                        if store is not None:
                            item = store.get(video.url)
                            stored = item is not None and str(item.get("mode") or "thumb") == "sprite"
                        if stored:
                            # 上次失败过：先跳过，去重读一遍时长不值得。删除
                            # failed_videos.json 后这里就查不到记录，会重新尝试。
                            failed_here += 1
                            if store is not None:
                                failed_keys.append(store.key(video.url))
                            continue
                        name_duration = duration_from_name(video.name)
                        known_duration = (
                            name_duration
                            if name_duration is not None
                            else durations.get(video.url, video.size)
                        )
                        if (
                            not dry_run
                            and sprite_min_duration > 0
                            and known_duration is not None
                            and known_duration <= sprite_min_duration
                        ):
                            # 文件名带时长或之前记录过是短片：不再创建任务、不再读时长
                            skipped_short_scan += 1
                            origin = "文件名" if name_duration is not None else "已记录"
                            log_short(
                                f"{video.name} · {origin} {known_duration:.0f}s"
                                f" ≤ {sprite_min_duration:g}s · "
                                f"{display_url(folder)} · {video.url}"
                            )
                        else:
                            todo.append(video)
                    continue
                stale = listing.failures.get(video.name)
                stored = False
                if store is not None:
                    item = store.get(video.url)
                    stored = item is not None and str(item.get("mode") or "thumb") == "thumb"
                if video.name in listing.frames:
                    # 已有缩略图：顺带清掉可能残留的失败标记和本地失败记录。
                    # dry-run 只报告，不删除任何东西。
                    if stale is not None:
                        if dry_run:
                            log(f"  已有{existing_label}，待清除过期失败标记 {stale.name}")
                        else:
                            delete_marker(cache_client, stale)
                            log(f"  已有{existing_label}，清除过期失败标记 {stale.name}")
                    if store is not None and not dry_run:
                        store.remove(video.url)
                    skipped_here += 1
                    continue
                if stale is not None or stored:
                    failed_here += 1
                    if stored and store is not None:
                        failed_keys.append(store.key(video.url))
                    continue
                todo.append(video)
            stats.bump(
                skipped=skipped_here,
                skipped_failed=failed_here,
                skipped_short=skipped_short_scan,
            )
            queued_backfills = len(backfills) - backfills_before
            todo_truncated = False
            if limit is not None:
                remaining = max(0, limit - submitted)
                todo_truncated = len(todo) > remaining
                todo = todo[:remaining]
            if not todo:
                log(
                    f"[第 {stats.folders} 个文件夹] {display_url(folder)} · "
                    f"{len(videos)} 个视频均已有{existing_label}、已记录短片或失败记录"
                )
                remember_folder(
                    folder,
                    queued_backfills == 0 and failed_here == len(failed_keys),
                    dir_urls,
                    failed_keys,
                )
                continue

            log(
                f"[第 {stats.folders} 个文件夹] {display_url(folder)} · "
                f"视频 {len(videos)} 个 · 已有 {skipped_here} 个 · "
                + (f"短片跳过 {skipped_short_scan} 个 · " if skipped_short_scan else "")
                + f"失败跳过 {failed_here} 个 · 待处理 {len(todo)} 个"
            )
            show_status(folder, 0, len(todo))
            if dry_run:
                for video in todo:
                    log(f"  待处理：{video.name}")
                submitted += len(todo)
                continue

            try:
                cache_client.ensure_tree(mirror_dir, cache_root)
            except WebDavError as exc:
                for video in todo:
                    stats.add_failure(video.url, f"创建缓存目录失败：{exc}")
                log(f"创建缓存目录失败 {display_url(mirror_dir)}：{exc}")
                continue

            submitted += len(todo)

            started_at: dict[str, float] = {}

            def handle(video: Resource) -> tuple[str, float | None]:
                started_at[video.url] = time.monotonic()
                task = tracker.new_task(video.name)
                try:
                    return _handle_with_task(video, task)
                finally:
                    task.finish()
                    # 每个视频至少处理这么久：跳过短片/不支持编码只要 1 秒左右，
                    # 连续快速切换文件会触发 115 风控；已经处理够久的不再等待。
                    hold_min_seconds(started_at[video.url], min_video_seconds)

            def _handle_with_task(
                video: Resource, task: TaskProgress
            ) -> tuple[str, float | None]:
                if mode == "sprite":
                    return scrape_one_sprite(
                        video,
                        folder,
                        mirror_dir,
                        cache_root,
                        cache_client,
                        ffmpeg,
                        ffprobe,
                        source_token,
                        insecure,
                        sprite_grid[0],
                        sprite_grid[1],
                        sprite_width,
                        retries,
                        limiter,
                        probe_timeout=probe_timeout,
                        extract_timeout=extract_timeout,
                        source_client=source_client,
                        stall_timeout=stall_timeout,
                        min_duration=sprite_min_duration,
                        min_seconds=sprite_min_seconds,
                        sprite_index=sprite_index,
                        sprite_window=sprite_window,
                        unsupported_codecs=skip_codecs,
                        thumb_width=width,
                        existing_thumbnails=cache_file_names,
                        task=task,
                        pending_thumb=pending_thumbs,
                    )
                return scrape_one(
                    video,
                    folder,
                    mirror_dir,
                    cache_root,
                    cache_client,
                    ffmpeg,
                    ffprobe,
                    source_token,
                    insecure,
                    percent,
                    width,
                    fallback_seconds,
                    retries,
                    limiter,
                    probe_timeout=probe_timeout,
                    extract_timeout=extract_timeout,
                    fallback_retry=fallback_retry,
                    source_client=source_client,
                    stall_timeout=stall_timeout,
                    window_fallback=window_fallback,
                    task=task,
                    unsupported_codecs=skip_codecs,
                )

            done_count = 0
            folder_failed = False
            # 雪碧图成功、随附缩略图失败的视频：本文件夹不能记为已完成，
            # 否则下次会直接跳过，永远没人来补这张缩略图。
            pending_thumbs: list[str] = []
            executor = ThreadPoolExecutor(max_workers=max(1, jobs))
            futures: dict = {}
            completed = False
            pending = iter(todo)

            def note_server_failure(task_started_at: float) -> bool:
                """视频级 5xx：默认暂停后继续；暂停关闭时退回「连续 5 个就停止」。"""
                if scheduler.server_seconds > 0:
                    scheduler.server_error(task_started_at)
                    return False
                nonlocal server_streak
                server_streak += 1
                if server_streak >= server_streak_limit:
                    _abort_on_server_errors(server_streak)
                    return True
                return False

            def submit_until_full() -> None:
                while len(futures) < max(1, jobs) and not runtime.cancel_event.is_set():
                    video = next(pending, None)
                    if video is None:
                        return
                    # 长时间连续运行保护：在打开下一个文件前休息，不打断正在处理的视频
                    scheduler.rest_if_due()
                    futures[executor.submit(handle, video)] = video

            def completed_pairs():
                """边等结果边补充新任务，保证暂停期间不会提前打开下一个文件。"""
                submit_until_full()
                while futures:
                    finished, _ = wait(futures, return_when=FIRST_COMPLETED)
                    for future in finished:
                        yield future, futures.pop(future)
                    submit_until_full()

            try:
                for future, video in completed_pairs():
                    done_count += 1
                    elapsed = time.monotonic() - started_at.get(video.url, time.monotonic())
                    show_status(folder, done_count, len(todo))
                    try:
                        filename, duration = future.result()
                        stats.bump(generated=1)
                        stats.add_elapsed(elapsed)
                        server_streak = 0
                        scheduler.video_ok()
                        suffix = "" if duration is None else f" · {duration:.0f}s"
                        log(
                            f"  {green('✓')} [{done_count}/{len(todo)}] {filename}{suffix}"
                            f" · 用时 {elapsed:.1f}s"
                        )
                        log_success(
                            f"[{done_count}/{len(todo)}] {filename}{suffix} · 用时 {elapsed:.1f}s"
                            f" · {display_url(folder)} · {video.url}"
                        )
                        # 另一个设备可能刚写过标记：成功后把它清掉。
                        # 雪碧图模式只在确认普通缩略图存在后才清缩略图的失败状态。
                        if mode != "sprite":
                            stale = listing.failures.get(video.name)
                            if stale is not None:
                                delete_marker(cache_client, stale)
                            if store is not None:
                                store.remove(video.url)
                        else:
                            thumb_target = thumbnail_name_for_sprite(filename)
                            with _existing_thumbnails_lock:
                                thumb_known = (
                                    thumb_target is not None
                                    and thumb_target in cache_file_names
                                )
                            if thumb_known:
                                # 普通缩略图已经存在（这次刚写或本来就有）：
                                # 缩略图模式留下的失败标记/本地记录都过期了
                                stale = listing.failures.get(video.name)
                                if stale is not None:
                                    delete_marker(cache_client, stale)
                                    log(f"  已有缩略图，清除过期失败标记 {stale.name}")
                                if store is not None:
                                    store.remove(video.url)
                            removed_here = cleanup_stale_sprites(
                                cache_client, listing, video.name, sprite_grid, filename
                            )
                            if removed_here:
                                stats.bump(removed=removed_here)
                                log(f"  已清理旧格子雪碧图 {removed_here} 个：{video.name}")
                    except VideoSkipped as exc:
                        # 时长低于雪碧图下限：主动跳过并记录，后续运行直接按记录跳过
                        stats.bump(skipped_short=1)
                        server_streak = 0
                        scheduler.video_ok()
                        log(
                            f"  {dim('已跳过')} [{done_count}/{len(todo)}] {video.name}：{exc}"
                            f" · 用时 {elapsed:.1f}s"
                        )
                        log_short(
                            f"{video.name} · 新增记录：{exc} · "
                            f"{display_url(folder)} · {video.url}"
                        )
                    except VideoUnsupported as exc:
                        # 编码不在支持列表：主动跳过，不计失败、不写失败标记
                        stats.bump(skipped_unsupported=1)
                        server_streak = 0
                        scheduler.video_ok()
                        log(
                            f"  {dim('已跳过')} [{done_count}/{len(todo)}] {video.name}：{exc}"
                            f" · 用时 {elapsed:.1f}s"
                        )
                    except VideoError as exc:
                        folder_failed = True
                        stats.add_elapsed(elapsed)
                        stats.add_failure(video.url, str(exc))
                        reason = exc.reason
                        details = collect_failure_details(
                            exc,
                            video,
                            folder,
                            mirror_dir,
                            mode,
                            elapsed,
                            extra={"time": utc_stamp()},
                        )
                        if mode == "sprite":
                            # 雪碧图只写本地失败清单，不写 App 的 <视频名>.failed 标记：
                            # 后者属于缩略图模式，写了会污染另一边的状态。
                            if store is not None:
                                store.record(
                                    video.url,
                                    video.name,
                                    folder,
                                    mirror_dir,
                                    reason,
                                    str(exc),
                                    reason in RECORDED_FAILURES,
                                    mode="sprite",
                                    details=details,
                                )
                                stats.bump(recorded_local=1)
                            log(
                                f"  {red('✗')} [{done_count}/{len(todo)}] {video.name}："
                                f"{failure_label(reason)}（{exc}）· 已写入失败清单，下次运行跳过"
                                f"（删除 {DEFAULT_FAILED.name} 可重试） · 用时 {elapsed:.1f}s"
                            )
                            log_failure(
                                f"[{done_count}/{len(todo)}] {video.name} · "
                                f"{failure_label(reason)}（{reason}）· 用时 {elapsed:.1f}s"
                                f" · {display_url(folder)} · {video.url}"
                            )
                            log_failure_details(details)
                            if reason == "server":
                                if note_server_failure(
                                    started_at.get(video.url, time.monotonic())
                                ):
                                    break
                            else:
                                server_streak = 0
                            continue
                        if store is not None:
                            store.record(
                                video.url,
                                video.name,
                                folder,
                                mirror_dir,
                                reason,
                                str(exc),
                                reason in RECORDED_FAILURES,
                                mode=mode,
                                details=details,
                            )
                            stats.bump(recorded_local=1)
                        if reason in RECORDED_FAILURES:
                            try:
                                write_failure_marker(
                                    cache_client,
                                    mirror_dir,
                                    cache_root,
                                    video.name,
                                    reason,
                                    str(exc),
                                    listing.failures.get(video.name),
                                )
                                stats.bump(recorded=1)
                                note = f"已写入 {marker_file_name(video.name, reason)}"
                            except WebDavError as marker_error:
                                note = f"写入失败标记失败：{marker_error}"
                        else:
                            note = "临时失败，不写 App 标记"
                        if store is not None:
                            note += f"，已记录到 {DEFAULT_FAILED.name}，后续运行会跳过"
                        log(
                            f"  {red('✗')} [{done_count}/{len(todo)}] {video.name}："
                            f"{failure_label(reason)}（{exc}）· {note} · 用时 {elapsed:.1f}s"
                        )
                        log_failure(
                            f"[{done_count}/{len(todo)}] {video.name} · "
                            f"{failure_label(reason)}（{reason}）· 用时 {elapsed:.1f}s"
                            f" · {display_url(folder)} · {video.url}"
                        )
                        log_failure_details(details)
                        if reason == "server":
                            if note_server_failure(
                                started_at.get(video.url, time.monotonic())
                            ):
                                break
                        else:
                            server_streak = 0
                    except Exception as exc:  # noqa: BLE001
                        folder_failed = True
                        stats.add_elapsed(elapsed)
                        stats.add_failure(video.url, str(exc))
                        details = collect_failure_details(
                            exc,
                            video,
                            folder,
                            mirror_dir,
                            mode,
                            elapsed,
                            extra={"time": utc_stamp()},
                        )
                        if mode == "sprite":
                            if store is not None:
                                store.record(
                                    video.url,
                                    video.name,
                                    folder,
                                    mirror_dir,
                                    "unknown",
                                    str(exc),
                                    False,
                                    mode="sprite",
                                    details=details,
                                )
                                stats.bump(recorded_local=1)
                            log(
                                f"  {red('✗')} [{done_count}/{len(todo)}] {video.name}：{exc}"
                                f" · 已写入失败清单，下次运行跳过"
                                f"（删除 {DEFAULT_FAILED.name} 可重试） · 用时 {elapsed:.1f}s"
                            )
                            log_failure(
                                f"[{done_count}/{len(todo)}] {video.name} · 未知错误"
                                f"（{exc}）· 用时 {elapsed:.1f}s"
                                f" · {display_url(folder)} · {video.url}"
                            )
                            log_failure_details(details)
                            continue
                        if store is not None:
                            store.record(
                                video.url,
                                video.name,
                                folder,
                                mirror_dir,
                                "unknown",
                                str(exc),
                                False,
                                mode=mode,
                                details=details,
                            )
                            stats.bump(recorded_local=1)
                        note = f"，已记录到 {DEFAULT_FAILED.name}" if store is not None else ""
                        log(
                            f"  {red('✗')} [{done_count}/{len(todo)}] {video.name}：{exc}{note}"
                            f" · 用时 {elapsed:.1f}s"
                        )
                        log_failure(
                            f"[{done_count}/{len(todo)}] {video.name} · 未知错误"
                            f"（{exc}）· 用时 {elapsed:.1f}s"
                            f" · {display_url(folder)} · {video.url}"
                        )
                        log_failure_details(details)
                completed = True
            finally:
                if completed and not runtime.cancel_event.is_set():
                    executor.shutdown(wait=True)
                else:
                    # Ctrl+C：取消未开始的任务并杀掉正在运行的 ffmpeg，避免等所有排队视频跑完
                    runtime.cancel_running()
                    for future in futures:
                        future.cancel()
                    executor.shutdown(wait=False)

            # 只有整夹都检查/处理完、没有失败、没有被 --limit 截断、没有待补缩略图，
            # 才记成「已完成」；否则下次运行要重新检查（雪碧图失败下次会重试）。
            if pending_thumbs:
                log(
                    f"  {len(pending_thumbs)} 个缩略图没有上传成功，"
                    "下次运行会从雪碧图补上（本文件夹暂不记为已完成）。"
                )
            folder_done = (
                done_count >= len(todo)
                and not folder_failed
                # 失败跳过的视频必须都有本地清单记录，删清单后才能重新扫到它们
                and failed_here == len(failed_keys)
                and not pending_thumbs
                and not todo_truncated
                and queued_backfills == 0
                and not runtime.cancel_event.is_set()
            )
            remember_folder(folder, folder_done, dir_urls, failed_keys)

        if cached_folders:
            log(f"目录缓存：跳过 {cached_folders} 个已完成文件夹（未发列目录请求）。")
        if scan_cache is not None:
            scan_cache.flush()

        # 所有文件夹都扫完、视频也都处理完之后，再补「有雪碧图、没普通缩略图」的
        # 旧缓存：下载雪碧图（≤1MB，走限速）裁右下角一格上传，不重新读视频。
        if (
            backfills
            and not cache_auth_failed
            and not source_auth_failed
            and not runtime.cancel_event.is_set()
        ):
            log(
                f"补缩略图：{len(backfills)} 个雪碧图缺少普通缩略图"
                "（下载雪碧图取最后一帧，不重新读视频）"
            )
            added = 0
            for (
                folder_url,
                sprite,
                stale_marker,
                video_url,
                video_name,
            ) in backfills:
                if runtime.cancel_event.is_set():
                    break
                if not backfill_thumbnail_from_sprite(
                    ffmpeg,
                    cache_client,
                    sprite,
                    cache_root,
                    retries,
                    limiter,
                    folder_url,
                    width,
                    video_name,
                ):
                    continue
                stats.bump(generated=1)
                added += 1
                if stale_marker is not None:
                    delete_marker(cache_client, stale_marker)
                    log(f"  已有缩略图，清除过期失败标记 {stale_marker.name}")
                if store is not None:
                    store.remove(video_url)
            if added:
                log(f"已补 {added} 个缩略图。")

        if stats.removed:
            log(f"本次删除 {stats.removed} 个无效文件/目录（源视频或源文件夹已删除，或旧格子雪碧图）。")
        if stats.recorded:
            log(f"本次写入 {stats.recorded} 个 App 失败标记，后续运行会自动跳过。")
        if stats.recorded_local:
            log(
                f"本次记录 {stats.recorded_local} 个失败视频到 {DEFAULT_FAILED.name}，"
                "后续运行会自动跳过；可用重试脚本或 --retry-failed 单独重试。"
            )
        if runtime.failure_store is not None:
            runtime.failure_store.flush()
        return stats

    try:
        return scan()
    finally:
        tracker.stop()
        board.done()
        if runtime.board is board:
            runtime.board = None
