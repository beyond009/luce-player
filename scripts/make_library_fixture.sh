#!/bin/zsh
# Build a test library from the test clips: APFS clones (cp -c, no extra space) with realistic file names
# and the usual NAS folder layouts. Output: testsuite/library/{Movies,TV}
set -e
cd "${0:A:h}/../testsuite"
L=library
rm -rf $L
mk() { mkdir -p "$L/${2:h}"; cp -c "$1" "$L/$2"; }

# Movies
mk real/R-F4-DV5_jellyfin.mkv          "Movies/The.Matrix.1999.2160p.UHD.BluRay.x265.DV.HDR-GROUP.mkv"
mk real/R-F1-HDR10_jellyfin.mkv        "Movies/Blade.Runner.2049.2017.2160p.HDR10.mkv"
mk real/R-F5-DV81_jellyfin.mkv         "Movies/Interstellar (2014)/movie.mkv"
mk real/R-F6-DV84_jellyfin.mkv         "Movies/流浪地球2.The.Wandering.Earth.II.2023.2160p.WEB-DL.DV.mkv"
mk real/R-C4-AV1-HDR10_jellyfin.mkv    "Movies/Dune.Part.Two.2024.2160p.AV1.HDR10.mkv"
mk real/R-F3-HDR10plus_ff-lake.mkv     "Movies/Lake Test (2020) [HDR10+].mkv"
mk F0-SDR_color.mp4                    "Movies/Inception_2010_BluRay.mp4"
mk F2-HLG_color.mkv                    "Movies/让子弹飞 (2010).mkv"
mk F0-SDR_gray.mkv                     "Movies/The.Matrix.1999.2160p/Sample/sample-the.matrix.mkv"   # should be skipped

# TV series
mk F1-HDR10_color.mkv    "TV/Breaking Bad/Season 1/Breaking.Bad.S01E01.Pilot.1080p.mkv"
mk F1-HDR10_gray.mkv     "TV/Breaking Bad/Season 1/Breaking.Bad.S01E02.Cats.in.the.Bag.1080p.mkv"
mk F1-HDR10_shots.mkv    "TV/Breaking Bad/Season 1/Breaking.Bad.S01E03.1080p.mkv"
mk F1-HDR10_window.mkv   "TV/Breaking Bad/Season 2/Breaking.Bad.S02E01.1080p.mkv"
mk F0-SDR_color.mkv      "TV/漫长的季节/漫长的季节.第01集.4K.mkv"
mk F0-SDR_dark.mkv       "TV/漫长的季节/漫长的季节.第02集.4K.mkv"
mk F2-HLG_gray.mkv       "TV/Severance/Season 2/S02E01.mkv"
mk F2-HLG_shots.mkv      "TV/Severance/Season 2/S02E02.mkv" 2>/dev/null || mk F2-HLG_dark.mkv "TV/Severance/Season 2/S02E02.mkv"
mk F5-DV81_avsync.mkv    "TV/Anime/[SubsPlease] Frieren - 01 (1080p) [ABCD1234].mkv"
mk F1-HDR10_avsync.mkv   "TV/Anime/[SubsPlease] Frieren - 02 (1080p) [EF567890].mkv"

# Two versions of one film (Jellyfin / Emby show them as one item with two media sources)
mk real/R-F1-HDR10_jellyfin.mkv        "Movies/Arrival (2016)/Arrival (2016) - 2160p.mkv"
mk F0-SDR_color.mkv                    "Movies/Arrival (2016)/Arrival (2016) - 1080p.mkv"

# External subtitles next to a film (Jellyfin / Emby list them as external streams of the item)
printf '1\n00:00:00,500 --> 00:00:09,000\n外挂字幕测试 (服务器)\n\n' > "$L/Movies/Blade.Runner.2049.2017.2160p.HDR10.chi.srt"
printf '1\n00:00:00,500 --> 00:00:09,000\nExternal subtitle test (server)\n\n' > "$L/Movies/Blade.Runner.2049.2017.2160p.HDR10.eng.srt"

find $L -type f | sort
