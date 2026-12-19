#!/bin/sh
set -eu
report=build/ink-check.txt
test -s "$report"
cat "$report"
if grep -q '^FAIL ' "$report"; then exit 1; fi
test "$(grep -c '^PASS ' "$report")" -ge 30
grep -q '^PASS 4096 samples incremental replay' "$report"
test -s build/zoom-check.png
test -s build/search-check.png
test -s build/ink-check.png

grep -q '^PASS graphite pressure increases rendered density' "$report"
grep -q '^PASS whiteboard pan and pinch reuse composite' "$report"
grep -q '^PASS navigation returns to vector rendering' "$report"
grep -q '^PASS search page thumbnail rendered' "$report"
grep -q '^PASS search highlight and clear' "$report"
grep -q '^PASS SwiftUI search result with hit overlay' "$report"
grep -q '^PASS navigation uses compositor layer' "$report"
grep -q '^PASS highlighter visible above opaque photo' "$report"
grep -q '^PASS import image enters object selection' "$report"
grep -q '^PASS duplicate selects new image and dismisses tools' "$report"
grep -q '^PASS group selects both photos with tools hidden' "$report"
grep -q '^PASS empty lasso offers only copy and paste' "$report"
grep -q '^PASS tap dismisses empty lasso' "$report"
grep -q '^PASS finger hit selects image' "$report"
grep -q '^PASS mirror selected image' "$report"
grep -q '^PASS demo query returns text bounds' "$report"
grep -q '^PASS second blank tap dismisses paste' "$report"
grep -q '^PASS paste selects new image at tap with toolbar dismissed' "$report"
for name in lasso search; do
  test -s "build/$name-preview.png"
  test -s "build/$name-ready"
done
