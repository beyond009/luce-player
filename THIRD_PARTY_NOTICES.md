# Third-party software

Release builds of Luce bundle the libraries below as dynamic libraries in
`Luce.app/Contents/Frameworks`. They are built from the official source
tarballs by `scripts/build_deps.sh`, which records the exact versions, checksums
and configure flags. Anyone can rebuild them and replace the bundled copies.

| Library | Version | Licence | Source |
|---|---|---|---|
| FFmpeg (demux, decode and the bwdif deinterlacer, built without `--enable-gpl`) | 9.1 | LGPL 2.1 or later | https://ffmpeg.org |
| dav1d | 1.5.5 | BSD 2-Clause | https://code.videolan.org/videolan/dav1d |
| libass | 0.17.5 | ISC | https://github.com/libass/libass |
| FreeType | 2.15.0 | FreeType Licence (BSD-style) | https://freetype.org |
| HarfBuzz | 15.2.0 | MIT ("Old MIT") | https://github.com/harfbuzz/harfbuzz |
| FriBidi | 1.0.18 | LGPL 2.1 or later | https://github.com/fribidi/fribidi |
| libdovi (from dovi_tool) | 3.4.0 (dovi_tool 2.3.4) | MIT | https://github.com/quietvoid/dovi_tool |

## Services

Film and TV metadata and images come from TMDB.
This product uses the TMDB API but is not endorsed or certified by TMDB.

## Trademarks

Dolby, Dolby Vision and Dolby Atmos are trademarks of Dolby Laboratories.
Luce is not affiliated with or endorsed by Dolby Laboratories, Apple,
Jellyfin, Emby or TMDB. These names are used only to describe compatibility.
