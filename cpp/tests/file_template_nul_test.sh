#!/usr/bin/env bash
# A NUL byte no longer defeats the fixed directory/extension pattern in file:: and template::render.
#
# Every file:: function and template::render() validate the WHOLE path string for containment,
# but std::ifstream/std::ofstream open the path through a C API that stops at the first '\0'. So
# "dir/" . $input . ".ext" (the documented pattern for restricting a user-chosen name to one
# directory and one extension) could be defeated with a NUL byte: the validated string stays
# inside the root, but the opened string is shorter and reaches a file the app never meant to
# expose (.env, its own source — writable too, so this reached code execution through hot-reload).
#
# reject_path_control_chars() (path_guard.h) now rejects NUL and every other control character
# outright, called first in assert_in_file_root() and TemplateEngine::resolve_path().
# Usage: file_template_nul_test.sh <lk>
set -u
LK="$(cd "$(dirname "${1:?usage: $0 <lk>}")" && pwd)/$(basename "$1")"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/app"
fail=0
run() {   # name expected-text lk-source
    printf '%s\n' "$3" > "$T/app/t.lk"
    out="$(cd "$T/app" && "$LK" t.lk 2>&1 | grep -v '^\[20' | tr '\n' ' ')"
    if echo "$out" | grep -qF -- "$2"; then echo "  OK   $1"; else echo "  FAIL $1: want \"$2\", got: $(echo "$out" | cut -c1-160)"; fail=1; fi
}
echo "DB_PASS=topsecret-env-value" > "$T/app/.env"
run "NUL defeats the fixed .txt suffix"  "control character" 'use file
print(file::read("../.env\0.txt"))'
run "NUL defeats a template suffix"      "control character" 'use file
use template
print(template::render("../.env\0"))'
[ "$(cat "$T/app/.env" 2>/dev/null)" = "DB_PASS=topsecret-env-value" ] || { echo "  FAIL .env was read or moved through a NUL-truncated path"; fail=1; }
run "file::store's subdir rejects a control character"  "control character" 'use file
file::store(["name" => "x.txt", "path" => "x.txt", "type" => "text/plain", "size" => 1], "a\0b")'

echo
[ $fail = 0 ] && echo "PASS: a NUL byte no longer defeats file::/template:: path containment" || echo "FAIL"
exit $fail
