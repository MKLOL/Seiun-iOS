#!/usr/bin/env bash
# Exports a translation template or checks a finished translation with the app's own import code.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
source_dir="${HOSHI_CORE_SOURCE:-$root/Dependencies/SuiStudyCore}"
target_dir="$root/build/shared-core-host"
cargo build --quiet --lib --release --locked --manifest-path "$source_dir/Cargo.toml" --target-dir "$target_dir"
exec swift run --quiet --package-path "$root/tools/subtitles/srt" --scratch-path "$root/build/seiun-srt" \
    -Xlinker "$target_dir/release/libhoshi_core.a" -Xlinker -lc++ seiun-srt "$@"
