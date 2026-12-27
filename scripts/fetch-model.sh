#!/usr/bin/env bash
# Download a tinyasr language pack and the shared models into ./models.
# Usage: scripts/fetch-model.sh [pack]   (default: fa for Persian)
set -euo pipefail

pack="${1:-fa}"
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/models"
base="https://raw.githubusercontent.com/saleh-movahedi/android-dictation/models"
mkdir -p "$dir"

fetch() {
    local name="$1"
    if [ -f "$dir/$name" ]; then
        echo "have $name"
        return
    fi
    echo "download $name"
    curl -fSL --retry 3 -o "$dir/$name.gz" "$base/$name.gz"
    gzip -t "$dir/$name.gz"
    gzip -dc "$dir/$name.gz" > "$dir/$name"
    rm -f "$dir/$name.gz"
}

fetch "$pack.tzf"
fetch silero_vad.onnx
fetch tinypar.tpar
fetch tinylid.bin

echo "models ready in $dir"
