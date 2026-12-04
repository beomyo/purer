"""共享常量、默认参数与 App 兼容的失败原因定义。"""
from __future__ import annotations

import re

VERSION = "1.22.3"
USER_AGENT = f"PurerDesktopScraper/{VERSION}"

# ---- 失败标记（与 App 的 CloudMediaCache / CloudThumbnailScraper 一致） ----

# 标记文件名：`<视频名>.failed` 或 `<视频名>.failed-<原因>`，与缩略图放在同一目录
FAILURE_SUFFIX = ".failed"
FAILURE_NAME = re.compile(r"^(.*)\.failed(?:-([A-Za-z]+))?$")
# 与 CloudThumbnailScraper._recordsFailure 一致：只有永久性失败才写标记，
# 网络、超时、限流、认证、服务器错误属于临时失败，下次仍会重试
RECORDED_FAILURES = frozenset({"noframe", "notfound"})
# 永久性失败重试也不会成功；网络波动类失败默认再试一次
NON_RETRYABLE_FAILURES = frozenset({"noframe", "notfound", "auth"})
DEFAULT_RETRIES = 1
# 标记内容第二行使用 Dart 枚举名，方便与手机端日志对照
FAILURE_ENUM_NAMES = {
    "noframe": "noFrame",
    "notfound": "notFound",
    "timeout": "timeout",
    "ratelimited": "rateLimited",
    "auth": "auth",
    "server": "server",
    "upload": "upload",
    "unknown": "unknown",
}
FAILURE_LABELS = {
    "noframe": "无法解码视频（格式不支持或服务器不支持定位）",
    "notfound": "文件不存在（404）",
    "timeout": "服务器响应超时",
    "ratelimited": "服务器限流（429）",
    "auth": "认证失败（401/403），请检查账号密码",
    "server": "服务器错误（5xx）",
    "upload": "上传缩略图失败",
    "unknown": "未知错误",
}

# ---- 与 App 一致的抽帧频率与超时 ----

