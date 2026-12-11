#!/usr/bin/env python3
"""测试网络播放用的 HTTP 服务器: 支持 Range (可以跳转), 可以限速、定期断开连接、要求登录。

用法: scripts/http_test_server.py <目录> [--port 8765] [--mbps 20] [--drop-mb 30] [--stall-at-mb 50 --stall-s 8] [--auth 用户:密码]
  --mbps       每个连接限速 (兆比特/秒), 0 = 不限
  --drop-mb    每个响应发送这么多 MB 后直接断开连接 (模拟断线)
  --stall-at-mb/--stall-s  每个连接发送到这么多 MB 时停住若干秒 (模拟网络卡住)
  --auth       要求 HTTP Basic 登录
每个请求打印一行日志: 时间、Range、发送字节数、结果。
"""
import argparse, base64, os, re, socket, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

ap = argparse.ArgumentParser()
ap.add_argument("root")
ap.add_argument("--port", type=int, default=8765)
ap.add_argument("--bind", default="127.0.0.1")
ap.add_argument("--mbps", type=float, default=0)
ap.add_argument("--drop-mb", type=float, default=0)
ap.add_argument("--stall-at-mb", type=float, default=0)
ap.add_argument("--stall-s", type=float, default=0)
ap.add_argument("--auth", default="")
args = ap.parse_args()
ROOT = os.path.realpath(args.root)
T0 = time.time()


def log(msg):
    print(f"[{time.time() - T0:7.2f}] {msg}", flush=True)


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def resolve(self):
        p = os.path.realpath(os.path.join(ROOT, unquote(self.path.split("?")[0]).lstrip("/")))
        if not p.startswith(ROOT + os.sep) or not os.path.isfile(p):
            return None
        return p

    def check_auth(self):
        if not args.auth:
            return True
        want = "Basic " + base64.b64encode(args.auth.encode()).decode()
        if self.headers.get("Authorization") == want:
            return True
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="test"')
        self.send_header("Content-Length", "0")
        self.end_headers()
        log(f"401 {self.path}")
        return False

    def do_HEAD(self):
        self.handle_get(head=True)

    def do_GET(self):
        self.handle_get(head=False)

    def handle_get(self, head):
        if not self.check_auth():
            return
        p = self.resolve()
        if not p:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            log(f"404 {self.path}")
            return
        size = os.path.getsize(p)
        start, end = 0, size - 1
        rng = self.headers.get("Range")
        m = re.match(r"bytes=(\d*)-(\d*)", rng or "")
        if m and (m.group(1) or m.group(2)):
            if m.group(1):
                start = int(m.group(1))
                if m.group(2):
                    end = min(int(m.group(2)), size - 1)
            else:
                start = max(0, size - int(m.group(2)))
            if start >= size:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        else:
            self.send_response(200)
        n = end - start + 1
        self.send_header("Content-Length", str(n))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", "application/octet-stream")
        self.end_headers()
        if head:
            return
        sent, result = 0, "完成"
        t_start = time.time()
        stalled = False
        chunk = 64 * 1024
        rate = args.mbps * 1e6 / 8
        try:
            with open(p, "rb") as f:
                f.seek(start)
                while sent < n:
                    if args.drop_mb and sent >= args.drop_mb * 1e6:
                        result = "主动断开"
                        self.connection.shutdown(socket.SHUT_RDWR)
                        break
                    if args.stall_at_mb and not stalled and sent >= args.stall_at_mb * 1e6:
                        stalled = True
                        log(f"停住 {args.stall_s} 秒 ({os.path.basename(p)} @ {start + sent})")
                        time.sleep(args.stall_s)
                    data = f.read(min(chunk, n - sent))
                    if not data:
                        break
                    self.wfile.write(data)
                    sent += len(data)
                    if rate:
                        ahead = sent / rate - (time.time() - t_start)
                        if ahead > 0:
                            time.sleep(ahead)
        except (BrokenPipeError, ConnectionResetError):
            result = "客户端关闭"
        log(f"GET {os.path.basename(p)} {rng or '-'} 发送 {sent / 1e6:.1f}/{n / 1e6:.1f} MB {result}")
        if result == "主动断开":
            self.close_connection = True


log(f"serving {ROOT} on http://{args.bind}:{args.port}  mbps={args.mbps or '不限'} drop={args.drop_mb or '-'}MB auth={'yes' if args.auth else 'no'}")
ThreadingHTTPServer((args.bind, args.port), H).serve_forever()
