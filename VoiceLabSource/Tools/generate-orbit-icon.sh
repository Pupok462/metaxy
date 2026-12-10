#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
work="$(mktemp -d "${TMPDIR:-/tmp}/voicelab-orbit.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
swiftc -module-cache-path "$work/module-cache" Sources/OrbitMark.swift Tools/GenerateOrbitIcon.swift -o "$work/generate-icon"
"$work/generate-icon" "$work/blue.iconset" blue
"$work/generate-icon" "$work/black.iconset" black
# The ICNS container stores lossless PNG chunks, including Retina variants.
# Pack directly so builds also work in sandboxed macOS sessions where iconutil
# cannot access its helper. Every chunk uses the native icon size code.
python3 - "$work" <<'PY_ICNS'
from pathlib import Path
from struct import pack
import sys
work = Path(sys.argv[1])
entries = [(b'icp4', '16x16'), (b'icp5', '32x32'), (b'icp6', '32x32@2x'),
           (b'ic07', '128x128'), (b'ic08', '256x256'), (b'ic09', '512x512'),
           (b'ic10', '512x512@2x'), (b'ic11', '16x16@2x'), (b'ic12', '32x32@2x'),
           (b'ic13', '128x128@2x'), (b'ic14', '256x256@2x')]
for ink in ['blue', 'black']:
    source = work / f'{ink}.iconset'
    chunks = []
    for code, suffix in entries:
        png = (source / f'icon_{suffix}.png').read_bytes()
        assert png.startswith(b'\x89PNG\r\n\x1a\n')
        chunks.append(code + pack('>I', len(png)+8) + png)
    payload = b''.join(chunks)
    (work / f'{ink}.icns').write_bytes(b'icns' + pack('>I', len(payload)+8) + payload)

# Both identity colors derive from the same canonical vector.
vector = Path('Resources/Orbit.svg').read_text()
Path('Resources/Orbit-Blue.svg').write_text(vector.replace('fill="#17181c"', 'fill="#3d7adb"'))
PY_ICNS
cp "$work/blue.icns" Resources/Metaxy.icns
cp "$work/black.icns" Resources/Metaxy-Black.icns
if [[ $# -ge 1 ]]; then cp "$work/blue.iconset/icon_512x512@2x.png" "$1"; fi
if [[ $# -ge 2 ]]; then cp "$work/black.iconset/icon_512x512@2x.png" "$2"; fi
