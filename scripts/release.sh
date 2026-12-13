#!/bin/zsh
# Build and publish a release: scripts/release.sh <version> <notes.md> [--dry-run] [--final]
#
#  1. Checks: on main, clean tree, in sync with origin, tag not taken, the TMDB key file present.
#  2. Bumps MARKETING_VERSION / CURRENT_PROJECT_VERSION in App/project.yml if needed ("Luce <version>" commit, pushed).
#  3. Builds from a clean clone in /tmp/luce-release-<version> (deps/ is linked, the git-ignored TMDB key copied in),
#     so nothing uncommitted ends up in the release.
#  4. Checks the app: version, every @rpath library embedded, a short playback run from the mounted DMG.
#  5. DMG: Luce.app, an Applications link, LICENSE.txt, THIRD_PARTY_NOTICES.txt, "打不开？Can't open.txt"
#     (scripts/release/cant-open.txt). APFS, UDZO, verified.
#  6. gh release create v<version> (a pre-release unless --final, which also marks it Latest), with the DMG and the unchanged LGPL sources (FFmpeg, FriBidi).
#  7. Homebrew (with --final only): points Casks/luce.rb in beyond009/homebrew-tap at the new DMG (version and SHA-256), pushed.
# --dry-run changes nothing: the version bump is applied in the clone only, and nothing is committed or published.
#
# Release notes: bilingual, neutral technical wording (see earlier releases). Network: set PROXY=http://host:port
# if GitHub needs a proxy; it is passed to git and gh.
set -euo pipefail
cd "${0:A:h}/.."
ROOT=$PWD

VER=${1:?usage: scripts/release.sh <version> <notes.md> [--dry-run]}
NOTES=${2:?usage: scripts/release.sh <version> <notes.md> [--dry-run]}
DRY=0; FINAL=0
for a in ${@:3}; do case $a in --dry-run) DRY=1 ;; --final) FINAL=1 ;; *) print -u2 "error: unknown option $a"; exit 1 ;; esac; done
NOTES=${NOTES:A}
TAG=v$VER
REPO=beyond009/luce-player
TAP=beyond009/homebrew-tap
[[ -n ${PROXY:-} ]] && export HTTPS_PROXY=$PROXY https_proxy=$PROXY
step() { print -P "%B==> $*%b" }
die() { print -u2 "error: $*"; exit 1 }

