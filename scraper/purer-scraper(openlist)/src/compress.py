"""上传前的 JPEG 压缩（caesiumclt）。

缩略图和雪碧图由本地 ffmpeg 以较高画质编码，再交给 caesiumclt 压一遍，
缓存文件能再小一截（雪碧图从 1MB 上限再降一截，缩略图也小 15%–30%）。

- 工具默认放在项目根目录 ``tools/caesiumclt/``，也接受 PATH 或 --caesium 指定；
- 找不到工具时启动阶段提示一次，之后照常上传未压缩的图片，不影响刮削；
- 压缩失败、结果比原图大、结果不是 JPEG 时一律保留原图；
- 线程安全：每个视频各自起一个 caesiumclt 进程，互不影响。
"""
from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import threading
from pathlib import Path

from .console import log
from .constants import DEFAULT_COMPRESS_QUALITY
from .paths import PROJECT_ROOT

TOOL_NAME = "caesiumclt"
TOOL_DIR = PROJECT_ROOT / "tools" / TOOL_NAME
DEFAULT_QUALITY = DEFAULT_COMPRESS_QUALITY
COMPRESS_TIMEOUT = 60.0

_lock = threading.Lock()
_tool: str | None = None
_quality = DEFAULT_QUALITY
_enabled = False
# 压缩失败的原因只提示一次，避免每个视频都刷一行
_warned: set[str] = set()


def executable_names() -> tuple[str, ...]:
    """Windows 上优先 .exe；其他平台按不带后缀的名字查找。"""
    if os.name == "nt":
        return (TOOL_NAME + ".exe", TOOL_NAME)
    return (TOOL_NAME,)


def find_tool(explicit: str | None = None, required: bool = False) -> str | None:
    """查找 caesiumclt：显式路径 → PATH → 项目内的 tools/caesiumclt。"""
    if explicit:
        candidate = Path(explicit)
        if candidate.is_file():
            return str(candidate)
        found = shutil.which(explicit)
        if found:
            return found
        if required:
            raise FileNotFoundError(f"找不到 caesiumclt：{explicit} 不是文件，也不在 PATH 中。")
        return None
    for name in executable_names():
        found = shutil.which(name)
        if found:
            return found
    for name in executable_names():
        candidate = TOOL_DIR / name
        if candidate.is_file():
            return str(candidate)
    return None


def configure(
    explicit: str | None = None,
    quality: int = DEFAULT_QUALITY,
    enabled: bool = True,
) -> str | None:
    """初始化压缩设置，返回 caesiumclt 路径（未启用或找不到时为 None）。

    显式指定了路径却找不到时抛出 FileNotFoundError，让调用方直接报错；
    没有指定、自动查找失败时只提示一次并跳过压缩。
    """
    global _tool, _quality, _enabled
    quality = max(1, min(100, int(quality)))
    tool = find_tool(explicit, required=bool(explicit)) if enabled else None
    with _lock:
        _tool = tool
        _quality = quality
        _enabled = bool(enabled and tool)
        _warned.clear()
    if enabled and tool is None:
        log(f"未找到 {TOOL_NAME}（{TOOL_DIR} 或 PATH 中都没有），上传前压缩已跳过。")
    return tool


def _warn_once(message: str) -> None:
    with _lock:
        if message in _warned:
            return
        _warned.add(message)
    log(f"  {message}")


def optimize_jpeg(data: bytes) -> bytes:
    """把一张 JPEG 压缩一遍；不可用、失败或没有变小时原样返回。"""
    with _lock:
        tool = _tool if _enabled else None
        quality = _quality
    if not tool or not data.startswith(b"\xff\xd8"):
        return data
    tmpdir = tempfile.mkdtemp(prefix="purer-caesium-")
    try:
        source = os.path.join(tmpdir, "in.jpg")
        outdir = os.path.join(tmpdir, "out")
        os.mkdir(outdir)
        try:
            with open(source, "wb") as fh:
                fh.write(data)
            proc = subprocess.run(
                [tool, "-q", str(quality), "-o", outdir, source],
                capture_output=True,
                timeout=COMPRESS_TIMEOUT,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            _warn_once(f"caesiumclt 运行失败（{exc}），保留原图")
            return data
        output = os.path.join(outdir, "in.jpg")
        if proc.returncode != 0 or not os.path.isfile(output):
            detail = (proc.stderr or b"").decode("utf-8", "replace").strip()
            reason = detail[:200] or f"exit {proc.returncode}"
            _warn_once(f"caesiumclt 压缩失败（{reason}），保留原图")
            return data
        try:
            with open(output, "rb") as fh:
                compressed = fh.read()
        except OSError as exc:
            _warn_once(f"读取 caesiumclt 结果失败（{exc}），保留原图")
            return data
        if not compressed.startswith(b"\xff\xd8") or len(compressed) >= len(data):
            return data
        return compressed
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)
