#!/usr/bin/env bash
# jobs::worker survives a hot reload: the queue handler list is read as a snapshot, never as a
# live reference.
#
# A hot reload runs setup again, so every jobs::worker() call registers once more and the handler
# vector grows. jobs::run held a REFERENCE into that vector (runtime_host.cpp) and the timer
# thread walked it while a reload pushed onto it from the request thread, lockless. When the
# push reallocated, the walk read freed memory -- ASan: heap-use-after-free in JobStore::next.
# Hot reload is on by default and cannot be switched off, so this is reached on every deploy
# that lands while a job is being processed, not only in development.
# Usage: jobs_worker_reload_test.sh <lk-fcgi>   (an ASan build makes the read visible)
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi>}")" && pwd)/$(basename "$1")"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"; [ -n "${pid:-}" ] && kill $pid 2>/dev/null' EXIT
PORT="${PORT:-7764}"
RELOADS="${RELOADS:-24}"
export LOOK_SECRET="${LOOK_SECRET:-look-test-secret-0123456789abcdef0123456789}"
export LOOK_HOT_RELOAD_MS=0          # check every request: the reload lands as soon as the file moves
export ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=0:abort_on_error=1}"
export UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}"

# $1 = generation number, written into the handler so each reload is a different program
write_app() {
    cat > "$TMP/app.lk.new" <<LK
use jobs
use cache
\$c = db::connect("sqlite://$TMP/jobs.db")
jobs::worker("mail", function(\$job) { cache::set("done", (cache::get("done") ?? 0) + 1, 600); return true })
\$tick = timer::every(20, fn() => jobs::run(0))
route("GET", "/push", function() { jobs::push("mail", ["gen" => $1]); return response::text("pushed") })
route("GET", "/v", fn() => response::text("$1"))
LK
    touch -d "+$((1 + $1)) seconds" "$TMP/app.lk.new"
    mv "$TMP/app.lk.new" "$TMP/app.lk"
}

write_app 1
cd "$TMP" || exit 1
"$FCGI" --mode http --port "$PORT" app.lk > "$TMP/srv.log" 2>&1 &
pid=$!
for i in $(seq 1 100); do [ "$(curl -s -m 1 "localhost:$PORT/v" 2>/dev/null)" = "1" ] && break; sleep 0.1; done
if ! kill -0 $pid 2>/dev/null; then echo "  FAIL server did not start"; sed -n '1,20p' "$TMP/srv.log"; exit 1; fi

# Keep jobs flowing (the timer thread is inside the handler walk) and reload underneath it.
fail=0
for g in $(seq 2 "$RELOADS"); do
    curl -s -m 2 -o /dev/null "localhost:$PORT/push"
    curl -s -m 2 -o /dev/null "localhost:$PORT/push"
    write_app "$g"
    got="$(curl -s -m 3 "localhost:$PORT/v" 2>/dev/null)"
    if ! kill -0 $pid 2>/dev/null; then
        echo "  FAIL server died after reload $g"
        grep -iE "AddressSanitizer|SUMMARY|SEGV|runtime error" "$TMP/srv.log" | head -4
        fail=1; break
    fi
    if [ "$got" != "$g" ]; then echo "  FAIL reload $g did not take effect (/v = '$got')"; fail=1; break; fi
done

# A sanitizer may report without killing the process: the report itself is a failure.
if grep -qiE "AddressSanitizer|LeakSanitizer|runtime error:" "$TMP/srv.log"; then
    echo "  FAIL sanitizer report in the server log"
    grep -iE "AddressSanitizer|runtime error:|SUMMARY" "$TMP/srv.log" | head -6
    fail=1
fi

if [ "$fail" = 0 ]; then
    curl -s -m 2 -o /dev/null "localhost:$PORT/push"
    sleep 1
    kill -0 $pid 2>/dev/null && echo "  OK   $RELOADS hot reloads while jobs were processed: no sanitizer report, server alive" \
                             || { echo "  FAIL server died at the end"; fail=1; }
fi
kill $pid 2>/dev/null
exit $fail