DEFAULT_PERCENT = 80.0      # 与 App 默认一致（80%；可用 --percent 改）
DEFAULT_RATE = 1.0          # 次/秒（115 风控敏感，桌面端默认降到 1）
MIN_RATE = 1.0
MAX_RATE = 20.0             # App 设置范围为 1–20
MAX_JOBS = 4                # App 同时最多 4 个抽帧
DEFAULT_JOBS = 1            # 桌面端默认 1，避免触发 115 风控；需要时可用 --jobs 调到 4
PROBE_TIMEOUT = 20          # 读取时长的超时（秒）
EXTRACT_TIMEOUT = 45        # 单次抽帧的超时（秒）
MAX_RETRY_TIMEOUT = 300.0   # 重试时超时延长的上限（秒）
# 卡死检测：ffmpeg/ffprobe 连续这么多秒没有任何进展就判定卡住并终止。
# 避免服务器一直发送一点流量、进程却始终解析不出画面，把整次刮削拖住。0 表示不检测。
STALL_TIMEOUT = 75.0
# 远端卡死兜底：只读文件头/尾部（找 MP4 索引）和目标位置附近的一段数据。
# 少数大 MP4 交给 ffmpeg 远程打开会退化成顺序读整文件，这时改用这种方式取帧。
WINDOW_HEAD_BYTES = 24 * 1024 * 1024
WINDOW_BYTES = 48 * 1024 * 1024
# 单个视频运行中每隔多少秒写一条进度日志（显示已用时间、是否还有新进展）
HEARTBEAT_INTERVAL = 10.0
# 超大 AVI：从文件头读取时长，并在几个靠前的位置取帧，避免读尾索引/整文件
AVI_SAFE_DURATION = 3600.0
AVI_SAFE_POSITIONS = (120.0, 180.0, 300.0)
# AVI 专属输入参数：不让 OpenDML 索引把整个大文件读一遍
AVI_INPUT_OPTIONS = ["-use_odml", "0", "-probesize", "5000000", "-analyzeduration", "5000000"]
MIN_THUMBNAIL_BYTES = 1500
GOOD_THUMBNAIL_BYTES = 4000
# ---- 雪碧图（缩略图的增量模式） ----
# 文件名在普通缩略图名字后面加 `~列x行`，例如 00.10.00_vid.mp4~5x5.jpg。
# 帧在视频 10%–95% 区间内均匀取（含两端）：第 i 帧位置 =
# 时长 * (0.10 + 0.85 * i / (N-1))，N = 列*行。
# 所以帧间隔 = 0.85 * 时长 / (N-1)，App 只需从文件名读列/行，再结合时长前缀即可还原。
DEFAULT_SPRITE_GRID = "5x5"
SPRITE_START = 0.10
SPRITE_END = 0.95
DEFAULT_SPRITE_WIDTH = 320      # 单格最大边长（雪碧图总大小控制在 1MB 内）
# 雪碧图默认只处理时长超过该值（秒）的视频；普通缩略图不受此限制。
# 雪碧图每个视频要取 N 帧，短片生成的动画效果差且代价高，所以默认跳过短片。
# 设为 0 表示不限制。
DEFAULT_SPRITE_MIN_DURATION = 300.0
# 每个视频的最低处理时间（秒）。短片、编码不支持等跳过只要 1 秒左右，
# 连续快速地打开下一个文件会触发 115 风控；不足这个时长时随机补足到
# 1–1.5 倍（默认 4–6 秒）。正常取帧通常远超该值，不会额外等待。
# 设为 0 表示关闭。
DEFAULT_MIN_VIDEO_SECONDS = 4.0
# 雪碧图每个视频的最低处理时间（秒）。快速路径 30–100 秒就能取完一个视频，
# 连续切换文件过快会触发 115 风控；这里把各帧的上游读取按时间均匀铺开，
# 让每个视频至少用这么久（处理结束时不足再补足）。本来就超过的视频不额外等待。
# 设为 0 表示关闭节奏控制。
DEFAULT_SPRITE_MIN_SECONDS = 75.0
# ---- 目录扫描（启动阶段） ----
# 扫描每个文件夹要列源目录 + 缓存镜像目录，115 对请求速率敏感，
# 这类 PROPFIND 默认也按 2 次/秒 限速（0 表示不限速）。
DEFAULT_SCAN_RATE = 2.0
MAX_SCAN_RATE = 20.0
# 目录缓存默认开启：已检查完、没有待处理视频和失败记录的文件夹以后不再
# 重复列目录（记录不设有效期）。需要重新检查用 --rescan；--no-scan-cache 关闭。
DEFAULT_SCAN_CACHE_ENABLED = True

