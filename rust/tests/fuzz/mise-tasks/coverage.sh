#!/usr/bin/env bash
#MISE description="Replay a corpus with LLVM coverage and export lcov for Coveralls"
#MISE raw=true
#USAGE arg "<target>"
set -euo pipefail
cd "$(dirname "$0")/.."
target="${usage_target:?}"
# shellcheck source=../helpers.sh
source ./helpers.sh

binary="$fuzz_target_dir/fuzz-coverage/x86_64-unknown-linux-gnu/release/fuzz"
llvm_bin="$(rustc --print sysroot)/lib/rustlib/x86_64-unknown-linux-gnu/bin"
RUSTFLAGS="${RUSTFLAGS:-} --cfg no_fuzzing --cfg deterministic_hash -C instrument-coverage -C debuginfo=line-tables-only" \
    cargo build --locked --release -p fuzz --bin fuzz \
    --target x86_64-unknown-linux-gnu --target-dir "$fuzz_target_dir/fuzz-coverage"

mkdir -p "coverage/$target"
temporary="$(mktemp -d "coverage/$target/.profiles.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
# The replay is single-threaded, so split the corpus into one batch per core.
# Inputs are named by their hash, so each batch gets a random mix of slow and fast ones.
inputs="$(find "corpus/$target" -type f | wc -l)"
cores="$(nproc)"
find "corpus/$target" -type f -print0 |
    LLVM_PROFILE_FILE="$temporary/%p-%m.profraw" \
        xargs -0 -n "$(((inputs + cores - 1) / cores))" -P "$cores" "$binary" "$target" --replay
"$llvm_bin/llvm-profdata" merge -sparse "$temporary"/*.profraw -o "$temporary/coverage.profdata"

# Dependencies and generated code are not ours to cover.
"$llvm_bin/llvm-cov" export -format=lcov -instr-profile="$temporary/coverage.profdata" \
    -ignore-filename-regex='/(\.cargo|rustc|target)/' "$binary" >"coverage/$target/lcov.info"
