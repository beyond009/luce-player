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

# Supplied by Xcode itself, not by deps/: the Debug build's Luce.debug.dylib and the sanitizer runtimes
xcode_owned() { [[ $1 == *.debug.dylib || $1 == libclang_rt.* ]] }

typeset -A needed
queue=(${(f)"$(rpath_deps "$EXE")"})
while (( ${#queue} )); do
  name=${queue[1]}; shift queue
  [[ -n ${needed[$name]:-} ]] && continue
  if xcode_owned $name; then
    # Not copied, but a Debug build's code (and so its use of our libraries) lives in Luce.debug.dylib
    needed[$name]=xcode
    [[ -f ${EXE:h}/$name ]] && queue+=(${(f)"$(rpath_deps "${EXE:h}/$name")"})
    continue
  fi
  src=${file_for[$name]:-}
  if [[ -z $src ]]; then echo "error: $name is needed but not in $SRC" >&2; exit 1; fi
  needed[$name]=1
  for d in ${(f)"$(rpath_deps "$src")"}; do [[ $d != $name ]] && queue+=($d); done
done

for name in ${(k)needed}; do
  [[ ${needed[$name]} == xcode ]] && continue
  f=${file_for[$name]}
  if [[ ! -f $DST/$name || $f -nt $DST/$name ]]; then
    cp -f "$f" "$DST/$name"
    codesign -f -s "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$DST/$name" >/dev/null 2>&1 || codesign -f -s - "$DST/$name"
  fi
done
# Drop libraries left over from earlier builds that are no longer needed
for f in "$DST"/*.dylib(N); do
  [[ -n ${needed[${f:t}]:-} ]] || xcode_owned ${f:t} || rm -f "$f"
done