# ---- 运行节奏保护（长时间运行 / 5xx 风控） ----
# 连续运行这么久后主动休息一次（分钟）。0 表示不按时间休息。
DEFAULT_RUN_MINUTES = 119.0
# 每次休息的时长（分钟）。
DEFAULT_REST_MINUTES = 23.0
# 视频级 5xx 失败时先暂停这么久（分钟），仍未恢复则按下面的倍数递增。
# 设为 0 恢复旧行为：连续 5 个视频 5xx 后停止本轮。
DEFAULT_SERVER_PAUSE_MINUTES = 23.0
# 5xx 暂停的递增倍数：23 → 34.5 → 51.75 ……
DEFAULT_SERVER_PAUSE_FACTOR = 1.5
# ---- 上传前压缩（caesiumclt） ----
# 缩略图/雪碧图由 ffmpeg 以高画质编码，上传前再用 caesiumclt 压一遍，缓存更小。
# 工具放在项目根目录 tools/caesiumclt/；找不到时自动跳过，不影响刮削。
DEFAULT_COMPRESS_QUALITY = 80
MIN_SPRITE_CELL = 64
MAX_SPRITE_CELL = 640
MAX_SPRITE_FRAMES = 25          # 列*行 的上限，避免一次取太多帧
MAX_SPRITE_BYTES = 1024 * 1024  # 雪碧图上限 1MB；超出时自动降质量/降分辨率
SPRITE_QUALITIES = (3, 5, 7, 10, 15, 22)
# ---- 雪碧图快速路径（MP4 索引） ----
# 115 的文件基本是 mdat 在前、moov 在尾。每帧都让 ffmpeg 重新读一遍 moov
# 是雪碧图慢的主因；改为读一次索引，按样本表只取每帧需要的字节，再本地抽帧。
# 任何格式/索引不支持的视频都会自动退回原来的远程抽帧，行为不变。
SPRITE_INDEX_ENABLED = True
SPRITE_INDEX_HEAD_BYTES = 1024 * 1024        # 文件头：识别格式/找 faststart 的 moov，也要写进本地文件
SPRITE_INDEX_TAIL_BYTES = 16 * 1024 * 1024   # moov 常在尾部，默认读最后 16MB
SPRITE_INDEX_MAX_MOOV = 48 * 1024 * 1024     # moov 超过这个大小就放弃快速路径
SPRITE_INDEX_MAX_RANGE = 24 * 1024 * 1024    # 单帧「关键帧→目标帧」超过这个大小就回退
SPRITE_INDEX_MAX_TOTAL = 256 * 1024 * 1024   # 一个视频所有数据段合计的上限
SPRITE_INDEX_WORKERS = 2                     # 同一文件的并发读取数（服务器超过 2 路会 403）
SPRITE_INDEX_FRAME_WORKERS = 4               # 本地抽帧的并发数（本地解码很快）
SPRITE_INDEX_ATTEMPTS = 3                    # 每段数据的读取尝试次数（403 是瞬时错误）
# 每帧的数据段在目标帧之后多取一点：ffmpeg 的 -ss 输出的是目标时间点之后的第一帧，
# 只取到目标帧本身会少一帧（B 帧重排后更明显），本地抽帧就会失败。
SPRITE_INDEX_MARGIN = 1.5                    # 单位：秒
SPRITE_INDEX_MAX_SKIP = 5.0                  # 本地抽帧结果比目标晚这么多秒就判定失效
# ---- 雪碧图 TS/M2TS 窗口快速路径 ----
# TS 没有索引，远程 -ss 只能顺序读。改为按码率估算字节位置，每个时间点只读
# 一个覆盖约 5 秒的窗口，本地解出第一个关键帧。位置可能早几秒，对雪碧图无影响。
SPRITE_TS_WINDOW_ENABLED = True
SPRITE_TS_WINDOW_SECONDS = 5.0               # 每个窗口覆盖的时长（按码率换算字节）
SPRITE_TS_WINDOW_MIN = 8 * 1024 * 1024       # 窗口下限
SPRITE_TS_WINDOW_MAX = 32 * 1024 * 1024      # 窗口上限（重试时最多再翻一倍）
SPRITE_TS_WORKERS = 2                        # 同一文件的并发窗口读取数
SPRITE_TS_ATTEMPTS = 3                       # 每个窗口的读取尝试次数
SPRITE_TS_DECODE_TIMEOUT = 60.0              # 单个窗口本地解码的超时
# 默认跳过的不支持编码（大写 fourcc）。AVI 头里识别到就直接跳过，不计失败。
DEFAULT_UNSUPPORTED_CODECS = ("CUVC",)
# ---- 雪碧图 AVI(DV) 快速路径 ----
# DV AVI 的帧是定长的（NTSC 120000 / PAL 144000 字节），按字节窗口找到 00db 块
# 后直接本地解码；CUVC 等 ffmpeg 没有解码器的编码则快速失败，不再远程卡死。
SPRITE_AVI_WINDOW_BYTES = 1024 * 1024        # 每个时间点读取的窗口
SPRITE_AVI_WORKERS = 2                       # 本地解码并发（上游读取仍由全局上限串行）
SPRITE_AVI_DECODE_TIMEOUT = 60.0             # 单帧本地解码超时
SPRITE_AVI_MIN_CHUNK = 64 * 1024             # 合理的 DV 帧大小范围
SPRITE_AVI_MAX_CHUNK = 600 * 1024
# 大文件（>= 8GB）本地解码改为串行：4K/HEVC 大视频开多个解码进程会把 CPU 打满，
# 表现为整个进程“卡死”。小于 8GB 仍用原来的并发批次。
LARGE_VIDEO_BYTES = 8_000_000_000
CONFIG_VERSION = 2          # 旧配置没有版本号，用来迁移过时的默认并发

