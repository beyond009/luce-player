#!/bin/zsh
# Compile and run the headless tests (no Xcode project, no window). Usage: App/Tests/run.sh [--asan]
#   --asan           build with the address sanitizer: out-of-bounds reads and use-after-free stop the run with a report.
#   LUCE_TEST_BIN=dir  keep the test binaries in dir (CI runs them again on older macOS versions)
#                    For a longer fuzz run: LUCE_FUZZ_SCALE=20 LUCE_FUZZ_SEED=7 App/Tests/run.sh --asan
#   NameParserTests  library file-name parsing (pure Swift)
#   EngineTests      real engine code against FFmpeg (needs deps/prefix from scripts/build_deps.sh;
#                    cases needing media in testsuite/ are skipped when it is missing)
set -e
cd "${0:A:h}/.."
T=$(mktemp -d)
trap 'rm -rf $T' EXIT
OUT=${LUCE_TEST_BIN:-$T}
mkdir -p $OUT
# Built for the app's oldest supported macOS, so the binaries run there and unguarded newer APIs fail to compile
TARGET=(-target $(uname -m)-apple-macos14.0)
fail=0
SAN=()
if [[ ${1:-} == --asan ]]; then SAN=(-sanitize=address -g); export ASAN_OPTIONS=${ASAN_OPTIONS:-detect_leaks=0}; fi

mkdir $T/np && cp Tests/NameParserTests.swift $T/np/main.swift
swiftc -O $SAN $TARGET Luce/Library/NameParser.swift $T/np/main.swift -o $OUT/npt
$OUT/npt || fail=1

DEPS=../deps/prefix
if [[ -d $DEPS/lib ]]; then
  mkdir $T/eng && cp Tests/EngineTests.swift $T/eng/main.swift
  swiftc -O $SAN $TARGET -import-objc-header Luce/Support/Bridging-Header.h -I $DEPS/include -L $DEPS/lib \
    -lavformat -lavcodec -lavfilter -lavutil -lswresample -lswscale -ldovi -lass -Xlinker -rpath -Xlinker ${DEPS:A}/lib \
    Luce/Engine/*.swift Luce/Library/NameParser.swift Luce/UI/Prefs.swift Luce/UI/SubtitleStyle.swift \
    Luce/UI/SubtitleStore.swift Luce/UI/UpdateChecker.swift Luce/UI/ScrollGesture.swift Luce/UI/ScrubPreview.swift \
    Luce/UI/ControlBarLayout.swift Luce/Library/Thumbnailer.swift $T/eng/main.swift -o $OUT/engt
  $OUT/engt ../testsuite || fail=1
  defaults delete engt 2>/dev/null || true   # the subtitle-style checks write to the test binary's own defaults
else
  echo "skip EngineTests: build the dependencies first (scripts/build_deps.sh)"
fi
exit $fail
