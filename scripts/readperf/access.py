#!/usr/bin/env python3
"""Read through a mounted drive the way a Finder preview does, and time each step.

Steps (all reads are unbuffered ``os.pread`` calls on a file kept open, like Quick Look):

  list       list the mount's root folder
  small      read the small file (a 200 KB "PDF") whole, 256 KiB at a time
  first      open the big file (a 300 MB "MP4") and read its first 256 KiB
  last       read its last 256 KiB
  middle     read the 256 KiB in its middle
  first2     read the first 256 KiB again
  seq20      read its first 20 MiB in order, 256 KiB at a time (playback starting); stops
             early, and says so, once it has run longer than --seq-budget seconds
  play       only with --play: read the rest of the big file to its end (a full playback),
             recording the cache folder's size when it finishes

For each step it prints the seconds taken, the requests the origin received and the bytes the
origin sent while the step ran (from the origin's /__stats). Throughout, and for --settle
seconds after the big file is closed, it samples the size on disk of --cache-dir (allocated
blocks, so sparse cache files count only what they hold) and prints the peak, the size at the
end of the settle time, and when the cache first fell back to (near) zero after closing.

With --many-dir, one more step runs after the settle time, so it cannot change the figures
above:

  eight      a Finder folder of videos in icon view: list the folder, then read the first and
             last 2 MiB of each of its .mp4 files, --many-at-once (8) files at a time, each kept
             open until all are done; 2 s after it starts, a small file in the same folder
             (--busy-file) is read whole, as a preview opened meanwhile. Reported only: the
             seconds for the whole step and for each file (open to last byte), the preview's
             seconds, and the origin's requests and bytes.

Prints a human table to stderr and one JSON object to stdout. Standard library only.
"""

import argparse
import json
import os
import statistics
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
import time
import urllib.request

PIECE = 256 * 1024
NEAR_ZERO = 64 * 1024


def disk_use(folder):
    total = 0
    for parent, _dirs, files in os.walk(folder):
        for name in files:
            try:
                total += os.lstat(os.path.join(parent, name)).st_blocks * 512
            except FileNotFoundError:
                pass
    return total


class Sampler(threading.Thread):
    def __init__(self, folder, period):
        super().__init__(daemon=True)
        self.folder, self.period = folder, period
        self.samples = []
        self.halt = threading.Event()

    def run(self):
        while not self.halt.is_set():
            self.samples.append((time.monotonic(), disk_use(self.folder)))
            self.halt.wait(self.period)

    def peak(self):
        return max((size for _t, size in self.samples), default=0)


def origin_stats(url):
    with urllib.request.urlopen(url, timeout=10) as reply:
        return json.load(reply)


def read_span(fd, offset, length):
    got = 0
    while got < length:
        piece = os.pread(fd, min(PIECE, length - got), offset + got)
        if not piece:
            break
        got += len(piece)
    return got


