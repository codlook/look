#!/usr/bin/env python3
# WebSocket frame handling, random frame sequences against a small RFC 6455 model (Go's standard library has no
# WebSocket, so the referee is the model below rather than a Go server). Each connection sends 1-7 frames - text,
# binary, continuations, ping, pong, close, RSV bits, reserved opcodes, unmasked frames, control frames over 125 bytes
# or fragmented, lengths written in the 16-bit or 64-bit form when not needed, an announced length over 16 MB, invalid
# UTF-8 - with the bytes cut into random pieces. The client reads each answer before it sends the next frame, so the
# order is fixed. The server's frames must be exactly what the model says: the echo, the pong, or the close:
# 1002 for a protocol error, 1009 for a frame or a reassembled message over 16 MB, 1007 for invalid UTF-8 in a text message, no status code in answer to the
# client's close), and nothing after a close.
#
# Usage: python3 tests/ws_frame_differential_test.py <lk-fcgi> [--cases N] [--seed S] [--port P]
import argparse
import base64
import os
import random
import socket
import struct
import subprocess
import sys
import tempfile
import time

APP = '''
route("GET", "/ok", fn() => response::text("ok"))
route("WS", "/echo", function($ws) {
    ws::on($ws, "message", function($m, $bin) {
        if ($bin) { ws::send_binary($ws, $m) } else { ws::send($ws, "text:" . $m) }
    })
})
'''


class Frame:
    def __init__(self, opcode, payload=b"", fin=True, rsv=0, masked=True, form=None, announce=None):
        self.opcode, self.payload, self.fin, self.rsv, self.masked = opcode, payload, fin, rsv, masked
        self.form, self.announce = form, announce   # form: None=minimal, 16, 64; announce: a length not matched by data

    def wire(self, r):
        n = len(self.payload) if self.announce is None else self.announce
        b0 = (0x80 if self.fin else 0) | (self.rsv << 4) | self.opcode
        m = 0x80 if self.masked else 0
        form = self.form
        if form is None:
            form = 0 if n < 126 else (16 if n < 65536 else 64)
        if form == 0:
            head = bytes([b0, m | n])
        elif form == 16:
            head = bytes([b0, m | 126]) + struct.pack(">H", n)
        else:
            head = bytes([b0, m | 127]) + struct.pack(">Q", n)
        if not self.masked:
            return head + self.payload
        key = bytes(r.getrandbits(8) for _ in range(4))
        return head + key + bytes(c ^ key[i % 4] for i, c in enumerate(self.payload))

    def __repr__(self):
        return "Frame(op=%d fin=%d rsv=%d masked=%d len=%d form=%s announce=%s %r)" % (
            self.opcode, self.fin, self.rsv, self.masked, len(self.payload), self.form, self.announce, self.payload[:24])


def utf8_ok(b):
    try:
        b.decode("utf-8")
        return True
    except UnicodeDecodeError:
        return False


class Model:
    def __init__(self):
        self.active, self.op, self.buf, self.closed = False, 0, b"", False

    def feed(self, f):
        """-> the frames the server must send now: list of (opcode, payload)"""
        proto = (8, struct.pack(">H", 1002))   # protocol error: status code 1002
        n = f.announce if f.announce is not None else len(f.payload)
        control = f.opcode >= 8
        reserved = f.rsv or f.opcode in (3, 4, 5, 6, 7, 11, 12, 13, 14, 15)
        if not reserved and n > 16 * 1024 * 1024:
            self.closed = True
            return [(8, struct.pack(">H", 1009))]   # message too big
        if (reserved
                or (control and (n > 125 or not f.fin)) or not f.masked):
            self.closed = True
            return [proto]
        if f.opcode in (0, 1, 2):
            if f.opcode == 0:
                if not self.active:
                    self.closed = True
                    return [proto]
                self.buf += f.payload
            else:
                if self.active:
                    self.closed = True
                    return [proto]
                self.active, self.op, self.buf = True, f.opcode, f.payload
            if len(self.buf) > 16 * 1024 * 1024:
                self.closed = True
                return [(8, struct.pack(">H", 1009))]
            if not f.fin:
                return []
            msg, op = self.buf, self.op
            self.active, self.buf = False, b""
            if op == 1:
                if not utf8_ok(msg):
                    self.closed = True
                    return [(8, struct.pack(">H", 1007))]
                return [(1, b"text:" + msg)]
            return [(2, msg)]
        if f.opcode == 9:
            return [(10, f.payload)]
        if f.opcode == 8:
            self.closed = True
            return [(8, b"")]
        return []   # pong


