#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
preview_dir=$(mktemp -d)
trap 'rm -f "$preview_dir"/{index.html,snapshot.json,space.ttf,OFL.txt}; rmdir "$preview_dir"' EXIT
isar=$(python - <<'PY'
import json
from urllib.parse import urlparse, unquote
from pathlib import Path
packages = json.loads(Path('.dart_tool/package_config.json').read_text())['packages']
root = next(p['rootUri'] for p in packages if p['name'] == 'isar_community_flutter_libs')
print((Path('.dart_tool') / unquote(urlparse(root).path) / 'linux/libisar.so').resolve())
PY
)
dart --suppress-analytics --packages=.dart_tool/package_config.json tool/connect_preview/snapshot.dart \
  "${XDG_DATA_HOME:-$HOME/.local/share}/com.looper.player" "${LOOPER_PREFS:-$HOME/Documents/local_prefs}" "$isar" "$preview_dir/snapshot.json"
cp tool/connect_preview/index.html assets/fonts/space_grotesk/OFL.txt "$preview_dir"
cp assets/fonts/space_grotesk/SpaceGrotesk-Medium.ttf "$preview_dir/space.ttf"
python3 -m http.server "${PORT:-8765}" --bind 127.0.0.1 --directory "$preview_dir"
