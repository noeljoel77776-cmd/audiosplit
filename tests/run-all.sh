#!/bin/zsh
# Runs every automated test that does not need a human. Real audio devices are used, at volume 0.
set -uo pipefail
ROOT="${0:A:h:h}"
fail=0
step() { print -P "\n%B› $1%b"; }

step "Swift tests (unit, real Core Audio devices, real loopback sockets)"
swift test --package-path "$ROOT/macOS" 2>&1 | grep -E "􁁛  Test run|􀢄|error:" || true
swift test --package-path "$ROOT/macOS" >/dev/null 2>&1 || fail=1

step "Extension typecheck + build"
(cd "$ROOT/chrome-extension" && npx tsc --noEmit && node build.mjs >/dev/null) || fail=1

step "Wire end-to-end: two streams → two physical devices (silent)"
swift build --package-path "$ROOT/macOS" >/dev/null 2>&1
"$ROOT/macOS/.build/debug/audiosplitd" --stats 60 </dev/null >/dev/null 2>&1 &
ENGINE=$!
sleep 1.5
# Picks the first two physical (non-aggregate) devices unless A/B are given.
A="${A:-}"; B="${B:-}"
if [[ -z "$A" || -z "$B" ]]; then
  devs=("${(@f)$("$ROOT/macOS/.build/debug/audiosplitd" --list-devices | grep -v aggregate | sed -E 's/^\[[0-9]+\] (.*) — .*/\1/')}")
  A="${A:-${devs[1]}}"; B="${B:-${devs[2]}}"
fi
node "$ROOT/scripts/wire-test-client.mjs" --a "$A" --b "$B" --seconds 8 --volume 0 | tail -3 || fail=1
kill -INT $ENGINE 2>/dev/null; wait $ENGINE 2>/dev/null

print
(( fail )) && print -P "%F{red}SOME TESTS FAILED%f" || print -P "%F{green}ALL AUTOMATED TESTS PASSED%f"
exit $fail
