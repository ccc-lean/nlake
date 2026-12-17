#!/usr/bin/env bash
# Run every Lake test with a given `lake` (default: the installed lake-plus toolchain).
#
#   doc/ccc-claude/test-all.sh [path/to/lake] [outdir]
#   JOBS=3 doc/ccc-claude/test-all.sh          # three tests at a time
#
# Writes one log per test and `summary.txt` to `outdir`; exits non-zero if a test
# outside KNOWN_FAIL fails. KNOWN_FAIL lists tests that fail with official Lake too.
set -uo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
LAKEBIN=${1:-$HOME/.local/share/lean4-lakeplus/bin/lake}
OUT=${2:-$REPO/tests/lake/.lake/test-results}
# `toolchain`: needs elan to resolve toolchains over the network the way upstream CI does.
KNOWN_FAIL=${KNOWN_FAIL:-toolchain}
TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)

# JOBS tests run at a time (default 1). Each test has its own state directory
# (run_test.sh); mind the memory: a test runs one or a few `lean` processes.
JOBS=${JOBS:-1}

rm -rf "$OUT"; mkdir -p "$OUT/status"
cd "$REPO/tests/lake"
run_one() {
  local t=$1 start r
  start=$(date +%s)
  if LAKE="$LAKEBIN" ${TIMEOUT_CMD:+$TIMEOUT_CMD 900} ./run_test.sh "tests/$t" > "$OUT/$t.log" 2>&1; then
    r=PASS
  else
    r=FAIL
  fi
  echo "$r $t $(( $(date +%s)-start ))s" | tee "$OUT/status/$t"
  ./run_clean.sh "tests/$t" > /dev/null 2>&1 || true
}
export -f run_one; export LAKEBIN OUT TIMEOUT_CMD
for d in ${TESTS:-tests/*/}; do
  t=$(basename "$d"); [ -f "tests/$t/test.sh" ] && echo "$t"
done | xargs -P "$JOBS" -I{} bash -c 'run_one "$1"' _ {}

pass=0; fail=0; unexpected=()
for f in "$OUT"/status/*; do
  read -r r t _ < "$f"; cat "$f" >> "$OUT/summary.txt"
  if [ "$r" = PASS ]; then pass=$((pass+1)); else
    fail=$((fail+1))
    case " $KNOWN_FAIL " in *" $t "*) ;; *) unexpected+=("$t");; esac
  fi
done
echo "passed: $pass, failed: $fail (known: $KNOWN_FAIL)" | tee -a "$OUT/summary.txt"
if [ ${#unexpected[@]} -gt 0 ]; then
  echo "unexpected failures: ${unexpected[*]}" | tee -a "$OUT/summary.txt"
  for t in "${unexpected[@]}"; do echo "::group::$t"; tail -40 "$OUT/$t.log"; echo "::endgroup::"; done
  exit 1
fi
