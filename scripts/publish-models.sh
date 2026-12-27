#!/usr/bin/env bash
# Publish model files to the `models` branch on GitHub so the app can download them.
# Usage: scripts/publish-models.sh [models_dir]
set -euo pipefail

models_dir="${1:-$PWD/models}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git clone https://github.com/saleh-movahedi/android-dictation.git "$work/repo"
cd "$work/repo"

if git ls-remote --exit-code --heads origin models >/dev/null 2>&1; then
  git fetch origin models
  git checkout models
  git rm -rf . >/dev/null 2>&1 || true
else
  git checkout --orphan models
  git rm -rf . >/dev/null 2>&1 || true
fi

for f in "$models_dir"/*; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  gzip -kf "$f" -c > "$name.gz"
done

git add -A
git commit -m "Update TinyASR model packs" || true
git push -u origin models
echo "published"