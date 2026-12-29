#!/usr/bin/env bash
# A server that cannot create a thread keeps answering.
#
# A finished connection's stack goes to the fiber stack cache, and the first one starts the cache's
# trimmer thread. That happens in ~Fiber: when the thread could not be created (memory, ulimit -v / -u)
# the exception left a destructor and the process died with "terminate called" — at startup in place of
# the reason, and in a running server on its first finished connection.
# Here pthread_create itself is made to fail while a file exists, so the shortage happens at exactly
# that moment, every time:
#   1) no connection has finished yet, threads cannot be created: every request is answered
#   2) threads can be created again: requests are answered and the trimmer starts (it is tried again)
# Usage: fiber_stack_cache_no_thread_test.sh <lk-fcgi> [port]   (Linux; needs a C compiler)
set -u
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi> [port]}")" && pwd)/$(basename "$1")"
PORT="${2:-7963}"
T="$(mktemp -d)"; pid=""; trap '[ -n "$pid" ] && kill -9 "$pid" 2>/dev/null; rm -rf "$T"' EXIT
fail=0
bad() { echo "  FAIL $1"; fail=1; }
cat > "$T/shim.c" <<'C'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <unistd.h>
/* pthread_create says EAGAIN while $NO_THREADS exists, and leaves a mark that it did. */
int pthread_create(pthread_t* t, const pthread_attr_t* a, void* (*f)(void*), void* arg) {
    static int (*real)(pthread_t*, const pthread_attr_t*, void* (*)(void*), void*);
    if (!real) *(void**)&real = dlsym(RTLD_NEXT, "pthread_create");
    const char* flag = getenv("NO_THREADS");
    if (flag && access(flag, F_OK) == 0) {
        FILE_MARK
        return EAGAIN;
    }
    return real(t, a, f, arg);
}
C
sed -i 's|FILE_MARK|const char* mark = getenv("REFUSED"); if (mark) { int fd = open(mark, O_CREAT \| O_WRONLY \| O_APPEND, 0600); if (fd >= 0) { if (write(fd, "x", 1) < 0) {} close(fd); } }|; s|#include <errno.h>|#include <errno.h>\n#include <fcntl.h>|' "$T/shim.c"
"${CC:-gcc}" -shared -fPIC -o "$T/shim.so" "$T/shim.c" -ldl -lpthread 2> "$T/cc.txt" || { cat "$T/cc.txt"; echo "FAIL: the shim does not compile"; exit 1; }
printf 'route("GET", "/ok", fn() => response::text("alive"))\n' > "$T/a.lk"
( cd "$T" && LOOK_FIBER_DISPATCH=1 NO_THREADS="$T/no_threads" REFUSED="$T/refused" LD_PRELOAD="$T/shim.so" \
    exec "$FCGI" --mode http --port "$PORT" --workers 2 a.lk > "$T/log" 2>&1 ) & pid=$!
# Not by connecting: the first finished connection is what this test is about.
for i in $(seq 1 100); do grep -q "Listening on" "$T/log" && break; sleep 0.1; done
grep -q "Listening on" "$T/log" || { cat "$T/log"; echo "FAIL: the server did not start"; exit 1; }
threads() { ls "/proc/$pid/task" 2>/dev/null | wc -l; }
ask() {   # ask <n>: how many of n requests, each on its own connection, are answered
    local ok=0 i
    for i in $(seq 1 "$1"); do [ "$(curl -s -m 3 "localhost:$PORT/ok")" = alive ] && ok=$((ok+1)); done
    echo "$ok"
}
before="$(threads)"
touch "$T/no_threads"
n="$(ask 20)"
[ "$n" = 20 ] && echo "  OK   no thread can be created: 20 of 20 requests answered" || bad "no thread can be created: $n of 20 requests answered"
kill -0 "$pid" 2>/dev/null || { bad "the process died: $(grep -m1 -a terminate "$T/log")"; echo "FAIL: a missing thread ends the server"; exit 1; }
[ -s "$T/refused" ] || bad "no thread creation was refused: this test did not reach the cache"
rm -f "$T/no_threads"
n="$(ask 20)"
[ "$n" = 20 ] && echo "  OK   threads are back: 20 of 20 requests answered" || bad "threads are back: $n of 20 requests answered"
after="$(threads)"
[ "$after" -gt "$before" ] && echo "  OK   the trimmer started on a later connection" || bad "the trimmer never started ($before threads before, $after after)"
[ $fail = 0 ] && echo "PASS: a server that cannot create a thread keeps answering" || { echo "FAIL: fiber stack cache without a thread"; exit 1; }
