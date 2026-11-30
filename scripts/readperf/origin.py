#!/usr/bin/env python3
"""A stand-in cloud origin for scripts/readperf.sh: serves one folder over HTTP on 127.0.0.1.

Like a cloud drive's download endpoint, every request waits --delay seconds before its first
byte and each response body is sent no faster than --rate bytes per second. GET and HEAD
support a single byte range (``Range: bytes=a-b``, ``a-`` or ``-n``), so rclone's http backend
can read any part of a file. A folder answers with a plain HTML list of links, which is what
the http backend parses for a listing.

Every request is logged as JSON lines in --log: one ``start`` line when the request arrives and
one ``end`` line when its response is finished or the client hangs up, with the byte range
asked for, the bytes actually sent and the times (seconds since the origin started).

``GET /__stats`` (not delayed, not logged) returns the running totals as JSON, so the access
script can attribute requests and bytes to each of its steps.

Standard library only.
"""

import argparse
import email.utils
import html
import json
import os
import re
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PIECE = 64 * 1024


def parse_size(text):
    match = re.fullmatch(r"(\d+(?:\.\d+)?)([KMG]?)i?B?", text.strip(), re.IGNORECASE)
    if not match:
        raise argparse.ArgumentTypeError(f"not a size: {text}")
    scale = {"": 1, "K": 1024, "M": 1024**2, "G": 1024**3}[match.group(2).upper()]
    return int(float(match.group(1)) * scale)


class Origin:
    def __init__(self, root, delay, rate, log_path):
        self.root = os.path.realpath(root)
        self.delay = delay
        self.rate = rate
        self.epoch = time.monotonic()
        self.lock = threading.Lock()
        self.log_file = open(log_path, "a", buffering=1)
        self.next_id = 0
        self.started = 0
        self.finished = 0
        self.bytes_sent = 0
        self.by_method = {}

    def now(self):
        return round(time.monotonic() - self.epoch, 4)

    def log(self, record):
        with self.lock:
            self.log_file.write(json.dumps(record, sort_keys=True) + "\n")

    def begin(self, method, path, range_header):
        with self.lock:
            self.next_id += 1
            self.started += 1
            self.by_method[method] = self.by_method.get(method, 0) + 1
            request_id = self.next_id
        self.log({"event": "start", "id": request_id, "t": self.now(), "method": method,
                  "path": path, "range": range_header})
        return request_id

    def count_bytes(self, count):
        with self.lock:
            self.bytes_sent += count

    def end(self, request_id, t_start, status, span, sent, aborted):
        with self.lock:
            self.finished += 1
        self.log({"event": "end", "id": request_id, "t": self.now(), "status": status,
                  "span": span, "sent": sent, "aborted": aborted,
                  "secs": round(time.monotonic() - t_start, 4)})

    def stats(self):
        with self.lock:
            return {"t": self.now(), "started": self.started, "finished": self.finished,
                    "active": self.started - self.finished, "bytes": self.bytes_sent,
                    "by_method": dict(self.by_method)}


def parse_range(header, size):
    """Return (first, last) inclusive for a single-range header, None for no range, or 'bad'."""
    if not header:
        return None
    match = re.fullmatch(r"\s*bytes=(\d*)-(\d*)\s*", header)
    if not match or (match.group(1) == "" and match.group(2) == ""):
        return "bad"
    if match.group(1) == "":
        count = int(match.group(2))
        if count == 0:
            return "bad"
        return (max(0, size - count), size - 1)
    first = int(match.group(1))
    last = int(match.group(2)) if match.group(2) else size - 1
    if first >= size or last < first:
        return "bad"
    return (first, min(last, size - 1))


