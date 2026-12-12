#!/bin/zsh
# Xcode build phase: copy the dynamic libraries from deps/prefix/lib into Luce.app/Contents/Frameworks and sign them.
# Each library's install name is @rpath/<name>, so the copy is named after its install name (e.g. libavcodec.63.dylib).
# Only libraries the app actually loads are copied: the @rpath dependencies of the executable, followed through
# each library's own dependencies. Extras that deps/ builds anyway (HarfBuzz subset/raster/vector/gpu) stay out.
set -euo pipefail
SRC="${SRCROOT:-${0:A:h}/../App}/../deps/prefix/lib"
DST="${TARGET_BUILD_DIR:?}/${FRAMEWORKS_FOLDER_PATH:?}"
EXE="${TARGET_BUILD_DIR:?}/${EXECUTABLE_PATH:?}"
if [[ ! -d $SRC ]]; then
  echo "error: $SRC not found; run scripts/build_deps.sh first" >&2
  exit 1
fi
mkdir -p "$DST"

# Install name -> file in deps/prefix/lib
typeset -A file_for
for f in "$SRC"/*.dylib(N); do
  [[ -L $f ]] && continue
  file_for[${$(otool -D "$f" | tail -1):t}]=$f
done

rpath_deps() { otool -L "$1" | awk 'NR > 1 && $1 ~ /^@rpath\// { sub("@rpath/", "", $1); print $1 }' }

typeset -A needed
queue=(${(f)"$(rpath_deps "$EXE")"})
while (( ${#queue} )); do
  name=${queue[1]}; shift queue
  [[ -n ${needed[$name]:-} ]] && continue
  src=${file_for[$name]:-}
  if [[ -z $src ]]; then echo "error: $name is needed but not in $SRC" >&2; exit 1; fi
  needed[$name]=1
  for d in ${(f)"$(rpath_deps "$src")"}; do [[ $d != $name ]] && queue+=($d); done
done

for name in ${(k)needed}; do
  f=${file_for[$name]}
  if [[ ! -f $DST/$name || $f -nt $DST/$name ]]; then
    cp -f "$f" "$DST/$name"
    codesign -f -s "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$DST/$name" >/dev/null 2>&1 || codesign -f -s - "$DST/$name"
  fi
done
# Drop libraries left over from earlier builds that are no longer needed
for f in "$DST"/*.dylib(N); do
  [[ -n ${needed[${f:t}]:-} ]] || rm -f "$f"
done
