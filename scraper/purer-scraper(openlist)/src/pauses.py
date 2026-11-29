"""运行节奏保护：长时间连续运行后休息；遇到 5xx 时暂停并递增退避。

暂停统一由 :class:`RestScheduler` 触发，并写入 :mod:`src.runtime` 的全局暂停闸门：

- 主线程在打开下一个视频前调用 :meth:`RestScheduler.rest_if_due`；
- 已经在并发的任务会在下一次 Range/抽帧前（``RateLimiter.wait``）停下来；
- Ctrl+C 会立刻打断暂停。

5xx 的退避只在“暂停之后收到的 5xx”才升级。同一个并发批次里、暂停开始前就已经
在跑的任务，失败不会重复累加，避免 jobs>1 时一次风控被放大好几次。
"""
from __future__ import annotations

import time

from . import runtime
from .console import dim, green, log, red


class RestScheduler:
    def __init__(
        self,
        run_minutes: float,
        rest_minutes: float,
        server_pause_minutes: float,
        server_pause_factor: float,
    ) -> None:
        self.run_seconds = max(0.0, float(run_minutes) * 60)
        self.rest_seconds = max(0.0, float(rest_minutes) * 60)
        self.server_seconds = max(0.0, float(server_pause_minutes) * 60)
        self.factor = max(1.0, float(server_pause_factor))
        self._segment_started = time.monotonic()
        self._level = 0
        self._last_pause_started = -1.0

    @property
    def enabled(self) -> bool:
        return self.rest_seconds > 0 or self.server_seconds > 0

    def describe(self) -> str:
        parts: list[str] = []
        if self.run_seconds > 0 and self.rest_seconds > 0:
            parts.append(
                f"连续运行 {self.run_seconds / 60:g} 分钟后休息 "
                f"{self.rest_seconds / 60:g} 分钟"
            )
        if self.server_seconds > 0:
            text = f"遇到 5xx 暂停 {self.server_seconds / 60:g} 分钟"
            if self.factor > 1:
                text += f"，仍未恢复则每次 ×{self.factor:g}"
            parts.append(text)
        return "；".join(parts)

    def _pause(self, seconds: float, reason: str) -> None:
        if seconds <= 0:
            return
        started = time.monotonic()
        self._last_pause_started = started
        runtime.set_pause_deadline(started + seconds)
        resume = time.strftime("%H:%M:%S", time.localtime(time.time() + seconds))
        log(red(f"{reason}：暂停 {seconds / 60:g} 分钟（约 {resume} 继续）。"))
        runtime.wait_if_paused()
        runtime.clear_pause()
        # 休息也算打断了连续运行，重新开始计时
        self._segment_started = time.monotonic()
        if not runtime.cancel_event.is_set():
            log(green("暂停结束，继续刮削。"))

    def rest_if_due(self) -> None:
        """打开下一个文件前调用；连续运行够久就休息一次。"""
        if self.run_seconds <= 0 or self.rest_seconds <= 0:
            return
        runtime.wait_if_paused()
        if time.monotonic() - self._segment_started < self.run_seconds:
            return
        self._pause(
            self.rest_seconds,
            f"已连续运行 {self.run_seconds / 60:g} 分钟",
        )

    def server_error(self, task_started_at: float) -> None:
        """视频级 5xx 失败：暂停后继续；下一次仍然 5xx 就按倍数加大间隔。"""
        if self.server_seconds <= 0:
            return
        if task_started_at < self._last_pause_started:
            # 这个任务在暂停开始前就已经在跑了：属于同一波失败的余波，不重复升级
            return
        self._level += 1
        seconds = self.server_seconds * (self.factor ** (self._level - 1))
        self._pause(seconds, f"遇到服务器 5xx（第 {self._level} 次）")

    def video_ok(self) -> None:
        """有视频成功（或成功读到时长后被跳过），说明上游已恢复，退避归位。"""
        if self._level:
            self._level = 0
            log(dim("上游已恢复，5xx 暂停间隔重置为基准值。"))
