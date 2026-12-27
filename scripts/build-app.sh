#!/usr/bin/env bash
# Build the Rust core and the Flutter Linux app, then put the core library and
# the `dictate` command inside the app bundle.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
export PUB_HOSTED_URL="${PUB_HOSTED_URL:-https://pub.flutter-io.cn}"
cargo build --release --manifest-path "$root/Cargo.toml"
(cd "$root/app" && flutter build linux --release)

bundle="$root/app/build/linux/x64/release/bundle"
cp "$root/target/release/libdictation.so" "$bundle/"
cp "$root/target/release/dictate" "$bundle/"

echo "built: $bundle/system_dictation"
echo "run:   $bundle/system_dictation"
echo "tip:   set DICTATION_MODELS=$root/models to use the models of this folder"
