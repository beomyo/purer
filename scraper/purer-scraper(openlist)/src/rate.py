"""限速（与 App 一致：按文件夹计算，两次抽帧开始之间至少 1/rate 秒）。"""
from __future__ import annotations

import threading
import time

from . import runtime
from .constants import MIN_RATE
from .urls import _url_key

# ---------------------------------------------------------------------------
# 限速（与 App 一致：按文件夹计算，两次抽帧开始之间至少 1/rate 秒）
# ---------------------------------------------------------------------------


class RateLimiter:
    def __init__(self, rate: float) -> None:
        self.rate = rate if rate > 0 else MIN_RATE
        self.interval = 1.0 / self.rate
        self._lock = threading.Lock()
        self._next_at: dict[tuple[str, str, str], float] = {}

    def wait(self, folder: str) -> None:
        # 长时间休息或 5xx 退避期间，已经在跑的任务也不要再发新请求。
        runtime.wait_if_paused()
        key = _url_key(folder)
        with self._lock:
            now = time.monotonic()
            start = max(now, self._next_at.get(key, now))
            self._next_at[key] = start + self.interval
        delay = start - now
        if delay > 0:
            time.sleep(delay)


class ScanPacer:
    """目录扫描限速：两次列目录（PROPFIND）之间至少间隔 1/scan_rate 秒。

    与抽帧限速分开计算：扫描只在启动阶段发生，整轮共用一个节奏，不按文件夹分别
    计算；源目录和缓存镜像目录也共用同一个预算。按绝对时间排队，多个并发扫描
    线程会依次通过；休息/5xx 暂停期间同样停下，Ctrl+C 立即返回。

    rate 为 0 时完全不停顿（返回 True 表示可以继续）。
    """

    def __init__(self, rate: float) -> None:
        self.rate = max(0.0, float(rate))
        self.interval = (1.0 / self.rate) if self.rate > 0 else 0.0
        self._lock = threading.Lock()
        self._next_at = 0.0

    @property
    def enabled(self) -> bool:
        return self.interval > 0

    def wait(self) -> bool:
        """等到下一个请求时点；被取消时返回 False。"""
        runtime.wait_if_paused()
        if runtime.cancel_event.is_set():
            return False
        if not self.enabled:
            return True
        with self._lock:
            now = time.monotonic()
            start = max(now, self._next_at)
            self._next_at = start + self.interval
        delay = start - now
        if delay > 0 and runtime.cancel_event.wait(delay):
            return False
        return not runtime.cancel_event.is_set()
