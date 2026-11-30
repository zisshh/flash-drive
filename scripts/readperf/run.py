#!/usr/bin/env python3
"""Drive scripts/readperf.sh: mount a delayed stand-in remote with route a's argv, time a preview.

For each candidate flag set it:

1. starts origin.py (a local HTTP origin with a first-byte delay and a throughput cap) on a
   fresh request log,
2. writes an rclone config whose only remote is ``origin``, of type ``http``, pointing at it,
3. builds the ``rclone nfsmount`` argv from route a's golden file
   (FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/argv/a.golden.txt), replacing only the
   remote, the paths and the ports, then applies the candidate's changes,
4. starts rclone with the golden file's environment (HOME and TMPDIR moved into the run
   folder), waits for the mount, records ``nfsstat -m`` for it,
5. runs access.py against the mount,
6. stops rclone by its pid (SIGTERM, which unmounts) and makes sure the mount is gone,
7. summarises the origin's request log.

Everything is written under --workdir/runs/<time>-<candidate>/. At the end, unless
--keep-data, the stand-in files (--workdir/origin-data/) and each run's cache/ are removed once
rclone and the origin have stopped and the mount is gone. Standard library only.
"""

import argparse
import json
import os
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
GOLDEN = os.path.join("FlashDriveCore", "Tests", "FlashDriveCoreTests", "Fixtures", "argv",
                      "a.golden.txt")
MiB = 1024 * 1024

