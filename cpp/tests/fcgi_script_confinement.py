#!/usr/bin/env python3
# Minimal FastCGI client for tests: fcgi_script_confinement.py PORT key=val [key=val ...] -> prints the body.
# Unlike fcgi_get.py, every CGI param is given explicitly by the caller (no fixed set) — used to send a
# PATH_TRANSLATED/SCRIPT_FILENAME/DOCUMENT_ROOT combination a real web server would never produce.
import socket, struct, sys
def rec(t, rid, content):
    return struct.pack("!BBHHBx", 1, t, rid, len(content), 0) + content
def nv(k, v):
    k = k.encode(); v = v.encode()
    def L(n): return bytes([n]) if n < 128 else struct.pack("!I", n | 0x80000000)
    return L(len(k)) + L(len(v)) + k + v
port = int(sys.argv[1])
params = dict(a.split("=", 1) for a in sys.argv[2:])
params.setdefault("SERVER_PROTOCOL", "HTTP/1.1")
params.setdefault("SERVER_NAME", "x")
params.setdefault("SERVER_PORT", "80")
params.setdefault("REMOTE_ADDR", "127.0.0.1")
s = socket.create_connection(("127.0.0.1", port), timeout=10)
p = b"".join(nv(k, v) for k, v in params.items())
s.sendall(rec(1, 1, struct.pack("!HB5x", 1, 0)) + rec(4, 1, p) + rec(4, 1, b"") + rec(5, 1, b""))
out = b""
try:
    while True:
        h = s.recv(8, socket.MSG_WAITALL)
        if len(h) < 8: break
        v, t, rid, cl, pl = struct.unpack("!BBHHB", h[:7])
        body = s.recv(cl + pl, socket.MSG_WAITALL)[:cl] if cl + pl else b""
        if t == 6: out += body
        if t == 3: break
except Exception as e:
    print("[client error %r]" % e)
sys.stdout.write(out.decode("utf-8", "replace"))
