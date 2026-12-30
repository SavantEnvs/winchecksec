#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# 1) Upstream's own gtest suite (built by build.sh): report its pass/fail counts.
GT="$SRC/build/winchecksec_test"
[ -x "$GT" ] || { echo "missing $GT: build.sh did not build it" >&2; emit_ctrf "gtest" 0 1 0; exit 1; }
gout="$("$GT" 2>&1)"; echo "$gout"
gpass="$(printf '%s\n' "$gout" | sed -n 's/^\[  PASSED  \] \([0-9]*\) test.*/\1/p' | head -1)"
gfail="$(printf '%s\n' "$gout" | sed -n 's/^\[  FAILED  \] \([0-9]*\) test.*/\1/p' | head -1)"
gskip="$(printf '%s\n' "$gout" | sed -n 's/^\[  SKIPPED \] \([0-9]*\) test.*/\1/p' | head -1)"
gpass="${gpass:-0}"; gfail="${gfail:-0}"; gskip="${gskip:-0}"
# A crash / no summary line counts as one failure.
if ! printf '%s' "$gout" | grep -q '^\[  PASSED  \]' || [ "$gpass" -eq 0 ]; then gfail=$((gfail+1)); fi

# 2) Extra check: RUN the CLI that build.sh built on every upstream test asset and diff its JSON report against the
# committed golden file (known input -> known mitigation verdicts). A neutered or broken binary fails.
BIN="$SRC/build/winchecksec"
[ -x "$BIN" ] || { echo "missing $BIN: build.sh did not build it" >&2; emit_ctrf "winchecksec-golden" 0 1 0; exit 1; }
passed=0; failed=0
for f in test/assets/*/*.exe; do
  name="$(basename "$(dirname "$f")")-$(basename "$f" .exe)"
  want="mayhem/golden/$name.json"
  got="$("$BIN" --json "$f" 2>/dev/null | sed "s#$f#ASSET#")"
  if [ -f "$want" ] && [ "$got" = "$(cat "$want")" ]; then passed=$((passed+1)); else echo "MISMATCH: $name" >&2; failed=$((failed+1)); fi
done
emit_ctrf "gtest+golden" $((gpass+passed)) $((gfail+failed)) "$gskip"
