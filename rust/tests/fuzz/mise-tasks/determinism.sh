#!/usr/bin/env bash
#MISE description="Check that identical inputs consume identical randomness across processes and that logging does not change a run"
#MISE raw=true
#USAGE arg "<target>"
set -euo pipefail
cd "$(dirname "$0")/.."
target="${usage_target:?}"
# shellcheck source=../helpers.sh
source ./helpers.sh
export LC_ALL=C
ulimit -c 0
shopt -s nullglob
inputs=("corpus/$target"/*)
if [ "${#inputs[@]}" -eq 0 ]; then
    echo "The $target corpus is empty" >&2
    exit 1
fi
build_replay

temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
# The replay task already runs every input; every eighth is enough to compare processes.
mkdir "$temporary/inputs"
for index in "${!inputs[@]}"; do
    if ((index % 8 == 0)); then
        cp "${inputs[index]}" "$temporary/inputs/$index-0"
    fi
done
samples=8
[ "${#inputs[@]}" -ge "$samples" ] || samples="${#inputs[@]}"
for ((sample = 0; sample < samples; sample++)); do
    index=$((sample * ${#inputs[@]} / samples))
    for copy in 0 1 2 3 4; do
        cp "${inputs[index]}" "$temporary/inputs/$index-$copy"
    done
done

# Each input copy runs alone in a fresh process, like a forkserver child, one process per core.
export replay_binary target
for run in 1 2; do
    mkdir "$temporary/fingerprints-$run"
    # shellcheck disable=SC2016
    find "$temporary/inputs" -type f -print0 |
        xargs -0 -P "$(nproc)" -I{} sh -c \
            'RUST_LOG= "$replay_binary" "$target" --replay "$1" 2>/dev/null | sed -n "s/^Randomness fingerprint: //p" >"$2/${1##*/}"' \
            sh {} "$temporary/fingerprints-$run"
    for input in "$temporary/inputs"/*; do
        name="${input##*/}"
        index="${name%-*}"
        fingerprint="$temporary/fingerprints-$run/$name"
        if [ ! -s "$fingerprint" ]; then
            echo "Missing fingerprint for ${inputs[index]}: input failed" >&2
            exit 1
        fi
        if ! cmp -s "$fingerprint" "$temporary/fingerprints-1/$index-0"; then
            echo "$target consumed randomness differently for ${inputs[index]} (run $run, copy ${name##*-})" >&2
            exit 1
        fi
    done
done

# Logging must not change what an input does: the randomness left after replaying the inputs is the same with and without it.
fingerprint() {
    "$replay_binary" "$target" --replay "$temporary/inputs" 2>/dev/null |
        sed -n 's/^Randomness fingerprint: //p'
}
quiet="$(unset RUST_LOG && fingerprint)"
logged="$(RUST_LOG=trace fingerprint)"
if [ -z "$quiet" ] || [ "$quiet" != "$logged" ]; then
    echo "$target consumed randomness differently with logging enabled ($quiet without, $logged with)" >&2
    exit 1
fi

replayed=("$temporary/inputs"/*-0)
echo "$target: ${#replayed[@]} of ${#inputs[@]} inputs match across two separate processes; $samples inputs also match across five processes each; logging leaves the runs unchanged."
