#!/usr/bin/env bash
# After a hot reload the NEW program's queue handler runs, and only the NEW program's repeating
# timers fire.
#
# Both modules are process-wide singletons and setup runs again on every reload, so each reload used
# to ADD a registration instead of replacing one:
#   jobs::worker  - the old handler stayed first in the list and jobs_run drains the queue there, so a
#                   deployed fix never ran (measured: route at generation 12, job still handled by 1).
#   timer::every  - every generation's timer kept firing (measured: 8 generations, 80 ticks in 2 s
#                   where one timer gives ~10) - repeated side effects, growing with every deploy.
# Red on the old behaviour: the handler generation check fails, and the tick count is a multiple.
# Usage: reload_generation_test.sh <lk-fcgi>
FCGI="$(cd "$(dirname "${1:?usage: $0 <lk-fcgi>}")" && pwd)/$(basename "$1")"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"; [ -n "${pid:-}" ] && kill $pid 2>/dev/null' EXIT
PORT="${PORT:-7765}"
RELOADS="${RELOADS:-8}"
TICK_MS=200
WINDOW=2                              # seconds -> one timer gives ~10 ticks
export LOOK_SECRET="${LOOK_SECRET:-look-test-secret-0123456789abcdef0123456789}"
export LOOK_HOT_RELOAD_MS=0           # check every request: the reload lands as soon as the file moves

# $1 = generation number, baked into the handler and the route
write_app() {
    cat > "$TMP/app.lk.new" <<LK
use jobs
use cache
\$c = db::connect("sqlite://$TMP/jobs.db")
jobs::worker("mail", function(\$job) { cache::set("hgen", $1, 600); return true })
\$drain = timer::every(20, fn() => jobs::run(0))
\$tick  = timer::every($TICK_MS, function() { cache::set("ticks", (cache::get("ticks") ?? 0) + 1, 600) })
route("GET", "/push",  function() { jobs::push("mail", ["gen" => $1]); return response::text("pushed") })
route("GET", "/reset", function() { cache::set("ticks", 0, 600); cache::set("hgen", 0, 600); return response::text("reset") })
route("GET", "/ticks", fn() => response::text("" . (cache::get("ticks") ?? -1)))
route("GET", "/hgen",  fn() => response::text("" . (cache::get("hgen") ?? -1)))
route("GET", "/v",     fn() => response::text("$1"))
LK
    touch -d "+$((1 + $1)) seconds" "$TMP/app.lk.new"
    mv "$TMP/app.lk.new" "$TMP/app.lk"
}

