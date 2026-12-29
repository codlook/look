#!/usr/bin/env python3
# Starts lk-fcgi the way mod_fcgid/FcgidWrapper really does: fd 0 is a LISTENING socket,
# not a connected stream, and the application must accept() on it itself.
#   fcgi_listen_sock.py <lk-fcgi> <app.lk> <port>
# Keeps the process alive and prints its pid, so the shell test can drive it and stop it.
import socket, subprocess, sys, os, time

binary, app, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
ls.bind(("127.0.0.1", port))
ls.listen(16)

env = dict(os.environ)
env.setdefault("LOOK_SECRET", "0123456789abcdef0123456789abcdef")
env["DOCUMENT_ROOT"] = os.path.dirname(os.path.abspath(app))
# No --port: this is the FcgidWrapper shape. stdin is the listening socket.
p = subprocess.Popen([binary, app], stdin=ls.fileno(),
                     stdout=open(sys.argv[4], "wb"), stderr=subprocess.STDOUT, env=env)
ls.close()   # the child owns it now
print(p.pid, flush=True)
try:
    p.wait()
except KeyboardInterrupt:
    pass
