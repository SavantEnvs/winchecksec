#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# winchecksec = checksec.cpp (+ main.cpp CLI) on top of pe-parse and uthenticode (+ OpenSSL from apt).
# The two libraries come from the pinned sources the Dockerfile cached under /opt/toolchains/deps.
PEPARSE_SRC=/opt/toolchains/deps/pe-parse-2.1.1/src
UTH_SRC=/opt/toolchains/deps/uthenticode-2.0.1/src
B="$SRC/build"          # gitignored by upstream (build/)

# build_deps <prefix> <flags>: pe-parse then uthenticode, static, out of tree, into <prefix>.
build_deps() {
  local prefix="$1" flags="$2"
  cmake -S "$PEPARSE_SRC" -B "$prefix-pp" -DCMAKE_BUILD_TYPE=None -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_COMMAND_LINE_TOOLS=OFF -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags"
  cmake --build "$prefix-pp" -j"$MAYHEM_JOBS" --target install
  cmake -S "$UTH_SRC" -B "$prefix-uth" -DCMAKE_BUILD_TYPE=None -DBUILD_SHARED_LIBS=OFF \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_PREFIX_PATH="$prefix" \
        -DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags"
  cmake --build "$prefix-uth" -j"$MAYHEM_JOBS" --target install
}

# 1) Sanitized + coverage-instrumented libraries for the fuzz harness.
FUZZ_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -fsanitize=fuzzer-no-link"
build_deps "$B/fuzz-prefix" "-O1 $FUZZ_FLAGS"

# 2) The harness, twice (libFuzzer + standalone reproducer), with checksec.cpp compiled in.
LIBS=("$B/fuzz-prefix/lib/libuthenticode.a" "$B/fuzz-prefix/lib/libpe-parse.a" -lcrypto)
INC=(-I"$SRC/include" -I"$B/fuzz-prefix/include" -std=c++17 -DWINCHECKSEC_VERSION=\"$(cat VERSION)\")
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o "$B/lsan_off.o"
$CXX $FUZZ_FLAGS "${INC[@]}" -c checksec.cpp -o "$B/checksec-fuzz.o"
$CXX $FUZZ_FLAGS "${INC[@]}" -c mayhem/fuzz_checksec.cc -o "$B/fuzz_checksec.o"
$CXX $FUZZ_FLAGS $LIB_FUZZING_ENGINE "$B/fuzz_checksec.o" "$B/checksec-fuzz.o" "$B/lsan_off.o" \
     "${LIBS[@]}" -o /mayhem/fuzz_checksec
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$B/standalone_main.o"
$CXX $FUZZ_FLAGS "$B/standalone_main.o" "$B/fuzz_checksec.o" "$B/checksec-fuzz.o" "$B/lsan_off.o" \
     "${LIBS[@]}" -o /mayhem/fuzz_checksec-standalone

# 3) The CLI with NORMAL flags (no sanitizers) on normally-built libraries: what test.sh runs.
build_deps "$B/test-prefix" "-O2"
$CXX -O2 -std=c++17 -I"$SRC/include" -I"$B/test-prefix/include" -DWINCHECKSEC_VERSION=\"$(cat VERSION)\" \
     checksec.cpp main.cpp "$B/test-prefix/lib/libuthenticode.a" "$B/test-prefix/lib/libpe-parse.a" -lcrypto \
     -o "$B/winchecksec"

# 4) Upstream's gtest suite (test/winchecksec-test.cpp + test/main.cpp), normal flags, apt libgtest-dev,
#    on the normally-built libraries. Asset path is the absolute test/assets dir (WINCHECKSEC_TEST_ASSETS).
$CXX -O2 -std=c++17 -I"$SRC/include" -I"$B/test-prefix/include" -DWINCHECKSEC_VERSION=\"$(cat VERSION)\" \
     -DWINCHECKSEC_TEST_ASSETS=\"$SRC/test/assets\" \
     checksec.cpp test/winchecksec-test.cpp test/main.cpp \
     "$B/test-prefix/lib/libuthenticode.a" "$B/test-prefix/lib/libpe-parse.a" -lcrypto -lgtest -lpthread \
     -o "$B/winchecksec_test"
