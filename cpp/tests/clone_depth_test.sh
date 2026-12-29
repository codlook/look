#!/usr/bin/env bash
# Copying a deep value is bounded by ONE depth counter, whatever the links are made of.
#
# Arrays and structs were already bounded (value_nesting_test.sh). A closure that captures a
# closure was not: cache::set / send / parallel deep-copy the captured values, and that branch of
# the walk had no bound, while every other branch of the same walk had one.
#
# The guard therefore sits in the value walk and shares its counter with the array/struct branches.
# This test pins both halves of that: a chain of closures is bounded, and a chain that ALTERNATES
# closure -> captured array -> closure is bounded at the same total depth. A per-kind counter would
# pass the first half and let the second through, so the mixed case is the one with teeth.
#
# POSITIVE CONTROL: a chain well under the limit still works, through all three copying paths.
set -u
LK="$(cd "$(dirname "${1:?usage: $0 <lk>}")" && pwd)/$(basename "$1")"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
NE="Value nested too deeply"

# chain <n> <mode> <kind> -- kind=fn: closure captures closure; kind=mixed: closure captures an
# array that holds the next closure, so each link costs one closure AND one array level.
cat > "$T/chain.lk" <<'LK'
use cache
$n    = int(env("N"))
$mode = env("MODE")
$kind = env("KIND")
$f = fn($x) => $x
for ($i = 0; $i < $n; $i = $i + 1) {
    if ($kind == "fn") { $f = fn($x) use ($f) => $f($x) }
    else { $box = [$f]; $f = fn($x) use ($box) => $box[0]($x) }
}
try {
    if ($mode == "cache") { cache::set("pipe", $f) }
    if ($mode == "send")  { $ch = channel(); send($ch, $f) }
    if ($mode == "parallel") {
        $ch = channel()
        parallel(function() use ($f, $ch) { send($ch, 1) })
        receive($ch)
    }
    print("copied")
} catch ($e) { print("caught: " . $e) }
LK

run() { N="$1" MODE="$2" KIND="$3" timeout 180 "$LK" "$T/chain.lk" 2>&1; }

for mode in cache send parallel; do
    for kind in fn mixed; do
        out=$(run 400 "$mode" "$kind"); rc=$?
        if [ $rc -eq 0 ] && [ "${out#copied}" != "$out" ]; then
            echo "  OK   $mode/$kind: a chain under the limit is copied (positive control)"
        else
            echo "  FAIL $mode/$kind: a chain under the limit did not copy -- rc=$rc out: ${out:0:90}"; fail=1
        fi

        out=$(run 40000 "$mode" "$kind"); rc=$?
        case "$rc:$out" in
            0:*"$NE"*) echo "  OK   $mode/$kind: a chain over the limit is a catchable error, the process lives" ;;
            139:*|134:*) echo "  FAIL $mode/$kind: the process CRASHED (rc=$rc) instead of raising an error"; fail=1 ;;
            0:copied*)   echo "  FAIL $mode/$kind: a 40000-deep chain was copied -- the walk is unbounded again"; fail=1 ;;
            *)           echo "  FAIL $mode/$kind: rc=$rc out: ${out:0:90}"; fail=1 ;;
        esac
    done
done

[ $fail -eq 0 ] && echo "PASS: copying a deep value is bounded by one counter, closures included" \
                || echo "FAIL: deep value copy"
exit $fail