# Each candidate is a list of changes to the shipped argv: ("set", flag, value) replaces the
# flag's value or appends the flag; ("drop", flag) removes the flag and its value; ("o", option)
# adds "-o option" (passed to mount_nfs).
CANDIDATES = {
    "shipped": ("route a exactly as shipped", []),
    "shipped-debug": ("shipped, rclone log at DEBUG (diagnosis only)",
                      [("set", "--log-level", "DEBUG")]),
    "readwait-100ms": ("--vfs-read-wait 100ms", [("set", "--vfs-read-wait", "100ms")]),
    "readwait-500ms": ("--vfs-read-wait 500ms", [("set", "--vfs-read-wait", "500ms")]),
    "buf-0": ("--buffer-size 0", [("set", "--buffer-size", "0")]),
    "buf-1M": ("--buffer-size 1M", [("set", "--buffer-size", "1M")]),
    "buf-4M": ("--buffer-size 4M", [("set", "--buffer-size", "4M")]),
    "chunk-4M": ("--vfs-read-chunk-size 4M", [("set", "--vfs-read-chunk-size", "4M")]),
    "streams-4x4M": ("--vfs-read-chunk-size 4M --vfs-read-chunk-streams 4",
                     [("set", "--vfs-read-chunk-size", "4M"),
                      ("set", "--vfs-read-chunk-streams", "4")]),
    "streams-16x4M": ("--vfs-read-chunk-size 4M --vfs-read-chunk-streams 16",
                      [("set", "--vfs-read-chunk-size", "4M"),
                       ("set", "--vfs-read-chunk-streams", "16")]),
    "full": ("--vfs-cache-mode full, shipped limits", [("set", "--vfs-cache-mode", "full")]),
    "full-age30s": ("--vfs-cache-mode full --vfs-cache-max-age 30s",
                    [("set", "--vfs-cache-mode", "full"),
                     ("set", "--vfs-cache-max-age", "30s")]),
    "full-buf4M": ("--vfs-cache-mode full --buffer-size 4M",
                   [("set", "--vfs-cache-mode", "full"), ("set", "--buffer-size", "4M")]),
    "full-buf1M": ("--vfs-cache-mode full --buffer-size 1M",
                   [("set", "--vfs-cache-mode", "full"), ("set", "--buffer-size", "1M")]),
    "full-buf0": ("--vfs-cache-mode full --buffer-size 0",
                  [("set", "--vfs-cache-mode", "full"), ("set", "--buffer-size", "0")]),
    "full-age30s-buf0": ("--vfs-cache-mode full --vfs-cache-max-age 30s --buffer-size 0",
                         [("set", "--vfs-cache-mode", "full"),
                          ("set", "--vfs-cache-max-age", "30s"), ("set", "--buffer-size", "0")]),
    "full-age30s-buf4M": ("--vfs-cache-mode full --vfs-cache-max-age 30s --buffer-size 4M",
                          [("set", "--vfs-cache-mode", "full"),
                           ("set", "--vfs-cache-max-age", "30s"),
                           ("set", "--buffer-size", "4M")]),
    "nfs-rsize1M": ("-o rsize=1048576", [("o", "rsize=1048576")]),
    "nfs-ra0": ("-o readahead=0", [("o", "readahead=0")]),
    "nfs-ra0-rsize1M": ("-o readahead=0 -o rsize=1048576",
                        [("o", "readahead=0"), ("o", "rsize=1048576")]),
    # The set this harness's measurements recommended for route a, and which route a now ships
    # (docs/research/12-read-performance-built-in-mode.md, Measured outcome): full mode makes
    # every jump one first-byte delay; buffer 0 fetches least per jump; a 30 s age gives the
    # cache back well under a minute after the last read. Against the new golden file it
    # changes nothing, so it runs the same argv as "shipped".
    "recommended": ("--vfs-cache-mode full --vfs-cache-max-age 30s --buffer-size 0",
                    [("set", "--vfs-cache-mode", "full"),
                     ("set", "--vfs-cache-max-age", "30s"), ("set", "--buffer-size", "0")]),
    # Route a as it shipped before research 12, for comparison: every 32 KiB NFS read became a
    # new download from the origin, two first-byte delays each.
    "before-12": ("route a before research 12: --vfs-cache-mode writes --vfs-cache-max-age 15m "
                  "--buffer-size 16M, no --vfs-read-ahead",
                  [("set", "--vfs-cache-mode", "writes"),
                   ("set", "--vfs-cache-max-age", "15m"), ("set", "--buffer-size", "16M"),
                   ("drop", "--vfs-read-ahead")]),
    # Route a as it shipped before the 2 MiB read-ahead (research 12, "Several files at once"),
    # for comparison: the shipped flags without --vfs-read-ahead. Many files read at once then
    # restart their downloads every 544 KiB. `--check before-readahead` checks it like shipped.
    "before-readahead": ("route a before the read-ahead: shipped without --vfs-read-ahead",
                         [("drop", "--vfs-read-ahead")]),
    # Several files at once (the "eight" step; research 12, section 6.4). Each is one change to
    # the flags as they were measured, before the read-ahead shipped; against today's golden
    # file they also carry --vfs-read-ahead 2M (except where they set their own). The NFS client
    # options go to mount_nfs; the rclone ones to the VFS.
    "nfs-ra1": ("-o readahead=1", [("o", "readahead=1")]),
    "nfs-ra4": ("-o readahead=4", [("o", "readahead=4")]),
    "nfs-rsize64k": ("-o rsize=65536", [("o", "rsize=65536")]),
    "nfs-rsize256k": ("-o rsize=262144", [("o", "rsize=262144")]),
    "nfs-ra4-rsize256k": ("-o readahead=4 -o rsize=262144",
                          [("o", "readahead=4"), ("o", "rsize=262144")]),
    "handle-15s": ("--vfs-handle-caching 15s", [("set", "--vfs-handle-caching", "15s")]),
    "handle-30s": ("--vfs-handle-caching 30s", [("set", "--vfs-handle-caching", "30s")]),
    "vra-1M": ("--vfs-read-ahead 1M", [("set", "--vfs-read-ahead", "1M")]),
    "vra-2M": ("--vfs-read-ahead 2M", [("set", "--vfs-read-ahead", "2M")]),
    "vra-4M": ("--vfs-read-ahead 4M", [("set", "--vfs-read-ahead", "4M")]),
    "streams-2x1M": ("--vfs-read-chunk-size 1M --vfs-read-chunk-streams 2",
                     [("set", "--vfs-read-chunk-size", "1M"),
                      ("set", "--vfs-read-chunk-streams", "2")]),
    "nfs-ra1-vra1M": ("-o readahead=1 --vfs-read-ahead 1M",
                      [("o", "readahead=1"), ("set", "--vfs-read-ahead", "1M")]),
    "nfs-ra0-vra1M": ("-o readahead=0 --vfs-read-ahead 1M",
                      [("o", "readahead=0"), ("set", "--vfs-read-ahead", "1M")]),
    # What these measurements recommended for several files at once, and which route a now
    # ships (so against the new golden file it runs the same argv as "shipped"): the research 12
    # set plus a 2 MiB read-ahead in full mode. rclone's NFS server answers one request at a
    # time, and a cache downloader that has fetched all that was asked stops after 5 idle
    # seconds (hard-coded); with 8 files queued, each file's next request comes later than
    # that, so without read-ahead every 544 KiB (17 NFS reads) cost a new first-byte delay.
    # The read-ahead keeps 2 MiB fetched beyond the last request, so each file costs one
    # request per place it is read. NFS options and a longer --vfs-handle-caching did not
    # help reliably (readahead=1 alone did not finish 12 files at once; readahead=4 not even 8).
    "recommended-many": ("--vfs-cache-mode full --vfs-cache-max-age 30s --buffer-size 0 "
                         "--vfs-read-ahead 2M",
                         [("set", "--vfs-cache-mode", "full"),
                          ("set", "--vfs-cache-max-age", "30s"), ("set", "--buffer-size", "0"),
                          ("set", "--vfs-read-ahead", "2M")]),
}
DEFAULT_CANDIDATES = ["shipped"]
# --check (scripts/readperf.sh --check): what the shipped flags must do on the delayed stand-in.
CHECK_DELAYS_SMALL = 3      # the small file opens within 3 first-byte delays
CHECK_DELAYS_JUMP = 3       # each jump in the big file costs at most 3 delays
CHECK_MIB_PER_S = 2.0       # 20 MiB in order run above 2 MiB/s
CHECK_GIVEN_BACK_S = 90.0   # the cache is back near zero within 90 s of closing
CHECK_JUMP_REQUESTS = 2     # a single jump starts at most 2 origin requests (Drive counts them)
NEAR_ZERO = 64 * 1024       # as access.py counts "near zero"
# The "eight" step (--eight; --check runs it, reported only, never a failure): a Finder folder
# of videos in icon view. MANY_FILES sparse files of MANY_FILE_BYTES (no real disk use on the
# origin side), the first and last 2 MiB of each read MANY_AT_ONCE at a time, plus a small file
# read meanwhile (research 12, section 6: one file at a time is what the jump figures cover).
MANY_DIR = "many"
MANY_FILES = 12
MANY_AT_ONCE = 8
MANY_FILE_BYTES = 1024 * MiB
BUSY_FILE = "busy.pdf"
# What the "eight" step should meet, once agreed: no single file slower than EIGHT_FILE_FACTOR
# times its one-at-a-time cost (EIGHT_ONE_AT_A_TIME_S, measured with --eight-at-once 1 on the
# flags before the read-ahead, "before-readahead") and the preview opened meanwhile within EIGHT_BUSY_DELAYS first-byte delays.
# Reported only while EIGHT_FAILS_CHECK is False. With rclone v1.76.0 no flag set measured
# meets it: its NFS server (go-nfs v0.0.4) answers one request at a time, so every file's
# first-byte delays queue behind each other's; the shipped flags ("recommended-many")
# come closest.
EIGHT_FAILS_CHECK = False
EIGHT_ONE_AT_A_TIME_S = 3.1
EIGHT_FILE_FACTOR = 3
EIGHT_BUSY_DELAYS = 3


