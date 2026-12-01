"""目录扫描缓存：已经检查完的文件夹不再重复列目录。

每次启动都从根目录递归列一遍源文件夹，同时读一遍缓存镜像目录（每个文件夹
1–2 个 PROPFIND）。大库有几百上千个文件夹，而 115 对请求速率敏感：扫描阶段
本身就可能把账号打进风控，扫完之后才轮到真正生成缩略图。

这里把「这个文件夹已经检查过、里面没有待处理视频」记到 ``scan_cache.json``：

- 记录按 源根 + 缓存根 + 模式/格子/时长下限 区分（``signature``），设置变了自动作废；
- 已完成的文件夹在有效期（默认 12 小时）内直接跳过，只沿记录的子目录继续往下走，
  一个列目录请求都不发；列目录失败、有视频失败或本次还有待处理视频的文件夹
  不记录完成，下次运行会重新检查；
- 启动时可以在「继续扫描」和「从头扫描」之间选择，``--rescan`` 强制从头；
  「从头扫描」只重新检查目录，不会重新生成已有的缩略图。

代价：有效期内在源目录新增或删除的视频，要等缓存过期（或 ``--rescan``）才会被发现。
"""
from __future__ import annotations

import atexit
import json
import os
import threading
import time
from dataclasses import dataclass
from pathlib import Path

from .console import log
from .urls import _url_key, normalize_folder

CACHE_VERSION = 1
SAVE_EVERY = 10          # 每记录这么多个文件夹落盘一次，Ctrl+C/崩溃时最多丢这些
MAX_ENTRIES = 100000     # 记录上限，避免长期运行把文件撑得太大


@dataclass(frozen=True)
class FolderRecord:
    """一个已检查完的文件夹：检查时间 + 子目录（用于跳过时继续往下走）。"""

    checked: float
    dirs: tuple[str, ...]


def _key(url: str) -> str:
    """文件夹的稳定键：忽略百分号编码、大小写主机名与结尾斜杠的差异。"""
    scheme, netloc, path = _url_key(url)
    return f"{scheme}://{netloc}{path}"


def scan_signature(
    source_root: str,
    cache_root: str,
    mode: str,
    grid: tuple[int, int],
    min_duration: float,
) -> str:
    """目录缓存的作用域：源根、缓存根、模式、雪碧图格子与时长下限。

    任何一项变化都会让旧记录失效（例如统计「已存在」的口径变了），
    避免把别的设置下得出的「已完成」当成这次的结论。
    """
    cols, rows = grid
    return (
        f"{_key(source_root)}|{_key(cache_root)}|{mode}|{cols}x{rows}"
        f"|{float(min_duration):g}"
    )


class ScanCache:
    """``scan_cache.json`` 的读写；线程安全，退出时自动落盘。"""

    def __init__(self, path: Path, signature: str, ttl_seconds: float) -> None:
        self.path = path
        self.signature = signature
        self.ttl = max(0.0, float(ttl_seconds))
        self._lock = threading.Lock()
        self._folders: dict[str, dict] = {}
        self._dirty = 0
        self._load()
        atexit.register(self.flush)

    @property
    def enabled(self) -> bool:
        return self.ttl > 0

    @property
    def ttl_hours(self) -> float:
        return self.ttl / 3600.0

    def _load(self) -> None:
        if not self.enabled:
            return
        try:
            with open(self.path, "r", encoding="utf-8") as handle:
                data = json.load(handle)
        except (OSError, json.JSONDecodeError):
            return
        if not isinstance(data, dict):
            return
        if data.get("version") != CACHE_VERSION or data.get("signature") != self.signature:
            return
        folders = data.get("folders")
        if not isinstance(folders, dict):
            return
        loaded: dict[str, dict] = {}
        for url, item in folders.items():
            if not isinstance(url, str) or not isinstance(item, dict):
                continue
            try:
                checked = float(item.get("checked") or 0)
            except (TypeError, ValueError):
                continue
            dirs = item.get("dirs")
            loaded[url] = {
                "checked": checked,
                "done": bool(item.get("done")),
                "dirs": [str(child) for child in dirs] if isinstance(dirs, list) else [],
            }
        self._folders = loaded

    def has_records(self) -> bool:
        with self._lock:
            return bool(self._folders)

    def stats(self) -> tuple[int, int, float | None]:
        """返回（记录数，已完成数，最近一次检查时间）。"""
        with self._lock:
            items = list(self._folders.values())
        done = sum(1 for item in items if item.get("done"))
        checked = max((float(item.get("checked") or 0) for item in items), default=0.0)
        return len(items), done, (checked or None)

    def skip(self, folder_url: str) -> FolderRecord | None:
        """本轮可以直接跳过时返回记录（带子目录），否则返回 None。

        只有「上次检查完时没有待处理视频」且还在有效期内的文件夹才会被跳过。
        """
        if not self.enabled:
            return None
        key = _key(folder_url)
        with self._lock:
            item = self._folders.get(key)
            if not item or not item.get("done"):
                return None
            item = dict(item)
        checked = float(item.get("checked") or 0)
        if checked <= 0 or time.time() - checked > self.ttl:
            return None
        return FolderRecord(checked=checked, dirs=tuple(item.get("dirs") or ()))

    def mark(self, folder_url: str, done: bool, dirs: tuple[str, ...] | list[str] = ()) -> None:
        """记录一个文件夹本轮的检查结果；目录缓存关闭（ttl = 0）时不写入。"""
        if not self.enabled:
            return
        record = {
            "checked": time.time(),
            "done": bool(done),
            "dirs": [normalize_folder(child) for child in dirs],
        }
        with self._lock:
            self._folders[_key(folder_url)] = record
            self._dirty += 1
            if self._dirty >= SAVE_EVERY:
                self._save_locked()

    def flush(self) -> None:
        """把缓存写回磁盘（进程退出时也会调用）。"""
        with self._lock:
            if self._dirty:
                self._save_locked()

    def _save_locked(self) -> None:
        self._dirty = 0
        if len(self._folders) > MAX_ENTRIES:
            newest = sorted(
                self._folders.items(),
                key=lambda item: float(item[1].get("checked") or 0),
                reverse=True,
            )[:MAX_ENTRIES]
            self._folders = dict(newest)
        data = {
            "version": CACHE_VERSION,
            "signature": self.signature,
            "updated": time.time(),
            "folders": self._folders,
        }
        tmp = self.path.with_name(self.path.name + ".tmp")
        try:
            with open(tmp, "w", encoding="utf-8") as handle:
                json.dump(data, handle, ensure_ascii=False, separators=(",", ":"))
            os.replace(tmp, self.path)
        except OSError as exc:
            log(f"保存目录缓存 {self.path.name} 失败（不影响刮削）：{exc}")
            try:
                os.unlink(tmp)
            except OSError:
                pass