def many_at_once(args):
    """The 'eight' step: thumbnails of a folder of videos, --many-at-once files at a time."""
    folder = os.path.join(args.mount, args.many_dir)
    edge = 2 * 1024 * 1024
    before = origin_stats(args.stats_url)
    t_list = time.monotonic()
    names = sorted(n for n in os.listdir(folder) if n.endswith(".mp4"))
    list_secs = time.monotonic() - t_list
    fds, lock = [], threading.Lock()

    def thumbnail(name):
        t0 = time.monotonic()
        fd = os.open(os.path.join(folder, name), os.O_RDONLY)
        with lock:
            fds.append(fd)
        size = os.fstat(fd).st_size
        got = read_span(fd, 0, edge) + read_span(fd, max(0, size - edge), edge)
        return time.monotonic() - t0, got

    def preview():
        time.sleep(2.0)
        t0 = time.monotonic()
        fd = os.open(os.path.join(folder, args.busy_file), os.O_RDONLY)
        try:
            got = read_span(fd, 0, os.fstat(fd).st_size)
        finally:
            os.close(fd)
        return time.monotonic() - t0, got

    t0 = time.monotonic()
    try:
        with ThreadPoolExecutor(1) as side, ThreadPoolExecutor(args.many_at_once) as pool:
            busy = side.submit(preview)
            per_file = list(pool.map(thumbnail, names))
            busy_secs, busy_read = busy.result()
    finally:
        for fd in fds:
            os.close(fd)
    secs = time.monotonic() - t0
    after = origin_stats(args.stats_url)
    times = [t for t, _got in per_file]
    record = {"files": len(names), "expected": args.many_expected,
              "at_once": args.many_at_once, "list_secs": round(list_secs, 2),
              "file_secs": [round(t, 1) for t in times],
              "secs": round(secs, 1),
              "file_secs_min": round(min(times), 1) if times else None,
              "file_secs_median": round(statistics.median(times), 1) if times else None,
              "file_secs_max": round(max(times), 1) if times else None,
              "read": sum(got for _t, got in per_file),
              "busy_file_secs": round(busy_secs, 2), "busy_file_read": busy_read,
              "requests": after["started"] - before["started"],
              "bytes": after["bytes"] - before["bytes"],
              "cache_at_end": disk_use(args.cache_dir)}
    print("  eight   %7.1f s  %3d req  %9.1f KiB from origin  %d files, %d at once, each %s-%s s "
          "(median %s s); a preview opened meanwhile took %.2f s" % (
              secs, record["requests"], record["bytes"] / 1024, len(names), args.many_at_once,
              record["file_secs_min"], record["file_secs_max"], record["file_secs_median"],
              busy_secs), file=sys.stderr, flush=True)
    if args.many_expected and len(names) != args.many_expected:
        print(f"  eight: ONLY {len(names)} of {args.many_expected} files listed", file=sys.stderr,
              flush=True)
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--mount", required=True)
    parser.add_argument("--small", default="doc.pdf")
    parser.add_argument("--big", default="video.mp4")
    parser.add_argument("--stats-url", required=True)
    parser.add_argument("--cache-dir", required=True)
    parser.add_argument("--settle", type=float, default=60.0,
                        help="seconds to keep sampling the cache after closing (default 60)")
    parser.add_argument("--sample", type=float, default=0.25)
    parser.add_argument("--seq-budget", type=float, default=60.0,
                        help="stop the 20 MiB read after this many seconds (default 60)")
    parser.add_argument("--play", action="store_true",
                        help="after seq20, read the rest of the big file (a full playback)")
    parser.add_argument("--out", help="also write the result here, updated after every step")
    parser.add_argument("--many-dir", help="folder in the mount for the 'eight' step (after the "
                        "settle time); without it the step does not run")
    parser.add_argument("--many-at-once", type=int, default=8)
    parser.add_argument("--many-expected", type=int,
                        help="how many .mp4 files --many-dir holds; fewer listed is reported")
    parser.add_argument("--busy-file", default="busy.pdf",
                        help="small file in --many-dir read whole while the 'eight' step runs")
    args = parser.parse_args()

    sampler = Sampler(args.cache_dir, args.sample)
    sampler.start()
    steps = []
    state = {"fd": None, "size": None}
    big_path = os.path.join(args.mount, args.big)

    def step(name, action):
        before = origin_stats(args.stats_url)
        t0 = time.monotonic()
        detail = action()
        secs = time.monotonic() - t0
        after = origin_stats(args.stats_url)
        record = {"step": name, "secs": round(secs, 3),
                  "requests": after["started"] - before["started"],
                  "bytes": after["bytes"] - before["bytes"],
                  "cache": sampler.samples[-1][1] if sampler.samples else 0}
        record.update(detail or {})
        steps.append(record)
        save({"steps": steps, "complete": False})
        print("  %-7s %7.2f s  %3d req  %9.1f KiB from origin  %s" % (
            name, secs, record["requests"], record["bytes"] / 1024,
            json.dumps(detail) if detail else ""), file=sys.stderr, flush=True)

    def do_list():
        return {"entries": len(os.listdir(args.mount))}

    def do_small():
        fd = os.open(os.path.join(args.mount, args.small), os.O_RDONLY)
        try:
            size = os.fstat(fd).st_size
            return {"read": read_span(fd, 0, size), "size": size}
        finally:
            os.close(fd)

    def do_first():
        state["fd"] = os.open(big_path, os.O_RDONLY)
        state["size"] = os.fstat(state["fd"]).st_size
        return {"read": read_span(state["fd"], 0, PIECE)}

    def do_last():
        return {"read": read_span(state["fd"], state["size"] - PIECE, PIECE)}

    def do_middle():
        return {"read": read_span(state["fd"], (state["size"] // 2) & ~(PIECE - 1), PIECE)}

    def do_first2():
        return {"read": read_span(state["fd"], 0, PIECE)}

    def do_seq():
        wanted, got, t0 = 20 * 1024 * 1024, 0, time.monotonic()
        while got < wanted and time.monotonic() - t0 < args.seq_budget:
            piece = os.pread(state["fd"], min(PIECE, wanted - got), got)
            if not piece:
                break
            got += len(piece)
        secs = time.monotonic() - t0
        return {"read": got, "budget_hit": got < wanted,
                "MiB_per_s": round(got / 1048576 / secs, 2) if secs else None}

    def do_play():
        offset, size, t0 = 20 * 1024 * 1024, state["size"], time.monotonic()
        while offset < size and time.monotonic() - t0 < args.seq_budget * 4:
            piece = os.pread(state["fd"], min(4 * PIECE, size - offset), offset)
            if not piece:
                break
            offset += len(piece)
        return {"read": offset - 20 * 1024 * 1024, "budget_hit": offset < size,
                "cache_at_end": disk_use(args.cache_dir)}

    def save(result):
        if args.out:
            with open(args.out + ".part", "w") as out:
                json.dump(result, out)
            os.replace(args.out + ".part", args.out)

    t_begin = time.monotonic()
    try:
        step("list", do_list)
        step("small", do_small)
        step("first", do_first)
        step("last", do_last)
        step("middle", do_middle)
        step("first2", do_first2)
        step("seq20", do_seq)
        if args.play:
            step("play", do_play)
    finally:
        if state["fd"] is not None:
            os.close(state["fd"])
    t_closed = time.monotonic()
    peak_open = sampler.peak()
    closed_stats = origin_stats(args.stats_url)
    time.sleep(args.settle)
    sampler.halt.set()
    sampler.join()
    end_size = disk_use(args.cache_dir)
    after_stats = origin_stats(args.stats_url)
    given_back = None
    for when, size in sampler.samples:
        if when >= t_closed and size <= NEAR_ZERO:
            given_back = round(when - t_closed, 1)
            break
    result = {
        "steps": steps,
        "total_secs": round(t_closed - t_begin, 3),
        "cache_peak": max(peak_open, sampler.peak()),
        "cache_peak_while_open": peak_open,
        "cache_at_close": next((s for w, s in sampler.samples if w >= t_closed), end_size),
        "cache_after_settle": end_size,
        "settle_secs": args.settle,
        "given_back_after_secs": given_back,
        "origin_bytes_after_close": after_stats["bytes"] - closed_stats["bytes"],
        "origin_requests_after_close": after_stats["started"] - closed_stats["started"],
        "complete": True,
    }
    save(result)
    print("  cache peak %.1f KiB, %.1f KiB %ds after closing, back to near zero %s" % (
        result["cache_peak"] / 1024, end_size / 1024, args.settle,
        "after %ss" % given_back if given_back is not None else "not within the settle time"),
        file=sys.stderr, flush=True)
    if args.many_dir:
        result["eight"] = many_at_once(args)
        save(result)
    json.dump(result, sys.stdout)
    print()
    return 0


if __name__ == "__main__":
    sys.exit(main())