def read_golden(repo):
    sections, current = {}, None
    with open(os.path.join(repo, GOLDEN)) as golden:
        for line in golden:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            if line.startswith("[") and line.endswith("]"):
                current = line[1:-1]
                sections[current] = []
            elif current:
                sections[current].append(line)
    return sections


def replace_value(argv, flag, value):
    if flag not in argv:
        raise SystemExit(f"golden argv has no {flag}: the harness needs updating")
    argv[argv.index(flag) + 1] = value


def build_argv(golden, run_dir, mount_point, rc_port, changes):
    argv = list(golden["arguments"])
    if argv[0] != "nfsmount":
        raise SystemExit("golden argv is not an nfsmount command")
    argv[1] = "origin:"
    argv[2] = mount_point
    replace_value(argv, "--config", os.path.join(run_dir, "origin.conf"))
    # The stand-in config is not encrypted, so rclone never runs this; if it did, it would fail.
    replace_value(argv, "--password-command", "/usr/bin/false")
    replace_value(argv, "--cache-dir", os.path.join(run_dir, "cache"))
    replace_value(argv, "--volname", "ReadPerf")
    replace_value(argv, "--rc-addr", f"127.0.0.1:{rc_port}")
    replace_value(argv, "--log-file", os.path.join(run_dir, "rclone.log"))
    if argv[argv.index("--addr") + 1] != "127.0.0.1:0":
        raise SystemExit("golden --addr is no longer 127.0.0.1:0: the harness needs updating")
    for change in changes:
        if change[0] == "set":
            _, flag, value = change
            if flag in argv:
                argv[argv.index(flag) + 1] = value
            else:
                argv += [flag, value]
        elif change[0] == "drop":
            if change[1] in argv:
                index = argv.index(change[1])
                del argv[index:index + 2]
        elif change[0] == "o":
            argv += ["-o", change[1]]
        else:
            raise SystemExit(f"unknown change {change}")
    return argv


