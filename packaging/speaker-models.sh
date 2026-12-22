#!/bin/bash
# Package fixed, verified Community-1 assets only. The app runs offline.
set -euo pipefail
manifest="$(cd "$(dirname "$0")" && pwd)/speaker-models.sha256"
revision=7eab74f3463c736418d0eb10296261ae581146c9
url="https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/$revision"
cache="${MANGO_MODEL_CACHE:-build/speaker-models}"
dest="$1"
mkdir -p "$cache" "$dest"
while read -r digest name; do
    mkdir -p "$cache/$(dirname "$name")" "$dest/$(dirname "$name")"
    if [[ ! -f "$cache/$name" ]]; then
        curl --fail --silent --show-error --location --retry 2 --proto '=https' \
            "$url/$name" -o "$cache/$name.part"
        echo "$digest  $name.part" | (cd "$cache" && shasum -a 256 -c -)
        mv "$cache/$name.part" "$cache/$name"
    fi
    cp "$cache/$name" "$dest/$name"
done < "$manifest"
(cd "$dest" && shasum -a 256 -c "$manifest")
