#!/usr/bin/env python3
# Helper for upgrade_refuse_slot_test.sh.
#
# mode "leak": flood N refused WS requests from this one connection (one source address), then
# confirm a legitimate WS from the same address still upgrades — catches the slot counter leaking
# upward (never released, so it looks permanently full).
#
# mode "double": after an optional flood of refused requests, open EXACTLY `limit` legitimate WS
# connections from this address at once (must all succeed) then try ONE more (must be refused) —
# catches the slot counter leaking downward (double-released, so it lets the address exceed its
# configured ceiling).
import socket, sys

PORT = int(sys.argv[1])

def ws_request(extra_headers=b""):
    return (b"GET /admin/live HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n" + extra_headers + b"\r\n")

def refused_ws():
    s = socket.create_connection(("127.0.0.1", PORT), timeout=3)
    s.sendall(ws_request())
    s.settimeout(3)
    data = b""
    try:
        while True:
            c = s.recv(4096)
            if not c: break
            data += c
    except socket.timeout:
        pass
    s.close()
    return data[9:12]

def open_legit():
    s = socket.create_connection(("127.0.0.1", PORT), timeout=3)
    s.sendall(ws_request(b"Authorization: Bearer good\r\n"))
    s.settimeout(3)
    data = s.recv(4096)
    return s, data[9:12]

mode = sys.argv[2]

if mode == "leak":
    N = int(sys.argv[3]) if len(sys.argv) > 3 else 1500
    fails = 0
    for i in range(N):
        st = refused_ws()
        if st != b"403":
            fails += 1
    print("refused attempts: %d/%d got 403" % (N - fails, N))
    s, st = open_legit()
    print("legit WS after flood -> status:", st)
    if st == b"101":
        print("PASS: the per-IP slot was not exhausted/leaked by the refused flood")
        s.close()
    else:
        print("FAIL: legitimate connection from the same IP was refused after the flood")
        sys.exit(1)

elif mode == "double":
    limit = int(sys.argv[3])
    flood_n = int(sys.argv[4]) if len(sys.argv) > 4 else 1500
    for i in range(flood_n):
        refused_ws()
    print("flooded %d refused attempts first" % flood_n)

    opened = []
    for i in range(limit):
        s, st = open_legit()
        if st != b"101":
            print("FAIL: connection %d/%d (within the configured limit) was refused -- status %r" % (i + 1, limit, st))
            sys.exit(1)
        opened.append(s)
    print("opened %d/%d legitimate connections (at the configured limit)" % (limit, limit))

    s_over, st_over = open_legit()
    if st_over == b"101":
        print("FAIL: connection %d (one OVER the configured limit) was accepted -- the slot counter "
              "let this address exceed its ceiling (double-release)" % (limit + 1))
        sys.exit(1)
    print("the (limit+1)th connection got status %r" % (st_over,))
    print("PASS: the per-IP slot correctly refused one connection over the configured limit")
    for s in opened:
        s.close()
    s_over.close()

else:
    print("usage: upgrade_refuse_slot.py PORT leak|double ...", file=sys.stderr)
    sys.exit(2)