def build_env(golden, run_dir):
    env = dict(line.split("=", 1) for line in golden["environment"])
    env["HOME"] = os.path.join(run_dir, "home")
    env["TMPDIR"] = os.path.join(run_dir, "tmp")
    env["RCLONE_RC_USER"] = "readperf"
    env["RCLONE_RC_PASS"] = secrets.token_hex(16)
    return env


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def make_data(data_dir, small_bytes, big_bytes, many):
    os.makedirs(data_dir, exist_ok=True)
    files = [("doc.pdf", small_bytes), ("video.mp4", big_bytes)]
    if many:
        os.makedirs(os.path.join(data_dir, MANY_DIR), exist_ok=True)
        files.append((os.path.join(MANY_DIR, BUSY_FILE), small_bytes))
        for i in range(MANY_FILES):
            path = os.path.join(data_dir, MANY_DIR, f"v{i:02}.mp4")
            with open(path, "ab") as out:
                out.truncate(MANY_FILE_BYTES)  # sparse: zeros, served without using the disk
    for name, size in files:
        path = os.path.join(data_dir, name)
        if os.path.exists(path) and os.path.getsize(path) == size:
            continue
        with open(path + ".part", "wb") as out:
            left = size
            while left:
                piece = min(8 * MiB, left)
                out.write(os.urandom(piece))
                left -= piece
        os.replace(path + ".part", path)


def mounted(path):
    out = subprocess.run(["/sbin/mount"], capture_output=True, text=True).stdout
    return any(f" on {path} (" in line for line in out.splitlines())


def wait_for(predicate, seconds, step=0.1):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(step)
    return predicate()


def stop_process(proc, seconds):
    if proc is None or proc.poll() is not None:
        return
    proc.send_signal(signal.SIGTERM)
    try:
        proc.wait(seconds)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(10)


def make_sure_unmounted(mount_point, log):
    if not mounted(mount_point):
        return True
    for command in (["/sbin/umount", mount_point],
                    ["/usr/sbin/diskutil", "unmount", "force", mount_point]):
        log(f"  still mounted, running: {' '.join(command)}")
        subprocess.run(command, capture_output=True, text=True, timeout=60)
        if wait_for(lambda: not mounted(mount_point), 10):
            return True
    return not mounted(mount_point)


def proc_done(proc):
    return proc is None or proc.poll() is not None


def give_back(folder, safe, log):
    """Remove stand-in data or a run's cache (unless --keep-data), but only once rclone and the
    origin are stopped and the mount is gone, so nothing live is ever under it."""
    if not os.path.isdir(folder):
        return
    if not safe:
        log(f"  kept {folder}: the mount or rclone may still be live")
        return
    shutil.rmtree(folder)


