#!/usr/bin/env bash
# Regression tests for scripts/fuzz-seeded.sh. Uses a stub forge on PATH, so no compilation runs.
#
# Author: Sirius (@siriusthemaster)
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="${here}/fuzz-seeded.sh"
stub="$(mktemp -d)"
trap 'rm -rf "$stub"' EXIT
cat > "${stub}/forge" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "forge Version: stub"; exit 0; fi
echo "STUB-ARGS:$*"
STUB
chmod +x "${stub}/forge"

fail=0
good="0123456789abcdef0123456789ABCDEF01234567"
secret="https://rpc.example.invalid/v2/SECRETKEY123"

run() { PATH="${stub}:$PATH" GITHUB_SHA= FUZZ_SHA="$1" bash "$script" "${@:2}" 2>&1; }

expect_reject() {
  local name="$1" value="$2" out rc
  out="$(run "$value" -vv)"; rc=$?
  if [ "$rc" -ne 2 ] || printf '%s' "$out" | grep -q 'STUB-ARGS'; then
    echo "FAIL reject ${name}: rc=${rc}"; fail=1
  else
    echo "ok   reject ${name}"
  fi
}

expect_reject "multiline with a valid line" "$(printf 'bad\n%s' "$good")"
expect_reject "valid line then junk line" "$(printf '%s\nbad' "$good")"
expect_reject "39 hex" "${good:0:39}"
expect_reject "41 hex" "${good}0"
expect_reject "0x prefix" "0x${good}"
expect_reject "non hex" "${good:0:39}g"
expect_reject "trailing space" "${good} "

out="$(run "$good" -vv --fork-url "$secret")"; rc=$?
if [ "$rc" -ne 0 ]; then echo "FAIL valid sha: rc=${rc}"; fail=1; else echo "ok   valid sha accepted"; fi
if ! printf '%s' "$out" | grep -q "STUB-ARGS:test --fuzz-seed 0x${good} -vv --fork-url ${secret}"; then
  echo "FAIL forwarded args"; fail=1
else
  echo "ok   seed and args forwarded to forge"
fi
if printf '%s' "$out" | grep -v '^STUB-ARGS:' | grep -q 'SECRETKEY123'; then
  echo "FAIL wrapper echoed a forwarded argument"; fail=1
else
  echo "ok   forwarded args not echoed by the wrapper"
fi

exit "$fail"