PROPFIND_BODY = (
    '<?xml version="1.0" encoding="utf-8"?>'
    '<D:propfind xmlns:D="DAV:">'
    "<D:prop>"
    "<D:resourcetype/>"
    "<D:getcontenttype/>"
    "<D:getcontentlength/>"
    "<D:getlastmodified/>"
    "</D:prop>"
    "</D:propfind>"
)

# 与 cloud_mime.dart 的 cloudMimeForName 保持一致
# .m3u8（HLS 播放列表）：脚本用 ffmpeg 读取列表，App 用 libmpv 播放与抽帧
VIDEO_EXT_MIME = {
    ".mp4": "video/mp4",
    ".m4v": "video/mp4",
    ".m4s": "video/iso.segment",
    ".f4v": "video/x-f4v",
    ".mkv": "video/x-matroska",
    ".mk3d": "video/x-matroska",
    ".webm": "video/webm",
    ".mov": "video/quicktime",
    ".qt": "video/quicktime",
    ".avi": "video/x-msvideo",
    ".divx": "video/x-msvideo",
    ".xvid": "video/x-msvideo",
    ".wmv": "video/x-ms-wmv",
    ".asf": "video/x-ms-asf",
    ".wm": "video/x-ms-wm",
    ".wtv": "video/x-ms-wtv",
    ".dvr-ms": "video/x-ms-dvr",
    ".flv": "video/x-flv",
    ".ts": "video/mp2t",
    ".m2ts": "video/mp2t",
    ".mts": "video/mp2t",
    ".m2t": "video/mp2t",
    ".mpg": "video/mpeg",
    ".mpeg": "video/mpeg",
    ".mpe": "video/mpeg",
    ".m1v": "video/mpeg",
    ".m2v": "video/mpeg",
    ".mpv": "video/mpeg",
    ".m2p": "video/mpeg",
    ".mpg2": "video/mpeg",
    ".vob": "video/mpeg",
    ".vro": "video/mpeg",
    ".3gp": "video/3gpp",
    ".3gpp": "video/3gpp",
    ".3g2": "video/3gpp2",
    ".3gp2": "video/3gpp2",
    ".ogv": "video/ogg",
    ".ogm": "video/ogg",
    ".rm": "video/x-pn-realvideo",
    ".rmvb": "video/x-pn-realvideo",
    ".dv": "video/dv",
    ".mxf": "video/mxf",
    ".nut": "video/x-nut",
    ".amv": "video/x-amv",
    ".h264": "video/h264",
    ".264": "video/h264",
    ".avc": "video/avc",
    ".h265": "video/h265",
    ".265": "video/h265",
    ".hevc": "video/h265",
    ".ivf": "video/x-ivf",
    ".y4m": "video/x-yuv4mpeg",
    ".bik": "video/vnd.radgamettools.bik",
    ".bk2": "video/vnd.radgamettools.bik",
    ".smk": "video/vnd.radgamettools.smacker",
    ".fli": "video/fli",
    ".flc": "video/fli",
    ".roq": "video/x-roq",
    ".gxf": "video/gxf",
    ".m3u8": "application/vnd.apple.mpegurl",
}

# 与 CloudMediaCache._durationPrefix 完全一致：每段必须是两位数字，
# 这样日期形式的文件名不会被误认成时长
DURATION_PREFIX = re.compile(r"^(\d{2})\.(\d{2})\.(\d{2})_")
# 雪碧图在缩略图名字末尾加 `~列x行`（放在 .jpg 之前），长度只多 5 个字符左右
SPRITE_TAG = re.compile(r"~(\d{1,2})x(\d{1,2})$")