def summarise_origin(log_path):
    starts, ends = {}, {}
    with open(log_path) as log:
        for line in log:
            record = json.loads(line)
            if record["event"] == "start":
                starts[record["id"]] = record
            elif record["event"] == "end":
                ends[record["id"]] = record
    requests = []
    for request_id in sorted(starts):
        start, end = starts[request_id], ends.get(request_id, {})
        requests.append({"id": request_id, "t": start["t"], "method": start["method"],
                         "path": start["path"], "range": start["range"],
                         "secs": end.get("secs"), "sent": end.get("sent"),
                         "aborted": end.get("aborted"), "unfinished": not end})
    return requests


def run_candidate(args, golden, name, log):
    description, changes = CANDIDATES[name]
    if args.debug:
        # A DEBUG log of the eight step is about 10 MB: keep it in one file.
        changes = changes + [("set", "--log-level", "DEBUG"),
                             ("set", "--log-file-max-size", "200M")]
    stamp = time.strftime("%Y%m%d-%H%M%S")
    run_dir = os.path.join(args.workdir, "runs", f"{stamp}-{name}")
    mount_point = os.path.join(run_dir, "mnt", "ReadPerf")
    for sub in ("home", "tmp", "cache", os.path.join("mnt", "ReadPerf")):
        os.makedirs(os.path.join(run_dir, sub), exist_ok=True)
    port_file = os.path.join(run_dir, "origin.port")
    origin_log = os.path.join(run_dir, "origin.log")
    origin = subprocess.Popen([sys.executable, os.path.join(HERE, "origin.py"),
                               "--root", args.data_dir, "--port-file", port_file,
                               "--delay", str(args.delay), "--rate", args.rate,
                               "--log", origin_log])
    proc = None
    result = {"candidate": name, "description": description, "run_dir": run_dir}
    try:
        if not wait_for(lambda: os.path.exists(port_file), 10):
            raise SystemExit("origin did not start")
        port = int(open(port_file).read())
        with open(os.path.join(run_dir, "origin.conf"), "w") as conf:
            conf.write(f"[origin]\ntype = http\nurl = http://127.0.0.1:{port}/\n")
        argv = build_argv(golden, run_dir, mount_point, free_port(), changes)
        env = build_env(golden, run_dir)
        with open(os.path.join(run_dir, "argv.json"), "w") as out:
            json.dump({"argv": [args.rclone] + argv,
                       "env": {k: v for k, v in env.items() if k != "RCLONE_RC_PASS"}},
                      out, indent=1)
        log(f"== {name}: {description}")
        log("   rclone " + " ".join(argv))
        proc = subprocess.Popen([args.rclone] + argv, env=env,
                                stdout=open(os.path.join(run_dir, "rclone.out"), "w"),
                                stderr=subprocess.STDOUT)
        if not wait_for(lambda: proc.poll() is not None or mounted(mount_point), 30):
            raise SystemExit("mount did not appear within 30 s")
        if proc.poll() is not None:
            raise SystemExit(f"rclone exited with {proc.returncode}; see {run_dir}/rclone.out")
        nfsstat = subprocess.run(["/usr/bin/nfsstat", "-m", mount_point], capture_output=True,
                                 text=True, timeout=20).stdout
        result["nfsstat"] = nfsstat
        for line in nfsstat.splitlines():
            if "NFS parameters" in line:
                log("   mount_nfs " + line.strip())
        access_out = os.path.join(run_dir, "access.json")
        try:
            access = subprocess.run(
                [sys.executable, os.path.join(HERE, "access.py"), "--mount", mount_point,
                 "--stats-url", f"http://127.0.0.1:{port}/__stats",
                 "--cache-dir", os.path.join(run_dir, "cache"), "--settle", str(args.settle),
                 "--seq-budget", str(args.seq_budget), "--out", access_out]
                + (["--play"] if args.play else [])
                + (["--many-dir", MANY_DIR, "--many-at-once", str(args.eight_at_once),
                    "--many-expected", str(MANY_FILES), "--busy-file", BUSY_FILE]
                   if args.eight else []),
                stdout=subprocess.DEVNULL, timeout=args.access_timeout)
            if access.returncode != 0:
                log(f"   access.py failed with {access.returncode}")
        except subprocess.TimeoutExpired:
            log(f"   access.py ran over {args.access_timeout} s; keeping the steps it finished")
        if os.path.exists(access_out):
            result.update(json.load(open(access_out)))
    finally:
        stop_process(proc, 30)
        result["unmounted"] = make_sure_unmounted(mount_point, log)
        stop_process(origin, 10)
        if not args.keep_data:
            give_back(os.path.join(run_dir, "cache"), result["unmounted"] and proc_done(proc), log)
    requests = summarise_origin(origin_log)
    result["origin_requests"] = len(requests)
    result["origin_gets"] = sum(1 for r in requests if r["method"] == "GET")
    result["origin_aborted"] = sum(1 for r in requests if r["aborted"])
    result["origin_bytes"] = sum(r["sent"] or 0 for r in requests)
    with open(os.path.join(run_dir, "requests.json"), "w") as out:
        json.dump(requests, out, indent=0)
    with open(os.path.join(run_dir, "result.json"), "w") as out:
        json.dump(result, out, indent=1)
    if args.show_requests:
        for r in requests:
            log("   req %3d t=%8.3f %-4s %-11s %-26s %8s B in %6ss%s" % (
                r["id"], r["t"], r["method"], r["path"], r["range"] or "-", r["sent"],
                r["secs"], " ABORTED" if r["aborted"] else ""))
    return result


