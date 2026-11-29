"""雪碧图取帧节奏：每个视频至少处理一段时间，上游读取均匀铺开。

115 的 WAF 不只按请求总数拦截，还会看「打开新文件/并发读取的速度」：快速路径
把单个视频压到 30–100 秒就能取完，连续切换文件仍然会触发风控。这里给每个正在
生成雪碧图的视频一个节奏：

- 把目标时长（``min_seconds`` 到 1.15 倍之间随机）均匀分成 count 个时间点，
  第 i 个上游读取最早在第 ``i × 目标时长 / (count - 1)`` 秒发出
  （count = 雪碧图帧数）；
- 处理结束时（含上传）还不到 ``min_seconds`` 秒就再补足；
- 视频本身已经超过这个时长（大索引、慢服务器、重试）时，时间点早就过了，
  不会额外等待，保持原来的速度。

等待按绝对时间计算，而不是「上一次请求 + 间隔」：后者会让本来就慢的视频更慢，
这正是旧版 1.17.7 被撤销后需要改进的地方。取消（Ctrl+C）时等待立即返回。

同样基于绝对时间的 ``hold_min_seconds`` 仍用于所有模式：跳过短片/不支持编码时
每个视频至少停几秒，避免连续快速切换文件。
"""
from __future__ import annotations

import random
import threading
import time

from . import runtime

MIN_VIDEO_SECONDS_RATIO = 1.5
# 雪碧图节奏在上限内随机（75–86.25 秒），避免固定 3 秒一次的死板节奏
SPRITE_PACE_RATIO = 1.15


def target_seconds(min_seconds: float) -> float:
    """本次视频的目标用时：min_seconds 到 1.5 倍之间随机；0 表示不限制。"""
    if min_seconds <= 0:
        return 0.0
    return min_seconds * random.uniform(1.0, MIN_VIDEO_SECONDS_RATIO)


def hold_min_seconds(started_at: float, min_seconds: float) -> float:
    """视频用时不足目标值时补足等待，返回实际等待的秒数（0 表示无需等待）。"""
    target = target_seconds(min_seconds)
    if target <= 0:
        return 0.0
    delay = started_at + target - time.monotonic()
    if delay <= 0:
        return 0.0
    runtime.cancel_event.wait(delay)
    return delay


class SpritePacer:
    """一个视频的取帧节奏；线程安全，可被多个取帧工作线程共用。

    ``count`` 是雪碧图帧数（列×行），也是这次视频计划发出的读取次数。索引/文件头
    这类前置读取不占时间点，它们花掉的时间会让后面的时间点自然往后顺延；全部
    读取完成后由 :meth:`finish` 兜底，保证整个视频不少于 ``min_seconds``。
    """

    def __init__(
        self,
        count: int,
        min_seconds: float,
        started_at: float | None = None,
    ) -> None:
        self.count = max(1, count)
        self.min_seconds = max(0.0, min_seconds)
        self.started_at = time.monotonic() if started_at is None else started_at
        self.target = (
            self.min_seconds * random.uniform(1.0, SPRITE_PACE_RATIO)
            if self.min_seconds > 0
            else 0.0
        )
        self._lock = threading.Lock()
        self._slots = 0

    @property
    def enabled(self) -> bool:
        return self.target > 0

    def interval(self) -> float:
        """相邻两个读取时间点的间隔（秒），用于日志。"""
        return self.target / max(1, self.count - 1) if self.enabled else 0.0

    def wait(self) -> None:
        """领取下一个读取时间点；时点已过（请求本身较慢）时立即返回。"""
        if not self.enabled:
            return
        with self._lock:
            slot = self._slots
            self._slots += 1
        deadline = self.started_at + self.target * slot / max(1, self.count - 1)
        delay = deadline - time.monotonic()
        if delay > 0:
            runtime.cancel_event.wait(delay)

    def finish(self) -> float:
        """补足视频的最短处理时间，返回实际补等的秒数（0 表示已经够久）。"""
        if not self.enabled:
            return 0.0
        delay = self.started_at + self.target - time.monotonic()
        if delay <= 0:
            return 0.0
        runtime.cancel_event.wait(delay)
        return delay
