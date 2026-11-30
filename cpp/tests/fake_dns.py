#!/usr/bin/env python3
"""A DNS server for tests: TXT answers for a few names, UDP and TCP on 127.0.0.1:<port>.
small.test  one ordinary record
big.test    200 records, about 53 KB: over UDP the answer says "truncated", the resolver asks again over TCP
long.test   one record of 700 characters, sent as three strings
loop.test   an answer whose name is a compression pointer to itself
fail.test   SERVFAIL
Usage: fake_dns.py <port>
"""
import socket
import struct
import sys
import threading

PORT = int(sys.argv[1])


def name_of(msg, at):
    parts = []
    while msg[at]:
        parts.append(msg[at + 1:at + 1 + msg[at]].decode("ascii", "replace"))
        at += 1 + msg[at]
    return ".".join(parts).lower(), at + 1


def records(name):
    if name == "big.test":
        return ["x" * 250 + str(i) for i in range(200)]
    if name == "small.test":
        return ["v=spf1 -all"]
    if name == "long.test":
        return ["y" * 700]
    return []


def txt_rdata(text):
    b = text.encode()
    out = b""
    for i in range(0, len(b), 255):
        out += bytes([len(b[i:i + 255])]) + b[i:i + 255]
    return out


def answer(query, tcp):
    qid = query[:2]
    name, end = name_of(query, 12)
    question = query[12:end + 4]
    if name == "fail.test":
        return qid + struct.pack(">HHHHH", 0x8182, 1, 0, 0, 0) + question
    if name == "loop.test":
        at = 12 + len(question)
        rd = txt_rdata("v=spf1 +all")
        return (qid + struct.pack(">HHHHH", 0x8180, 1, 1, 0, 0) + question
                + struct.pack(">H", 0xC000 | at) + struct.pack(">HHIH", 16, 1, 60, len(rd)) + rd)
    rrs = records(name)
    body = b""
    for t in rrs:
        rd = txt_rdata(t)
        body += b"\xc0\x0c" + struct.pack(">HHIH", 16, 1, 60, len(rd)) + rd     # the name: a pointer to the question
    if not tcp and 12 + len(question) + len(body) > 512:
        return qid + struct.pack(">HHHHH", 0x8380, 1, 0, 0, 0) + question
    return qid + struct.pack(">HHHHH", 0x8180, 1, len(rrs), 0, 0) + question + body


def udp(s):
    while True:
        q, a = s.recvfrom(4096)
        s.sendto(answer(q, False), a)


def tcp_conn(c):
    try:
        while True:
            head = c.recv(2)
            if len(head) < 2:
                break
            n = struct.unpack(">H", head)[0]
            q = b""
            while len(q) < n:
                q += c.recv(n - len(q))
            r = answer(q, True)
            c.sendall(struct.pack(">H", len(r)) + r)
    except OSError:
        pass
    c.close()


u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
u.bind(("127.0.0.1", PORT))
t = socket.socket()
t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
t.bind(("127.0.0.1", PORT))
t.listen(20)
threading.Thread(target=udp, args=(u,), daemon=True).start()
while True:
    conn, _ = t.accept()
    threading.Thread(target=tcp_conn, args=(conn,), daemon=True).start()