def kib(value):
    return "-" if value is None else f"{value / 1024:,.0f} KiB"


def table(results):
    names = ["list", "small", "first", "last", "middle", "first2", "seq20"]
    if any(s["step"] == "play" for r in results for s in r.get("steps", [])):
        names.append("play")
    lines = ["| candidate | " + " | ".join(names) + " | origin requests (GET) | MiB from origin "
             "| cache peak | cache after settle | back to ~0 after close "
             "| eight: all / slowest / median file / preview meanwhile / requests |",
             "|---" * (len(names) + 7) + "|"]
    for r in results:
        steps = {s["step"]: s for s in r.get("steps", [])}
        cells = []
        for n in names:
            s = steps.get(n)
            if s is None:
                cells.append("-")
            elif s.get("budget_hit"):
                cells.append(f"{s['secs']:.1f} s / {s['requests']}, only "
                             f"{s['read'] / MiB:.1f} MiB")
            else:
                cells.append(f"{s['secs']:.2f} s / {s['requests']}")
        back = r.get("given_back_after_secs")
        lines.append(f"| {r['candidate']} | " + " | ".join(cells) +
                     f" | {r['origin_requests']} ({r['origin_gets']}) | "
                     f"{r['origin_bytes'] / MiB:.1f} | {kib(r.get('cache_peak'))} | "
                     f"{kib(r.get('cache_after_settle'))} | "
                     f"{'never' if back is None else str(back) + ' s'} | {eight_cell(r)} |")
    return "\n".join(lines)


def eight_cell(result):
    many = result.get("eight")
    if not many:
        return "-"
    note = "" if many["files"] == MANY_FILES else f" (only {many['files']} files)"
    return (f"{many['secs']:.1f} / {many['file_secs_max']} / {many['file_secs_median']} / "
            f"{many['busy_file_secs']:.2f} s / {many['requests']}"
            + ("" if many["at_once"] == MANY_AT_ONCE else f", {many['at_once']} at once") + note)


