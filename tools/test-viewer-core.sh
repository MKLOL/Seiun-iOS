#!/usr/bin/env bash
# Runs the tests of Libraries/ViewerCore on this Mac, linked with the pinned shared core.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
source_dir="${HOSHI_CORE_SOURCE:-$root/Dependencies/SuiStudyCore}"
target_dir="$root/build/shared-core-host"
cargo build --lib --release --locked --offline --manifest-path "$source_dir/Cargo.toml" --target-dir "$target_dir"
exec swift test --package-path "$root/Libraries/ViewerCore" \
    -Xlinker "$target_dir/release/libhoshi_core.a" -Xlinker -lc++ "$@"
