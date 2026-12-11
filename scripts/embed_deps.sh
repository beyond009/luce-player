#!/bin/bash
# Xcode build phase: copy the dynamic libraries from deps/prefix/lib into Luce.app/Contents/Frameworks and sign them.
# Each library's install name is @rpath/<name>, so the copy is named after its install name (e.g. libavcodec.63.dylib).
set -euo pipefail
SRC="${SRCROOT:-$(dirname "$0")/../App}/../deps/prefix/lib"
DST="${TARGET_BUILD_DIR:?}/${FRAMEWORKS_FOLDER_PATH:?}"
if [ ! -d "$SRC" ]; then
  echo "error: $SRC not found; run scripts/build_deps.sh first" >&2
  exit 1
fi
mkdir -p "$DST"
for f in "$SRC"/*.dylib; do
  [ -L "$f" ] && continue
  name=$(basename "$(otool -D "$f" | tail -1)")
  if [ ! -f "$DST/$name" ] || [ "$f" -nt "$DST/$name" ]; then
    cp -f "$f" "$DST/$name"
    codesign -f -s "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$DST/$name" >/dev/null 2>&1 || codesign -f -s - "$DST/$name"
  fi
done