def check(result, delay):
    """The --check verdicts for one run (the shipped flags, or the one candidate named): a list of
    (passed, text)."""
    steps = {s["step"]: s for s in result.get("steps", [])}
    verdicts = []

    def secs_within(name, delays, what):
        step = steps.get(name)
        limit = delays * delay
        if step is None:
            verdicts.append((False, f"{what}: step '{name}' did not run"))
        else:
            verdicts.append((step["secs"] <= limit,
                             f"{what}: {step['secs']:.2f} s (limit {delays} delays = {limit:.2f} s)"))

    secs_within("small", CHECK_DELAYS_SMALL, "small file opens within 3 first-byte delays")
    for name in ("first", "last", "middle", "first2"):
        secs_within(name, CHECK_DELAYS_JUMP, f"jump '{name}' costs at most 3 delays")
    for name in ("first", "last", "middle", "first2"):
        step = steps.get(name)
        what = f"jump '{name}' starts at most {CHECK_JUMP_REQUESTS} origin requests"
        if step is None:
            verdicts.append((False, f"{what}: step '{name}' did not run"))
        else:
            verdicts.append((step["requests"] <= CHECK_JUMP_REQUESTS,
                             f"{what}: {step['requests']}"))
    seq = steps.get("seq20")
    if seq is None:
        verdicts.append((False, "20 MiB in order: step did not run"))
    else:
        rate = seq.get("MiB_per_s") or 0.0
        verdicts.append((not seq.get("budget_hit") and rate > CHECK_MIB_PER_S,
                         f"20 MiB in order above {CHECK_MIB_PER_S:g} MiB/s: {rate:.2f} MiB/s"
                         + (" (stopped at the time budget)" if seq.get("budget_hit") else "")))
    back = result.get("given_back_after_secs")
    after = result.get("cache_after_settle")
    verdicts.append((back is not None and back <= CHECK_GIVEN_BACK_S
                     and after is not None and after <= NEAR_ZERO,
                     f"cache back near zero within {CHECK_GIVEN_BACK_S:g} s of closing: "
                     f"{'never' if back is None else str(back) + ' s'} (peak {kib(result.get('cache_peak'))}, "
                     f"{kib(after)} after {result.get('settle_secs', 0):g} s)"))
    verdicts.append((bool(result.get("unmounted")), "the mount is gone afterwards"))
    return verdicts


def eight_report(result):
    """One line on the 'eight' step, or None when it did not run. Reported, never a failure."""
    many = result.get("eight")
    if not many:
        return None
    missing = ("" if many["files"] == MANY_FILES else
               f"ONLY {many['files']} OF {MANY_FILES} FILES LISTED, so not comparable; ")
    return (missing + f"{many['files']} files, {many['at_once']} at once "
            "(first and last 2 MiB each): "
            f"{many['secs']:.1f} s in all, single files {many['file_secs_min']}-"
            f"{many['file_secs_max']} s (median {many['file_secs_median']} s), "
            f"{many['requests']} origin requests, {many['bytes'] / MiB:.1f} MiB; a preview "
            f"opened meanwhile took {many['busy_file_secs']:.2f} s")


