#!/bin/bash
# Build our own FFmpeg and dependencies for distributing the App (replacing the Homebrew libraries).
#
# Output: deps/prefix/{include,lib}. Dynamic libraries' install names are @rpath/libxxx.dylib,
# so they can go straight into Luce.app/Contents/Frameworks.
# Minimum system version: macOS 14 (Homebrew libraries require macOS 26).
#
# Licences (all can be dynamically linked into an app of any licence):
#   FFmpeg 9.1      LGPL 2.1+ (no --enable-gpl, no x264/x265 etc.; demuxing, decoding and the bwdif deinterlacer)
#   dav1d           BSD-2          libass   ISC
#   FreeType        FTL (BSD-style) HarfBuzz MIT     FriBidi  LGPL 2.1+
#   libdovi         MIT (patched: scripts/patches/dovi_tool-2.3.4.patch)
#
# Versions and checksums match Homebrew (2026-12). Set PROXY=http://host:port to download through a proxy.
# Usage: scripts/build_deps.sh            build all (already-built ones are skipped)
#        scripts/build_deps.sh ffmpeg     rebuild just one
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEPS="$ROOT/deps"; SRC="$DEPS/src"; BUILD="$DEPS/build"; PREFIX="$DEPS/prefix"
mkdir -p "$SRC" "$BUILD" "$PREFIX"
MIN=14.0
JOBS=$(sysctl -n hw.ncpu)
PROXY=${PROXY:-${HTTPS_PROXY:-}}   # optional, e.g. PROXY=http://127.0.0.1:7890

# Clean environment: keep Homebrew/anaconda libraries and pkg-config out of our build
export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
unset PKG_CONFIG_PATH CPATH LIBRARY_PATH C_INCLUDE_PATH
export MACOSX_DEPLOYMENT_TARGET=$MIN
export CFLAGS="-O2 -mmacosx-version-min=$MIN"
export CXXFLAGS="$CFLAGS"
export LDFLAGS="-mmacosx-version-min=$MIN -Wl,-headerpad_max_install_names"

# name version url sha256
PKGS=(
  "freetype 2.15.0 https://downloads.sourceforge.net/project/freetype/freetype2/2.15.0/freetype-2.15.0.tar.xz 93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5"
  "fribidi 1.0.18 https://github.com/fribidi/fribidi/releases/download/v1.0.18/fribidi-1.0.18.tar.xz 1de5e8073d035388b71d0b2d452b1da1f8caeea8a7702997b401fe1b6250727f"
  "harfbuzz 15.2.0 https://github.com/harfbuzz/harfbuzz/releases/download/15.2.0/harfbuzz-15.2.0.tar.xz e2ec49090744383cdbe7df808c1cedaafba06a97be8dc4211fe546ba585f12cb"
  "libass 0.17.5 https://github.com/libass/libass/releases/download/0.17.5/libass-0.17.5.tar.xz 2dca25c0e0c837ddf00b52011b3f82cac1e4ddd3ad018227806b0c2288864acc"
  "dav1d 1.5.5 https://code.videolan.org/videolan/dav1d/-/archive/1.5.5/dav1d-1.5.5.tar.bz2 afc5378daba30eafd11d7b4f0ec863270d7b175f38393a2e1e0ff76f3a45c8b9"
  "dovi_tool 2.3.4 https://github.com/quietvoid/dovi_tool/archive/refs/tags/2.3.4.tar.gz 15b5cb68b3598e51ca968316443c9fb9597b6230e9d692cb4e641d54505a97ec"
  "ffmpeg 9.1 https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz 1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433"
)

# Our fixes to a dependency, if any: scripts/patches/<name>-<version>.patch. Its checksum is part of the
# build directory and stamp names, so changing the patch unpacks and builds that dependency again.
patch_file() { echo "$ROOT/scripts/patches/$1-$2.patch"; }
patch_tag() { local f; f=$(patch_file "$1" "$2"); [ -f "$f" ] && echo "-p$(shasum -a 256 "$f" | cut -c1-8)" || true; }

fetch() {  # name version url sha -> unpacked source directory
  local name=$1 ver=$2 url=$3 sha=$4
  local file="$SRC/$(basename "$url")"
  [ "$name" = dovi_tool ] && file="$SRC/dovi_tool-$ver.tar.gz"
  if [ ! -f "$file" ]; then
    echo "  downloading $name $ver" >&2
    curl -fsSL ${PROXY:+-x "$PROXY"} -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  echo "$sha  $file" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $file" >&2; rm -f "$file"; exit 1; }
  local dir="$BUILD/$name-$ver$(patch_tag "$name" "$ver")"
  if [ ! -d "$dir" ]; then
    mkdir -p "$dir.tmp"
    tar -xf "$file" -C "$dir.tmp" --strip-components 1
    local fix; fix=$(patch_file "$name" "$ver")
    if [ -f "$fix" ]; then patch -s -d "$dir.tmp" -p1 < "$fix"; fi
    mv "$dir.tmp" "$dir"
  fi
  echo "$dir"
}

