#!/bin/zsh
# Generate the Xcode project and build the Release version. Output: App/build/Build/Products/Release/Luce.app
# Dependencies: brew install xcodegen meson cargo-c (to build FFmpeg etc.; built once and then reused)
set -e
cd "${0:A:h}"
[ -d ../deps/prefix/lib ] || ../scripts/build_deps.sh
# Fresh clone: the TMDB token file is git-ignored, so start from the empty example (TMDB then needs a user token in the app menu)
[ -f Luce/Support/TMDBKey.swift ] || cp Luce/Support/TMDBKey.example.swift.txt Luce/Support/TMDBKey.swift
xcodegen generate --quiet
xcodebuild -project Luce.xcodeproj -scheme Luce -configuration Release -derivedDataPath build build -quiet
echo "OK: $(pwd)/build/Build/Products/Release/Luce.app"
