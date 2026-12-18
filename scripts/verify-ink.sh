#!/bin/sh
set -eu
report=build/ink-check.txt
test -s "$report"
cat "$report"
if grep -q '^FAIL ' "$report"; then exit 1; fi
test "$(grep -c '^PASS ' "$report")" -ge 30
grep -q '^PASS 4096 samples incremental replay' "$report"
test -s build/zoom-check.png
test -s build/ink-check.png
