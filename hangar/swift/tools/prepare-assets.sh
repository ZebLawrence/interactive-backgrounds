#!/bin/bash
# Makes the macOS app's copy of Hangar's assets in hangar/swift/assets-cache/ (git-ignored): every KTX2 the
# manifest lists transcoded to ASTC / EAC for Apple GPUs, and the three models re-packed as plain GLBs
# (see prepare-assets.mjs). build.sh runs this; it can be run on its own. A second run only checks dates.
# Needs node, and a network connection the first time only (for three.js's Basis Universal transcoder, shared
# with assets/sky/tools/prepare-macos.sh, its meshopt decoder, and the area lights' tables).
#
#   hangar/swift/tools/prepare-assets.sh [--force] [--jobs N]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=assets-cache
THREE=https://cdn.jsdelivr.net/npm/three@0.170.0/examples/jsm/libs
BASIS=../../assets/sky/build/basis
mkdir -p "$BASIS" "$OUT/.tools"
for f in basis_transcoder.js basis_transcoder.wasm; do
    [[ -f "$BASIS/$f" ]] || curl -sSfL -o "$BASIS/$f" "$THREE/basis/$f"
done
MESHOPT="$OUT/.tools/meshopt_decoder.mjs"
[[ -f "$MESHOPT" ]] || curl -sSfL -o "$MESHOPT" "$THREE/meshopt_decoder.module.js"
NODE=$(command -v node || echo /opt/homebrew/bin/node)
# The fluorescent strips are three.js RectAreaLights: their two 64 x 64 lookup tables, from three's own file.
LTC="$OUT/.tools/RectAreaLightTexturesLib.js"
[[ -f "$LTC" ]] || curl -sSfL -o "$LTC" "$THREE/../lights/RectAreaLightTexturesLib.js"
[[ -f "$OUT/ltc.bin" && "$OUT/ltc.bin" -nt tools/ltc-tables.mjs ]] || "$NODE" tools/ltc-tables.mjs "$LTC" "$OUT/ltc.bin"
"$NODE" tools/prepare-assets.mjs "$BASIS" "$MESHOPT" "$OUT" "$@"
