#!/usr/bin/env python3
"""Verifies the messages written by dkim_sign_test with dkimpy (an independent DKIM implementation).
The public key is handed to dkimpy directly, so no DNS is asked. Usage: dkim_sign_verify.py <public-key.pem> <dir>
Needs: pip install dkimpy"""
import glob
import os
import sys

import dkim

pub = "".join(l.strip() for l in open(sys.argv[1]) if not l.startswith("-----"))
record = ("v=DKIM1; k=rsa; p=" + pub).encode()


def dns(name, timeout=5):
    return record


bad = 0
files = sorted(glob.glob(os.path.join(sys.argv[2], "*.eml")))
for path in files:
    message = open(path, "rb").read()
    try:
        ok = dkim.verify(message, dnsfunc=dns)
    except Exception as e:                      # a malformed signature is a failure too
        ok = False
        print("  (%s)" % e)
    print("  %s %s" % ("OK  " if ok else "FAIL", os.path.basename(path)[:-4]))
    bad += 0 if ok else 1
# a control: a changed body must not verify
changed = open(files[0], "rb").read() + b"added\r\n"
if dkim.verify(changed, dnsfunc=dns):
    print("  FAIL a changed body still verifies - the check proves nothing")
    bad += 1
else:
    print("  OK   control: a changed body does not verify")
if not files or bad:
    print("FAIL: DKIM signatures (%d bad)" % bad)
    sys.exit(1)
print("PASS: %d signed messages verify with dkimpy" % len(files))