TEXTS = [b"", b"a", b"hello", b"caf\xc3\xa9", b"\xe2\x82\xac", b"x" * 125, b"y" * 126, b"z" * 70000]
BAD = [b"\xff", b"\xc3", b"ab\xed\xa0\x80", b"\xc0\xaf", b"\xf4\x90\x80\x80"]


def gen_frame(r, model):
    roll = r.random()
    form = r.choice([None] * 8 + [16, 64])
    if roll < 0.40:
        op = 0 if model.active and r.random() < 0.8 else r.choice([1, 1, 2, 0 if r.random() < 0.15 else 1])
        data = r.choice(TEXTS)
        if r.random() < 0.10:
            data = data + r.choice(BAD)
        if r.random() < 0.15 and data:
            cut = r.randrange(len(data) + 1)
            data = data[:cut]                       # may split a character: only the whole message must be valid
        if form == 16 and len(data) >= 65536:
            form = None
        return Frame(op, data, fin=r.random() < 0.7, form=form)
    if roll < 0.55:
        return Frame(9, r.choice([b"", b"p", b"q" * 125]), form=r.choice([None, None, 16]))
    if roll < 0.62:
        return Frame(10, b"unsolicited")
    if roll < 0.70:
        return Frame(8, r.choice([b"", struct.pack(">H", 1000), struct.pack(">H", 1000) + b"bye"]))
    kind = r.choice(["rsv", "reserved", "unmasked", "bigcontrol", "fragcontrol", "huge", "newwhileactive"])
    if kind == "rsv":
        return Frame(r.choice([1, 2, 9]), b"x", rsv=r.randrange(1, 8))
    if kind == "reserved":
        return Frame(r.choice([3, 4, 5, 6, 7, 11, 12, 13, 14, 15]), b"x")
    if kind == "unmasked":
        return Frame(r.choice([1, 2, 9, 8]), b"x", masked=False)
    if kind == "bigcontrol":
        return Frame(r.choice([8, 9, 10]), b"c" * 126)
    if kind == "fragcontrol":
        return Frame(r.choice([8, 9, 10]), b"c", fin=False)
    if kind == "huge":
        return Frame(r.choice([1, 2]), b"", form=64, announce=r.choice([16 * 1024 * 1024 + 1, 2 ** 40, 2 ** 63]))
    return Frame(r.choice([1, 2]), b"again")


