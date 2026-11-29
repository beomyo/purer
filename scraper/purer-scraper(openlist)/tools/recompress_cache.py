#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""临时脚本：把缓存里已经生成的缩略图/雪碧图重新压一遍。

刮削器现在会在上传前用 caesiumclt 压缩；这个脚本用于处理**在此之前**已经上传到
缓存里的图片：从缓存 WebDAV 下载每张 `.jpg`，压缩后比原图小时再上传覆盖。
只处理图片，不读源视频、不碰失败标记。

UC 允许 16 并发，所以默认 `--jobs 16`。先跑 `--dry-run` 可以只统计能省多少。

用法（在刮削器目录下运行，读取同一个 scraper_config.json）：

    python tools/recompress_cache.py
    python tools/recompress_cache.py --dry-run
    python tools/recompress_cache.py --cache-folder http://host/dav/UC/cache/ --jobs 16
"""
from __future__ import annotations

import argparse
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parent.parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from src import compress  # noqa: E402
from src.cache import put_ensured  # noqa: E402
from src.constants import DEFAULT_COMPRESS_QUALITY  # noqa: E402
from src.console import bold, dim, green, red, setup_console, yellow  # noqa: E402
from src.paths import DEFAULT_CONFIG  # noqa: E402
from src.settings import config_text, load_config, password_for  # noqa: E402
from src.urls import display_url, is_under, normalize_folder  # noqa: E402
from src.webdav import Resource, WebDav, WebDavError  # noqa: E402

DEFAULT_JOBS = 16
DEFAULT_QUALITY = DEFAULT_COMPRESS_QUALITY
# 只比原图小一点点也上传没有意义：重复运行会把同一张图越压越糊。
# 省下的体积不到这个百分比就跳过（这批老图实测能省 15%–20%）。
DEFAULT_MIN_SAVING = 3.0


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="把缓存里已有的缩略图/雪碧图下载下来压缩后再上传（一次性脚本）。",
    )
    parser.add_argument("--cache-folder", help="缓存根文件夹的完整 URL；默认使用配置里的 cache_folder")
    parser.add_argument("--cache-server", help="缓存 WebDAV 地址；默认使用配置里的 cache_server")
    parser.add_argument("--cache-user", help="缓存 WebDAV 用户名；默认使用配置里的 cache_user")
    parser.add_argument("--cache-password", help="缓存 WebDAV 密码；默认使用配置里保存的密码")
    parser.add_argument(
        "--jobs", type=int, default=DEFAULT_JOBS,
        help=f"并发数，默认 {DEFAULT_JOBS}（UC 允许 16 并发）",
    )
    parser.add_argument(
        "--quality", type=int, default=DEFAULT_QUALITY,
        help=f"caesiumclt 压缩质量 1–100，默认 {DEFAULT_QUALITY}",
    )
    parser.add_argument("--caesium", help="caesiumclt 可执行文件路径；默认查找 tools/caesiumclt/ 与 PATH")
    parser.add_argument(
        "--min-saving", type=float, default=DEFAULT_MIN_SAVING,
        help=(
            "压缩后至少省下这个百分比才上传覆盖，默认 "
            f"{DEFAULT_MIN_SAVING:g}%（避免重复运行反复压缩、越压越糊）"
        ),
    )
    parser.add_argument("--limit", type=int, default=None, help="本次最多处理多少张图片（试跑用）")
    parser.add_argument("--dry-run", action="store_true", help="只下载并统计能省多少，不上传覆盖")
    parser.add_argument("--insecure", action="store_true", help="忽略 HTTPS 自签名证书错误")
    parser.add_argument("--proxy", help="WebDAV 使用的代理地址；默认直连")
    parser.add_argument("--retries", type=int, default=2, help="下载/上传失败的重试次数，默认 2")
    parser.add_argument("--config", default=str(DEFAULT_CONFIG), help="配置文件路径")
    return parser.parse_args(argv)


class Stats:
    """多线程共享的统计。"""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.files = 0
        self.compressed = 0
        self.skipped = 0
        self.failed = 0
        self.before = 0
        self.after = 0

    def bump(self, **values: int) -> None:
        with self.lock:
            for key, value in values.items():
                setattr(self, key, getattr(self, key) + value)

    def snapshot(self) -> tuple[int, int, int, int, int]:
        with self.lock:
            return self.files, self.compressed, self.skipped, self.failed, self.before - self.after

    def human_saved(self) -> str:
        saved = self.before - self.after
        if saved <= 0:
            return "0MB"
        return f"{saved / 1048576:.1f}MB"


def attempt(action, description: str, retries: int):
    """网络请求重试；最后一次的错误向上抛出。"""
    last: Exception | None = None
    for index in range(retries + 1):
        try:
            return action()
        except Exception as exc:  # noqa: BLE001 - 单张图片失败不能中断整轮
            last = exc
            if index < retries:
                print(f"  {description} 第 {index + 1} 次失败（{exc}），1.5s 后重试")
                time.sleep(1.5)
    assert last is not None
    raise last


def collect_images(client: WebDav, root: str) -> list[Resource]:
    """递归列出缓存根下的所有 .jpg。"""
    stack = [root]
    images: list[Resource] = []
    directories = 0
    failed_dirs = 0
    while stack:
        folder = stack.pop()
        try:
            entries = client.list(folder)
        except WebDavError as exc:
            failed_dirs += 1
            print(f"{red('✗')} 列目录失败 {display_url(folder)}：{exc}")
            continue
        directories += 1
        for entry in entries:
            if entry.is_dir:
                stack.append(entry.url)
            elif entry.name.lower().endswith(".jpg"):
                images.append(entry)
        if directories % 50 == 0:
            print(f"  已扫描 {directories} 个目录，找到 {len(images)} 张图片…", flush=True)
    print(
        f"  扫描完成：{directories} 个目录 · {len(images)} 张图片"
        + (f" · {failed_dirs} 个目录读取失败" if failed_dirs else "")
    )
    return images


def make_client(server: str, user: str, password: str, insecure: bool, proxy: str | None) -> WebDav:
    """每个线程一个客户端，避免共享「已确认目录」缓存互相等待。"""
    return WebDav(server, user, password, insecure=insecure, proxy=proxy)


def main(argv: list[str] | None = None) -> int:
    setup_console()
    args = parse_args(argv)
    if not 1 <= args.quality <= 100:
        print("--quality 必须在 1–100 之间。")
        return 2
    if args.jobs < 1:
        print("--jobs 必须是正整数。")
        return 2

    config = load_config(Path(args.config))
    server = (
        args.cache_server
        or config_text(config, "cache_server")
        or config_text(config, "server")
    )
    folder = args.cache_folder or config_text(config, "cache_folder")
    if not server or not folder:
        print("缺少缓存地址：请在 scraper_config.json 里保存过缓存设置，或用 --cache-server / --cache-folder 指定。")
        return 2
    server = normalize_folder(server)
    folder = normalize_folder(folder)
    if not is_under(folder, server):
        print(f"缓存文件夹必须位于缓存 WebDAV 服务 {display_url(server)} 之内。")
        return 2
    user = args.cache_user if args.cache_user is not None else (config_text(config, "cache_user") or "")
    if args.cache_password is not None:
        password = args.cache_password
    elif config_text(config, "cache_password") is not None:
        password = config_text(config, "cache_password") or ""
    elif sys.stdin.isatty():
        password = password_for("缓存 WebDAV ", None)
    else:
        password = ""

    try:
        tool = compress.configure(
            args.caesium or config_text(config, "caesium"),
            args.quality,
            enabled=True,
        )
    except FileNotFoundError as exc:
        print(exc)
        return 2
    if not tool:
        print("找不到 caesiumclt，无法压缩。请把工具放到 tools/caesiumclt/ 或用 --caesium 指定。")
        return 2
    print(f"压缩工具：{tool}（质量 {args.quality}）")

    client = make_client(server, user, password, args.insecure, args.proxy)
    try:
        client.test_connection()
    except (WebDavError, ValueError) as exc:
        print(f"连接失败：{exc}")
        return 2
    print(f"{green('✓')} 已连接 {display_url(server)}")
    print(f"缓存根：{display_url(folder)}")

    images = collect_images(client, folder)
    total = len(images)
    if args.limit is not None:
        images = images[: args.limit]
        print(f"本次只处理前 {len(images)} 张（--limit {args.limit}）。")
    if not images:
        print("没有需要处理的图片。")
        return 0

    stats = Stats()
    local = threading.local()

    def worker(entry: Resource) -> None:
        thread_client = getattr(local, "client", None)
        if thread_client is None:
            thread_client = make_client(server, user, password, args.insecure, args.proxy)
            local.client = thread_client
        try:
            data = attempt(
                lambda: thread_client.get_bytes(entry.url),
                f"下载 {entry.name}",
                args.retries,
            )
        except Exception as exc:  # noqa: BLE001
            stats.bump(files=1, failed=1)
            print(f"{red('✗')} 下载失败 {entry.name}：{exc}")
            return
        if not data.startswith(b"\xff\xd8"):
            stats.bump(files=1, skipped=1)
            return
        compressed = compress.optimize_jpeg(data)
        min_saving = max(0.0, args.min_saving) / 100.0
        if len(compressed) >= len(data) or (len(data) - len(compressed)) / len(data) < min_saving:
            stats.bump(files=1, skipped=1)
            return
        if args.dry_run:
            stats.bump(files=1, compressed=1, before=len(data), after=len(compressed))
            return
        try:
            attempt(
                lambda: put_ensured(thread_client, entry.url, compressed, "image/jpeg", folder),
                f"上传 {entry.name}",
                args.retries,
            )
        except Exception as exc:  # noqa: BLE001
            stats.bump(files=1, failed=1)
            print(f"{red('✗')} 上传失败 {entry.name}：{exc}")
            return
        stats.bump(files=1, compressed=1, before=len(data), after=len(compressed))

    started = time.monotonic()
    print()
    print(bold(f"开始压缩 {len(images)} 张图片 · 并发 {args.jobs}" + ("（dry-run）" if args.dry_run else "")))
    with ThreadPoolExecutor(max_workers=args.jobs) as executor:
        futures = [executor.submit(worker, entry) for entry in images]
        try:
            for index, _ in enumerate(as_completed(futures), 1):
                done, compressed_count, skipped, failed, saved = stats.snapshot()
                line = (
                    f"{done}/{len(images)} · 压缩 {compressed_count} · 跳过 {skipped} · "
                    f"失败 {failed} · 已省 {saved / 1048576:.1f}MB"
                )
                if sys.stdout.isatty():
                    sys.stdout.write("\r" + dim(line))
                    sys.stdout.flush()
                elif index % 50 == 0:
                    print(dim(line), flush=True)
        except KeyboardInterrupt:
            print("\n已中止：正在取消未开始的任务（已上传的图片不会回滚）。")
            for future in futures:
                future.cancel()
            return 130
    if sys.stdout.isatty():
        print()

    elapsed = time.monotonic() - started
    done, compressed_count, skipped, failed, saved = stats.snapshot()
    print()
    print(
        f"{bold(green('完成'))} · 用时 {elapsed:.0f}s · 图片 {done}/{len(images)} · "
        f"压缩 {compressed_count} · 跳过 {skipped} · {yellow('失败')} {failed}"
    )
    if stats.before:
        ratio = stats.after / stats.before * 100
        print(
            f"体积 {stats.before / 1048576:.1f}MB → {stats.after / 1048576:.1f}MB"
            f"（{ratio:.0f}%，省 {stats.human_saved()}）"
            + ("（dry-run，未上传）" if args.dry_run else "")
        )
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