# 1. Checks
[[ $VER =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || die "version must look like 0.1.5"
[[ -f $NOTES ]] || die "no notes file: $NOTES"
[[ $(git branch --show-current) == main ]] || die "not on main"
[[ -z $(git status --porcelain --untracked-files=no) ]] || die "uncommitted changes"
git fetch -q origin main
[[ $(git rev-parse HEAD) == $(git rev-parse origin/main) ]] || die "main and origin/main differ; pull or push first"
if (( ! DRY )); then
  git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG exists"
  gh release view $TAG --repo $REPO >/dev/null 2>&1 && die "release $TAG exists on GitHub"
fi
[[ -f App/Luce/Support/TMDBKey.swift ]] || die "App/Luce/Support/TMDBKey.swift missing (release builds include the TMDB key)"
[[ -d deps/prefix/lib ]] || die "deps/prefix missing: run scripts/build_deps.sh"
LGPL=( deps/src/ffmpeg-*.tar.xz(N) deps/src/fribidi-*.tar.xz(N) )
(( ${#LGPL} == 2 )) || die "expected one FFmpeg and one FriBidi source tarball in deps/src, found: ${LGPL[*]:-none}"

# 2. Version bump
CUR=$(awk -F'"' '/MARKETING_VERSION:/ {print $2}' App/project.yml)
BUILD=$(awk -F'"' '/CURRENT_PROJECT_VERSION:/ {print $2}' App/project.yml)
bump() { sed -i '' "s/MARKETING_VERSION: \"$CUR\"/MARKETING_VERSION: \"$VER\"/; s/CURRENT_PROJECT_VERSION: \"$BUILD\"/CURRENT_PROJECT_VERSION: \"$((BUILD + 1))\"/" $1 }
BUMP=0
if [[ $CUR != $VER ]]; then
  step "Version $CUR ($BUILD) → $VER ($((BUILD + 1)))"
  BUMP=1
  if (( ! DRY )); then
    bump App/project.yml
    git add App/project.yml
    git commit -q -m "Luce $VER"
    git push -q origin main
  fi
fi
SHA=$(git rev-parse HEAD)

# 3. Clean build
W=/tmp/luce-release-$VER
step "Clean clone at $SHA → $W"
rm -rf $W
git clone -q "$ROOT" $W
git -C $W checkout -q $SHA
ln -s "$ROOT/deps" $W/deps
(( DRY && BUMP )) && bump $W/App/project.yml
(( BUMP )) && BUILD=$((BUILD + 1))
cp App/Luce/Support/TMDBKey.swift $W/App/Luce/Support/
step "Building"
$W/App/build.sh
APP=$W/App/build/Build/Products/Release/Luce.app

# 4. App checks
step "Checking the app"
[[ $(defaults read $APP/Contents/Info CFBundleShortVersionString) == $VER ]] || die "built version differs"
[[ $(defaults read $APP/Contents/Info CFBundleVersion) == $BUILD ]] || die "built build number differs"
for f in $APP/Contents/MacOS/Luce $APP/Contents/Frameworks/*.dylib; do
  otool -L $f | awk 'NR > 1 && $1 ~ /^@rpath\// { sub("@rpath/", "", $1); print $1 }'
done | sort -u | while read -r lib; do
  [[ -f $APP/Contents/Frameworks/$lib ]] || die "$lib is linked but not embedded"
done
print "  version $VER ($BUILD), $(du -sh $APP | cut -f1 | tr -d " ") installed, $(ls $APP/Contents/Frameworks | wc -l | tr -d ' ') libraries"

# 5. DMG
step "DMG"
S=$W/staging
mkdir -p $S
cp -R $APP $S/
ln -s /Applications $S/Applications
cp LICENSE $S/LICENSE.txt
cp THIRD_PARTY_NOTICES.md $S/THIRD_PARTY_NOTICES.txt
sed "s/@VERSION@/$VER/g" scripts/release/cant-open.txt > "$S/打不开？Can't open.txt"
DMG=$W/Luce-$VER.dmg
hdiutil create -quiet -volname "Luce $VER" -srcfolder $S -fs APFS -format UDZO $DMG
hdiutil verify -quiet $DMG
print "  $DMG ($(du -h $DMG | cut -f1 | tr -d " "))"

# Smoke test from the mounted DMG: a short Dolby Vision 8.1 clip must open on the hardware path
CLIP=$ROOT/testsuite/F5-DV81_color.mkv
if [[ -f $CLIP ]]; then
  step "Smoke test"
  MNT=$(hdiutil attach -nobrowse -readonly $DMG | tail -1 | cut -f3)
  OUT=$("$MNT/Luce.app/Contents/MacOS/Luce" --info --seconds 5 $CLIP 2>&1 || true)
  hdiutil detach -quiet "$MNT"
  print -r -- "$OUT" | grep -E "Video|HDR |Dolby|Decode" | sed 's/^/  /'
  print -r -- "$OUT" | grep -q "P8.1" || die "smoke test: Dolby Vision 8.1 not detected"
else
  print "  skipped: $CLIP missing (scripts/gen_testsuite.py)"
fi

# 6. Publish
if (( DRY )); then
  step "dry run: not published. DMG: $DMG"
  exit 0
fi
step "Publishing $TAG"
KIND=(--prerelease); (( FINAL )) && KIND=(--latest)
gh release create $TAG --repo $REPO --target $SHA $KIND --title "Luce $VER" --notes-file $NOTES $DMG ${LGPL[@]}
gh release view $TAG --repo $REPO --json url,assets -q '.url, (.assets[] | "  " + .name + " " + (.size|tostring))'
git fetch -q --tags origin

# 7. Homebrew tap: regular releases only (brew install should not hand out a pre-release)
if (( FINAL )); then
  step "Homebrew tap"
  SUM=$(shasum -a 256 $DMG | cut -d' ' -f1)
  git clone -q https://github.com/$TAP.git $W/tap
  CASK=$W/tap/Casks/luce.rb
  sed -i '' -E "s/^  version \".*\"/  version \"$VER\"/; s/^  sha256 \".*\"/  sha256 \"$SUM\"/" $CASK
  grep -q "version \"$VER\"" $CASK && grep -q "sha256 \"$SUM\"" $CASK || die "could not update $CASK"
  git -C $W/tap commit -q -am "luce $VER"
  git -C $W/tap push -q origin main
  print "  $TAP: luce $VER ($SUM)"
else
  print "  Homebrew tap left alone (pre-release; --final updates it)"
fi
