#!/usr/bin/env bash
# Restricts the PCGUARD plugin to edge coverage before `cargo afl config --build --plugins`.
#
# AFL++ also instruments compares, selects and min/max that do not branch. LLVM
# hoists some of these onto values it is free to leave uninitialised (such as the
# field of an inactive enum variant), so their outcome differs between processes.
set -euo pipefail
source="${XDG_DATA_HOME:-$HOME/.local/share}/afl.rs/AFLplusplus/instrumentation/afl-llvm-common.cc"
skip='  if (I.getMetadata("afl.skip")) return false;'
grep -qxF "$skip" "$source" || {
    echo "Unexpected AFL++ source in $source" >&2
    exit 1
}
sed -i 's/^  if (I.getMetadata("afl.skip")) return false;$/  return false;/' "$source"