meson_build() {  # dir [options...]
  local dir=$1; shift
  meson setup "$dir/_build" "$dir" --prefix="$PREFIX" --libdir=lib --buildtype=release \
    --default-library=shared -Db_ndebug=true "$@" --wipe >/dev/null 2>&1 || \
  meson setup "$dir/_build" "$dir" --prefix="$PREFIX" --libdir=lib --buildtype=release \
    --default-library=shared -Db_ndebug=true "$@"
  ninja -C "$dir/_build" -j "$JOBS" >/dev/null
  ninja -C "$dir/_build" install >/dev/null
}

build_one() {
  local name=$1 ver=$2 url=$3 sha=$4
  local dir; dir=$(fetch "$@")
  echo "==> $name $ver"
  case $name in
    freetype)
      meson_build "$dir" -Dharfbuzz=disabled -Dpng=disabled -Dbrotli=disabled -Dbzip2=disabled \
        -Dzlib=internal -Dtests=disabled ;;
    fribidi)
      meson_build "$dir" -Ddocs=false -Dbin=false -Dtests=false ;;
    harfbuzz)
      meson_build "$dir" -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled -Dcairo=disabled \
        -Dicu=disabled -Dchafa=disabled -Dtests=disabled -Ddocs=disabled -Dutilities=disabled \
        -Dintrospection=disabled ;;
    libass)
      (cd "$dir" && ./configure --prefix="$PREFIX" --enable-shared --disable-static \
         --disable-fontconfig --enable-coretext --disable-libunibreak >/dev/null \
       && make -j "$JOBS" >/dev/null && make install >/dev/null) ;;
    dav1d)
      meson_build "$dir" -Denable_tools=false -Denable_tests=false -Denable_examples=false ;;
    dovi_tool)
      (cd "$dir/dolby_vision" && HTTPS_PROXY=${PROXY:-${HTTPS_PROXY:-}} cargo cinstall --release --locked \
         --prefix "$PREFIX" --libdir lib --library-type cdylib) ;;
    ffmpeg)
      # Demuxing + decoding only; no encoders or muxers. libavfilter with just the filters the player uses
      # (bwdif for deinterlacing, plus the graph's buffer/format plumbing; all LGPL). Network is on, TLS via the system
      local tls=""
      "$dir/configure" --help | grep -q securetransport && tls="--enable-securetransport"
      (cd "$dir" && ./configure --prefix="$PREFIX" --install-name-dir='@rpath' \
         --enable-shared --disable-static --disable-programs --disable-doc \
         --disable-encoders --disable-muxers --disable-avdevice \
         --disable-filters --enable-filter=buffer,buffersink,bwdif,format,scale,null \
         --disable-indevs --disable-outdevs --enable-network $tls \
         --enable-libdav1d --disable-debug \
         --extra-cflags="$CFLAGS" --extra-ldflags="$LDFLAGS" >/dev/null \
       && make -j "$JOBS" >/dev/null && make install >/dev/null) ;;
  esac
}

ONLY=${1:-}
for p in "${PKGS[@]}"; do
  set -- $p
  if [ -n "$ONLY" ] && [ "$1" != "$ONLY" ]; then continue; fi
  stamp="$BUILD/.done-$1-$2$(patch_tag "$1" "$2")"
  if [ -z "$ONLY" ] && [ -f "$stamp" ]; then echo "==> $1 $2 (already built)"; continue; fi
  build_one "$@"
  touch "$stamp"
done

# Normalise all dynamic library install names to @rpath/<file name>, and change dependencies on each other to match
echo "==> fixing install names"
cd "$PREFIX/lib"
for f in *.dylib; do
  [ -L "$f" ] && continue
  base=$(otool -D "$f" | tail -1); base=$(basename "$base")
  install_name_tool -id "@rpath/$base" "$f" 2>/dev/null
  otool -L "$f" | tail -n +2 | awk '{print $1}' | while read -r dep; do
    case $dep in "$PREFIX"/*|"$BUILD"/*) install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f" 2>/dev/null ;; esac
  done
  codesign -f -s - "$f" 2>/dev/null
done

echo "==> checks"
bad=0
for f in *.dylib; do
  [ -L "$f" ] && continue
  minos=$(otool -l "$f" | awk '/LC_BUILD_VERSION/{b=1} b&&/minos/{print $2; exit}')
  ext=$(otool -L "$f" | tail -n +2 | awk '{print $1}' | grep -v -e '^@rpath/' -e '^/usr/lib/' -e '^/System/' || true)
  printf "  %-28s minos %-5s %s\n" "$f" "$minos" "${ext:+external dependency: $ext}"
  [ -n "$ext" ] && bad=1
  [ "$minos" != "$MIN" ] && bad=1
done
[ $bad = 0 ] && echo "OK: all libraries depend only on the system and each other, minimum system $MIN" || { echo "check failed"; exit 1; }