def eight_verdicts(result, delay):
    """The eight-files targets as (passed, text); they fail --check only if EIGHT_FAILS_CHECK."""
    many = result.get("eight")
    if not many:
        return [(False, "eight files at once: the step did not run")]
    file_limit = EIGHT_FILE_FACTOR * EIGHT_ONE_AT_A_TIME_S
    busy_limit = EIGHT_BUSY_DELAYS * delay
    return [
        (many["files"] == MANY_FILES, f"eight files at once: all {MANY_FILES} files listed: "
                                       f"{many['files']}"),
        (many["file_secs_max"] <= file_limit,
         f"eight files at once: no file slower than {EIGHT_FILE_FACTOR} x its one-at-a-time "
         f"{EIGHT_ONE_AT_A_TIME_S:g} s = {file_limit:.1f} s: slowest {many['file_secs_max']} s"),
        (many["busy_file_secs"] <= busy_limit,
         f"eight files at once: a preview opened meanwhile within {EIGHT_BUSY_DELAYS} delays "
         f"= {busy_limit:.2f} s: {many['busy_file_secs']:.2f} s"),
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("candidates", nargs="*", help="candidates to run (default: shipped); "
                        "'all' runs every one; see --list")
    parser.add_argument("--list", action="store_true", help="list the candidates and exit")
    parser.add_argument("--repo", required=True)
    parser.add_argument("--rclone", required=True)
    parser.add_argument("--workdir", required=True)
    parser.add_argument("--delay", type=float, default=1.2)
    parser.add_argument("--rate", default="8M")
    parser.add_argument("--settle", type=float, default=60.0)
    parser.add_argument("--small-kb", type=int, default=200)
    parser.add_argument("--big-mb", type=int, default=300)
    parser.add_argument("--seq-budget", type=float, default=60.0,
                        help="seconds after which the 20 MiB sequential read stops (default 60)")
    parser.add_argument("--access-timeout", type=float, default=330.0)
    parser.add_argument("--play", action="store_true",
                        help="add a step that reads the rest of the big file (a full playback)")
    parser.add_argument("--show-requests", action="store_true",
                        help="print every origin request of each run")
    parser.add_argument("--check", action="store_true",
                        help="run the shipped flags (or the one candidate named), settle at least "
                        "90 s, and exit non-zero unless they meet the targets (see CHECK_* above); "
                        "also runs --eight and reports it")
    parser.add_argument("--eight", action="store_true",
                        help="after the settle time, read the start and end of 12 files, 8 at a "
                        "time, with a preview meanwhile (reported only, never a failure)")
    parser.add_argument("--eight-at-once", type=int, default=MANY_AT_ONCE,
                        help=f"files read at once in the eight step (default {MANY_AT_ONCE}; 1 "
                        "gives the one-at-a-time cost the targets compare with)")
    parser.add_argument("--debug", action="store_true",
                        help="run every candidate with the rclone log at DEBUG (diagnosis)")
    parser.add_argument("--keep-data", action="store_true",
                        help="keep the stand-in files (origin-data/) and each run's cache/ at the "
                        "end; by default both are removed, so the run leaves no data behind")
    args = parser.parse_args()
    if args.list:
        for name, (description, _changes) in CANDIDATES.items():
            print(f"{name:18} {description}")
        return 0
    names = args.candidates or DEFAULT_CANDIDATES
    if args.check:
        if len(names) != 1 or names == ["all"]:
            raise SystemExit("--check runs one candidate: shipped (the default) or the one named")
        args.settle = max(args.settle, CHECK_GIVEN_BACK_S)
        args.eight = True
    if names == ["all"]:
        names = [n for n in CANDIDATES if n != "shipped-debug"]
    for name in names:
        if name not in CANDIDATES:
            raise SystemExit(f"unknown candidate {name}; try --list")

    def log(text):
        print(text, file=sys.stderr, flush=True)

    def on_signal(signum, _frame):
        raise KeyboardInterrupt(f"signal {signum}")

    signal.signal(signal.SIGTERM, on_signal)
    args.workdir = os.path.realpath(args.workdir)
    args.data_dir = os.path.join(args.workdir, "origin-data")
    golden = read_golden(args.repo)
    results = []
    try:
        make_data(args.data_dir, args.small_kb * 1024, args.big_mb * MiB, args.eight)
        log(f"origin: delay {args.delay} s before the first byte, {args.rate}/s per request; "
            f"files {args.small_kb} KiB and {args.big_mb} MiB; rclone {args.rclone}")
        for name in names:
            results.append(run_candidate(args, golden, name, log))
    finally:
        if not args.keep_data:
            # run_candidate has stopped the origin and rclone of every run that started.
            give_back(args.data_dir, all(r.get("unmounted") for r in results), log)
    print(table(results))
    for r in results:
        line = eight_report(r)
        if line:
            print(f"eight files at once, {r['candidate']}: {line}")
    summary = os.path.join(args.workdir, "last-summary.md")
    with open(summary, "w") as out:
        out.write(table(results) + "\n")
    log(f"results: {', '.join(r['run_dir'] for r in results)}")
    if args.check:
        verdicts = check(results[0], args.delay)
        for passed, text in verdicts:
            print(f"check: {'PASS' if passed else 'FAIL'} {text}")
        eight = eight_report(results[0])
        print(f"check: INFO (reported only) {eight}" if eight
              else "check: INFO (reported only) the eight-files step did not run")
        eights = eight_verdicts(results[0], args.delay)
        for passed, text in eights:
            print(f"check: {'PASS' if passed else 'FAIL'} {text}" if EIGHT_FAILS_CHECK else
                  f"check: INFO (reported only) {'met' if passed else 'NOT MET'}: {text}")
        if EIGHT_FAILS_CHECK:
            verdicts += eights
        failed = sum(1 for passed, _ in verdicts if not passed)
        print("check: passed" if not failed else f"check: FAILED ({failed} of {len(verdicts)})")
        return 0 if not failed else 1
    return 0 if all(r.get("unmounted") for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