def make_handler(origin):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "readperf-origin/1"

        def log_message(self, *args):
            pass

        def do_HEAD(self):
            self.serve(head=True)

        def do_GET(self):
            if self.path.startswith("/__stats"):
                body = json.dumps(origin.stats()).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self.serve(head=False)

        def serve(self, head):
            t_start = time.monotonic()
            method = "HEAD" if head else "GET"
            range_header = self.headers.get("Range")
            request_id = origin.begin(method, self.path, range_header)
            status, aborted = 500, False
            self.span_now, self.sent_now = None, 0
            try:
                time.sleep(origin.delay)
                rel = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path).lstrip("/")
                target = os.path.realpath(os.path.join(origin.root, rel))
                if target != origin.root and not target.startswith(origin.root + os.sep):
                    status = 403
                    self.send_plain(403, b"outside the root\n", head)
                elif os.path.isdir(target):
                    if not self.path.split("?")[0].endswith("/"):
                        status = 301
                        self.send_response(301)
                        self.send_header("Location", self.path.split("?")[0] + "/")
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                    else:
                        status = 200
                        self.sent_now = self.send_listing(target, head)
                elif os.path.isfile(target):
                    status = self.send_file(target, range_header, head)
                else:
                    status = 404
                    self.send_plain(404, b"not found\n", head)
            except (BrokenPipeError, ConnectionResetError):
                aborted = True
                self.close_connection = True
            finally:
                origin.end(request_id, t_start, status, self.span_now, self.sent_now, aborted)

        def send_plain(self, status, body, head):
            self.send_response(status)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if not head:
                self.wfile.write(body)

        def send_listing(self, folder, head):
            names = sorted(os.listdir(folder))
            rows = []
            for name in names:
                shown = name + ("/" if os.path.isdir(os.path.join(folder, name)) else "")
                rows.append('<a href="%s">%s</a>' % (urllib.parse.quote(shown), html.escape(shown)))
            body = ("<html><body>\n" + "\n".join(rows) + "\n</body></html>\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if head:
                return 0
            self.wfile.write(body)
            origin.count_bytes(len(body))
            return len(body)

        def send_file(self, path, range_header, head):
            size = os.path.getsize(path)
            wanted = parse_range(range_header, size)
            if wanted == "bad":
                self.send_response(416)
                self.send_header("Content-Range", "bytes */%d" % size)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return 416
            status = 200 if wanted is None else 206
            first, last = (0, size - 1) if wanted is None else wanted
            length = last - first + 1 if size else 0
            self.send_response(status)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(length))
            self.send_header("Last-Modified",
                             email.utils.formatdate(os.path.getmtime(path), usegmt=True))
            if status == 206:
                self.send_header("Content-Range", "bytes %d-%d/%d" % (first, last, size))
            self.end_headers()
            self.span_now = [first, last]
            if head:
                return status
            sent = 0
            # Pace the body: each piece may leave no sooner than its share of the rate after the
            # previous one. Time the client spent not reading earns no credit, so a response
            # that stalled never bursts above the cap to catch up.
            due = time.monotonic()
            with open(path, "rb") as source:
                source.seek(first)
                while sent < length:
                    piece = source.read(min(PIECE, length - sent))
                    if not piece:
                        break
                    if origin.rate > 0:
                        due = max(due, time.monotonic()) + len(piece) / origin.rate
                        pause = due - time.monotonic()
                        if pause > 0:
                            time.sleep(pause)
                    self.wfile.write(piece)
                    sent += len(piece)
                    self.sent_now = sent
                    origin.count_bytes(len(piece))
            return status

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", required=True, help="folder to serve")
    parser.add_argument("--port", type=int, default=0, help="port on 127.0.0.1 (0 picks one)")
    parser.add_argument("--port-file", help="write the chosen port here once listening")
    parser.add_argument("--delay", type=float, default=1.2,
                        help="seconds before the first byte of every request (default 1.2)")
    parser.add_argument("--rate", type=parse_size, default=parse_size("8M"),
                        help="body throughput cap per request, bytes/s (default 8M; 0 = none)")
    parser.add_argument("--log", required=True, help="JSON-lines request log")
    args = parser.parse_args()

    class Server(ThreadingHTTPServer):
        daemon_threads = True
        # The default listen backlog (5) is too short: listing a folder of 13 files, rclone's
        # http backend sends a HEAD for each at once, and macOS resets the connections beyond
        # the backlog, so rclone left those files out of the listing ("failed to stat ...
        # connection reset by peer"). A cloud drive's endpoint does not refuse connections.
        request_queue_size = 128

        def handle_error(self, request, client_address):
            # A client hanging up between requests is normal (rclone closes a range it no
            # longer wants); anything else is still printed.
            if not isinstance(sys.exc_info()[1], (BrokenPipeError, ConnectionResetError)):
                super().handle_error(request, client_address)

    origin = Origin(args.root, args.delay, args.rate, args.log)
    server = Server(("127.0.0.1", args.port), make_handler(origin))
    origin.log({"event": "origin", "t": origin.now(), "port": server.server_address[1],
                "delay": args.delay, "rate": args.rate})
    if args.port_file:
        with open(args.port_file + ".part", "w") as out:
            out.write(str(server.server_address[1]))
        os.replace(args.port_file + ".part", args.port_file)
    try:
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
