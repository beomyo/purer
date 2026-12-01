"""目录扫描缓存：已经检查完的文件夹不再重复列目录。

每次启动都从根目录递归列一遍源文件夹，同时读一遍缓存镜像目录（每个文件夹
1–2 个 PROPFIND）。大库有几百上千个文件夹，而 115 对请求速率敏感：扫描阶段
本身就可能把账号打进风控，扫完之后才轮到真正生成缩略图。

这里把「这个文件夹已经检查过、里面没有待处理视频」记到 ``scan_cache.json``：

- 记录按 源根 + 缓存根 + 模式/格子/时长下限 区分（``signature``），设置变了自动作废；
- 已完成的文件夹直接跳过，只沿记录的子目录继续往下走，一个列目录请求都不发；
  记录**不会过期**，需要重新检查时用 ``--rescan``（或启动时输入 r）；
- 列目录失败、有视频失败、还有待处理视频时，不记录完成，下次运行会重新检查；
- 文件夹里只有失败清单里的视频时仍记为完成，同时记下这些失败记录的键：下次
  运行只有当这些记录都还在 failed_videos.json 里才跳过，删掉清单后会自动重扫；
- 启动时可以在「继续扫描」和「从头扫描」之间选择；「从头扫描」只重新检查目录，
  不会重新生成已有的缩略图。

代价：源目录新增或删除的视频要等下一次 ``--rescan`` 才会被发现。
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

CACHE_VERSION = 2      # 旧记录（有有效期、失败目录可能被误记为已完成）一次性作废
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

    def __init__(self, path: Path, signature: str, enabled: bool = True) -> None:
        self.path = path
        self.signature = signature
        self._enabled = bool(enabled)
        self._lock = threading.Lock()
        self._folders: dict[str, dict] = {}
        self._dirty = 0
        self._load()
        atexit.register(self.flush)

    @property
    def enabled(self) -> bool:
        return self._enabled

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
            failed = item.get("failed")
            loaded[url] = {
                "checked": checked,
                "done": bool(item.get("done")),
                "dirs": [str(child) for child in dirs] if isinstance(dirs, list) else [],
                "failed": [str(key) for key in failed] if isinstance(failed, list) else [],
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

    def skip(
        self,
        folder_url: str,
        failed_still_present=None,
    ) -> FolderRecord | None:
        """本轮可以直接跳过时返回记录（带子目录），否则返回 None。

        文件夹只有失败清单里的视频时也能跳过，但会检查这些记录是否还在：
        ``failed_still_present(key)`` 返回 False（例如删掉了 failed_videos.json）
        就重新检查该文件夹，让重试立刻生效。记录本身不设有效期。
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
        if checked <= 0:
            return None
        failed = [str(key) for key in (item.get("failed") or ()) if isinstance(key, str)]
        if failed:
            if failed_still_present is None:
                return None
            try:
                if any(not failed_still_present(key) for key in failed):
                    return None
            except Exception:
                return None
        return FolderRecord(checked=checked, dirs=tuple(item.get("dirs") or ()))

    def mark(
        self,
        folder_url: str,
        done: bool,
        dirs: tuple[str, ...] | list[str] = (),
        failed: tuple[str, ...] | list[str] = (),
    ) -> None:
        """记录一个文件夹本轮的检查结果；目录缓存关闭时不写入。"""
        if not self.enabled:
            return
        record = {
            "checked": time.time(),
            "done": bool(done),
            "dirs": [normalize_folder(child) for child in dirs],
            "failed": [str(key) for key in failed],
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