# A deploy that registers a handler and a timer and THEN fails. Its routes never go live, so nothing
# it registered may take effect -- and it must not leave its timer behind either.
write_broken() {
    cat > "$TMP/app.lk.new" <<LK
use jobs
use cache
\$c = db::connect("sqlite://$TMP/jobs.db")
jobs::worker("mail", function(\$job) { cache::set("hgen", 999, 600); return true })
\$tick = timer::every($TICK_MS, function() { cache::set("ticks", (cache::get("ticks") ?? 0) + 1, 600) })
throw "broken deploy $1"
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

fail=0
for g in $(seq 2 "$RELOADS"); do
    write_app "$g"
    got="$(curl -s -m 3 "localhost:$PORT/v" 2>/dev/null)"
    if [ "$got" != "$g" ]; then echo "  FAIL reload $g did not take effect (/v = '$got')"; fail=1; break; fi
done

reloads_ok=0
if [ "$fail" = 0 ]; then
    reloads_ok=1
    # 1) Only the current generation's repeating timer fires.
    curl -s -m 2 -o /dev/null "localhost:$PORT/reset"
    sleep "$WINDOW"
    ticks="$(curl -s -m 3 "localhost:$PORT/ticks" 2>/dev/null)"
    expect=$(( WINDOW * 1000 / TICK_MS ))
    limit=$(( expect * 18 / 10 ))     # 1.8x: scheduling slack, far below the 8x of the old behaviour
    if ! [ "$ticks" -ge 1 ] 2>/dev/null; then
        echo "  FAIL tick counter unreadable ('$ticks')"; fail=1
    elif [ "$ticks" -gt "$limit" ]; then
        echo "  FAIL $RELOADS generations' timers are still firing: $ticks ticks in ${WINDOW}s (one timer gives ~$expect, limit $limit)"
        fail=1
    fi
fi

if [ "$reloads_ok" = 1 ]; then
    # 2) The job is handled by the CURRENT generation, not by the one that was deployed first.
    #    Checked even when (1) failed: the two halves are separate defects and a run should name both.
    curl -s -m 2 -o /dev/null "localhost:$PORT/push"
    hgen=-1
    for i in $(seq 1 60); do
        hgen="$(curl -s -m 2 "localhost:$PORT/hgen" 2>/dev/null)"
        [ "$hgen" = "$RELOADS" ] && break
        sleep 0.1
    done
    if [ "$hgen" != "$RELOADS" ]; then
        echo "  FAIL the job was handled by generation '$hgen', the deployed one is $RELOADS"
        fail=1
    fi
fi

# 3) A setup that FAILS leaves nothing behind: not its timer, not its job handler. Reusing the
#    previous generation number hid a failed attempt's own leftovers (measured: three broken deploys
#    then a good one left four timers firing, 40 ticks in 2 s).
if [ "$reloads_ok" = 1 ]; then
    for g in 101 102 103; do
        write_broken "$g"
        curl -s -m 3 -o /dev/null "localhost:$PORT/v" 2>/dev/null
        sleep 0.3
    done
    if ! kill -0 $pid 2>/dev/null; then
        echo "  FAIL server died on a broken deploy (it must stay up, answer 500 and recover)"
        fail=1
    else
        # A setup that throws makes the application unloadable, so the server answers an explicit 500
        # until the file is fixed -- that part is by design. What must NOT survive is what the failed
        # attempts registered, so deploy a good version and look at what is running.
        write_app 104
        for i in $(seq 1 60); do [ "$(curl -s -m 2 "localhost:$PORT/v" 2>/dev/null)" = "104" ] && break; sleep 0.2; done
        if [ "$(curl -s -m 2 "localhost:$PORT/v" 2>/dev/null)" != "104" ]; then
            echo "  FAIL the server never recovered after the broken deploys"
            fail=1
        fi
        curl -s -m 2 -o /dev/null "localhost:$PORT/reset"
        sleep "$WINDOW"
        bticks="$(curl -s -m 3 "localhost:$PORT/ticks" 2>/dev/null)"
        if ! [ "$bticks" -ge 1 ] 2>/dev/null || [ "$bticks" -gt "$limit" ]; then
            echo "  FAIL broken deploys left their timers running: $bticks ticks in ${WINDOW}s (limit $limit)"
            fail=1
        fi
        curl -s -m 2 -o /dev/null "localhost:$PORT/push"
        bh=-1
        for i in $(seq 1 60); do
            bh="$(curl -s -m 2 "localhost:$PORT/hgen" 2>/dev/null)"
            [ "$bh" = "104" ] && break
            sleep 0.1
        done
        if [ "$bh" != "104" ]; then
            echo "  FAIL after broken deploys the job was handled by generation '$bh' (999 = a broken one), expected 104"
            fail=1
        fi
    fi
fi

if grep -qiE "AddressSanitizer|LeakSanitizer|runtime error:" "$TMP/srv.log"; then
    echo "  FAIL sanitizer report in the server log"
    grep -iE "AddressSanitizer|runtime error:|SUMMARY" "$TMP/srv.log" | head -6
    fail=1
fi

if [ "$fail" = 0 ]; then
    kill -0 $pid 2>/dev/null \
        && echo "  OK   $RELOADS generations + 3 broken deploys: the newest good handler took the job, $ticks/$bticks ticks in ${WINDOW}s (one timer), server alive" \
        || { echo "  FAIL server died at the end"; fail=1; }
fi
kill $pid 2>/dev/null
exit $fail