def connect(port):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall(("GET /echo HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % (port, key)).encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        c = s.recv(4096)
        if not c:
            raise OSError("handshake closed")
        buf += c
    if b" 101 " not in buf.split(b"\r\n")[0]:
        raise OSError("no upgrade: %r" % buf[:80])
    return s, buf.split(b"\r\n\r\n", 1)[1]


class Reader:
    def __init__(self, s, first):
        self.s, self.buf = s, first

    def need(self, n):
        while len(self.buf) < n:
            c = self.s.recv(65536)
            if not c:
                raise EOFError()
            self.buf += c

    def frame(self):
        self.need(2)
        op, n, at = self.buf[0] & 0x0F, self.buf[1] & 0x7F, 2
        if n == 126:
            self.need(4)
            n, at = struct.unpack(">H", self.buf[2:4])[0], 4
        elif n == 127:
            self.need(10)
            n, at = struct.unpack(">Q", self.buf[2:10])[0], 10
        self.need(at + n)
        payload, self.buf = self.buf[at:at + n], self.buf[at + n:]
        return (op, payload)


def send_pieces(s, data, r):
    if len(data) > 4096 or r.random() < 0.5:
        s.sendall(data)
        return
    i = 0
    while i < len(data):
        step = r.randrange(1, 8)
        s.sendall(data[i:i + step])
        i += step
        if r.random() < 0.3:
            time.sleep(0.001)


def run_case(port, r):
    """-> None, or a description of the first difference"""
    s, first = connect(port)
    rd = Reader(s, first)
    model = Model()
    sent = []
    try:
        for _ in range(r.randrange(1, 8)):
            f = gen_frame(r, model)
            sent.append(f)
            want = model.feed(f)
            try:
                send_pieces(s, f.wire(r), r)
            except OSError:
                # the server may close as soon as it sees a violation, before the rest of the frame is written
                if not model.closed:
                    return "send failed on an open connection after %r" % sent
            for w in want:
                try:
                    got = rd.frame()
                except (EOFError, socket.timeout, OSError) as e:
                    return "want %r, got %s after %r" % ((w[0], w[1][:40]), type(e).__name__, sent)
                if got != w:
                    return "want %r, got %r after %r" % ((w[0], w[1][:40]), (got[0], got[1][:40]), sent)
            if model.closed:
                break
        if not model.closed:
            end = Frame(9, b"end")
            s.sendall(end.wire(r))
            got = rd.frame()
            if got != (10, b"end"):
                return "an extra frame %r before the last pong after %r" % ((got[0], got[1][:40]), sent)
        else:
            s.settimeout(5)
            try:
                got = rd.frame()
                return "a frame %r after the close, after %r" % ((got[0], got[1][:40]), sent)
            except (EOFError, ConnectionResetError):
                pass
            except socket.timeout:
                return "the connection stayed open after the close, after %r" % sent
        return None
    finally:
        s.close()


def run_too_big_message(port, r):
    """Two fragments of 9 MB each: each under the frame limit, together over the message limit -> 1009."""
    s, first = connect(port)
    rd = Reader(s, first)
    model = Model()
    try:
        s.settimeout(60)
        for f in (Frame(2, bytes(9 * 1024 * 1024), fin=False), Frame(0, bytes(9 * 1024 * 1024), fin=False)):
            want = model.feed(f)
            data = bytes([f.opcode, 0x80 | 127]) + struct.pack(">Q", len(f.payload)) + bytes(4) + f.payload   # zero mask
            try:
                s.sendall(data)
            except OSError:
                if not model.closed:
                    return "send failed on an open connection"
            for w in want:
                try:
                    got = rd.frame()
                except (EOFError, OSError) as e:
                    return "a message of 18 MB: want %r, got %s" % (w, type(e).__name__)
                if got != w:
                    return "a message of 18 MB: want %r, got %r" % (w, (got[0], got[1][:20]))
        return None if model.closed else "a message of 18 MB was not refused"
    finally:
        s.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("fcgi")
    ap.add_argument("--cases", type=int, default=int(os.environ.get("LOOK_WS_FUZZ_CASES", "600")))
    ap.add_argument("--seed", type=int, default=20261129)
    ap.add_argument("--port", type=int, default=7591)
    a = ap.parse_args()
    r = random.Random(a.seed)
    with tempfile.TemporaryDirectory() as tmp:
        app = os.path.join(tmp, "app.lk")
        open(app, "w").write(APP)
        log = open(os.path.join(tmp, "server.log"), "w")
        env = dict(os.environ, LOOK_SECRET=os.environ.get("LOOK_SECRET", "ws-fuzz-secret-0123456789abcdef0123456789"))
        p = subprocess.Popen([os.path.abspath(a.fcgi), "--mode", "http", "--port", str(a.port), app],
                             stdout=log, stderr=log, env=env)
        failures = []
        try:
            for _ in range(100):
                try:
                    socket.create_connection(("127.0.0.1", a.port), timeout=1).close()
                    break
                except OSError:
                    time.sleep(0.1)
            for n in range(a.cases):
                try:
                    d = run_case(a.port, r)
                except OSError as e:
                    d = "connection error: %s" % e
                if d:
                    failures.append((n, d))
                    if len(failures) >= 8:
                        break
                if p.poll() is not None:
                    failures.append((n, "the server exited"))
                    break
            if p.poll() is None:
                d = run_too_big_message(a.port, r)
                if d:
                    failures.append(("18 MB", d))
        finally:
            p.kill()
            p.wait()
    print("websocket frames: %d connections, seed %d" % (a.cases, a.seed))
    for n, d in failures:
        print("  FAIL case %s: %s" % (n, d[:400]))
    if failures:
        print("FAIL: WebSocket frame handling differs from the RFC 6455 model")
        return 1
    print("PASS: echoes, pongs and closes are as the RFC 6455 model says")
    return 0


if __name__ == "__main__":
    sys.exit(main())
