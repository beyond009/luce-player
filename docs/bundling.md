# Building our own FFmpeg and bundling it (for distribution)

## Status (2026-12-11)
- `scripts/build_deps.sh` built everything; output is in `deps/prefix/` (22 MB, 15 dylibs, not committed).
- Verified:
  - All libraries depend only on the system and each other.
  - Install names are `@rpath/…`.
  - minos 14.0.
  - FFmpeg licence is "LGPL version 2.1 or later".
  - libdav1d / HEVC / TrueHD / PGS decoders are present; the https protocol is available (SecureTransport).
- A standalone test linked against the new libraries rendered ASS identically to the Homebrew build.

## Versions / licences
| Library | Version | Licence |
|---|---|---|
| FFmpeg | 9.1 (demux + decode only; no encoders/muxers/filters/avdevice) | LGPL 2.1+ |
| dav1d | 1.5.5 | BSD-2 |
| libass | 0.17.5 (CoreText, no fontconfig) | ISC |
| FreeType / HarfBuzz / FriBidi | 2.15.0 / 15.2.0 / 1.0.18 | FTL / MIT / LGPL 2.1+ |
| libdovi | 3.4.0 (dovi_tool 2.3.4) | MIT |

LGPL requirements: dynamic linking (done); ship the licence text in the app's About/acknowledgements; say where the source can be found (this script plus the official tarballs).

## Wiring into the app (done 2026-12-11)
- `App/project.yml`:
  - Header and library paths point to `deps/prefix`.
  - `LD_RUNPATH_SEARCH_PATHS=@executable_path/../Frameworks`.
  - Build phase "Embed FFmpeg and other dynamic libraries" runs `scripts/embed_deps.sh`, which copies the libraries into `Contents/Frameworks` and signs them ad hoc.
- `App/build.sh` runs `scripts/build_deps.sh` automatically when `deps/prefix` is missing.
- Result:
  - The Release app is 25 MB.
  - otool shows no /opt/homebrew references; minos is 14.0.
  - At runtime, `DYLD_PRINT_LIBRARIES` shows no Homebrew library is loaded.
  - Regression tests pass: `testsuite/shots_v3/_sheet.jpg` plus `av1_sw.jpg`.

## Still to do before release
- Developer ID signing + hardened runtime + notarisation.
- Licence notices in the About/acknowledgements.
- ~~Intel build~~: decided not to (2026-12-11). The target users have Apple-silicon Macs with HDR screens, and with no Intel Mac to test on, the build would ship untested. If it is ever needed: nasm + an x86_64 build of the dependencies + lipo, about half a day.
