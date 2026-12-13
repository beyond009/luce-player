#!/bin/zsh
# Format coverage test files -> testsuite/formats/ (4 s each, small).
# v_*: video codecs / containers / geometry (interlaced, anamorphic, rotated)
# a_*: audio codecs (with a small H.264 picture)   s_*: subtitle formats   o_*: audio-only files
set -u
cd "${0:A:h}/../testsuite"
mkdir -p formats; cd formats
FF=(ffmpeg -v error -y)
SRC=(-f lavfi -i "testsrc2=s=1280x720:r=25:d=4")            # moving test pattern with text
CIRCLE="drawbox=x=iw/2-200:y=ih/2-200:w=400:h=400:color=white@0.6:t=6"   # square: shows if the aspect is wrong
TONE=(-f lavfi -i "sine=f=440:d=4:sample_rate=48000")
mk() { echo "  $1"; "${FF[@]}" "${@:2}" "$1" || echo "  !! failed: $1"; }

echo "video codecs"
mk v_mpeg4.avi       $SRC $TONE -c:v mpeg4 -q:v 4 -c:a libmp3lame
mk v_divx3.avi       $SRC $TONE -c:v msmpeg4 -q:v 4 -c:a libmp3lame
mk v_vp8.webm        $SRC $TONE -c:v libvpx -b:v 2M -c:a libopus
mk v_mjpeg.avi       $SRC $TONE -c:v mjpeg -q:v 4 -c:a pcm_s16le
mk v_prores.mov      $SRC $TONE -c:v prores_ks -profile:v 2 -c:a pcm_s24le
mk v_dnxhr.mov       $SRC $TONE -c:v dnxhd -profile:v dnxhr_lb -pix_fmt yuv422p -c:a pcm_s16le
mk v_hevc422.mkv     $SRC $TONE -c:v libx265 -preset ultrafast -pix_fmt yuv422p10le -c:a aac
mk v_hevc444.mkv     $SRC $TONE -c:v libx265 -preset ultrafast -pix_fmt yuv444p -c:a aac
mk v_h264_444.mkv    $SRC $TONE -c:v libx264 -preset ultrafast -pix_fmt yuv444p -c:a aac
mk v_h264_422.mkv    $SRC $TONE -c:v libx264 -preset ultrafast -pix_fmt yuv422p -c:a aac
mk v_av1.mkv         $SRC $TONE -c:v libsvtav1 -preset 12 -c:a libopus
mk v_wmv2.wmv        $SRC $TONE -c:v wmv2 -b:v 3M -c:a wmav2
mk v_flv.flv         $SRC $TONE -c:v libx264 -preset ultrafast -c:a aac
mk v_mov.mov         $SRC $TONE -c:v libx264 -preset ultrafast -c:a aac
mk v_hevc.ts         $SRC $TONE -c:v libx265 -preset ultrafast -x265-params log-level=error -c:a ac3   # Annex-B HEVC, as in TS / M2TS rips
# Parameter sets only in-band (hev1 style; some WEB-DL releases): the MKV's hvcC is cut to its 23-byte header with no arrays,
# the rest of CodecPrivate becomes an EBML Void element so no element sizes change
mk v_hevc_inband.mkv  $SRC -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params log-level=error:repeat-headers=1
python3 - v_hevc_inband.mkv <<'PY' || echo "  !! failed: v_hevc_inband.mkv"
import sys
f = sys.argv[1]; b = bytearray(open(f, 'rb').read())
i = b.find(b'\x63\xa2')                          # CodecPrivate
n = b[i + 2]; assert n & 0x80 == 0 and n & 0x40   # 2-byte size
size = ((n & 0x3f) << 8) | b[i + 3]; d = i + 4
assert b[d] == 1 and size > 40                     # hvcC version 1
b[i + 2:i + 4] = bytes([0x40, 23])                 # CodecPrivate: 23 bytes, keeping the 2-byte size field
b[d + 22] = 0                                      # numOfArrays = 0
v = size - 23 - 3                                  # Void: ID + 2-byte size + data fills the rest
b[d + 23:d + 26] = bytes([0xec, 0x40 | (v >> 8), v & 0xff])
open(f, 'wb').write(b)
PY
mk v_mpeg1.mpg       -f lavfi -i "testsrc2=s=640x360:r=25:d=4" $TONE -c:v mpeg1video -b:v 3M -c:a mp2

echo "HDR signalling"
# HDR10 with the static metadata only in the bitstream (SEI / AV1 metadata OBU), as in many MKV files; 1080p
HD=(-f lavfi -i "testsrc2=s=1920x1080:r=24:d=2")
MD='G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1)'
X265="log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=$MD:max-cll=1000,400:hdr10=1"
mk h_hevc10_pq_sei.mkv  $HD -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params "$X265"
mk h_hevc10_pq_sei.ts   $HD -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params "$X265"
mk h_hevc12_pq.mkv      $HD -c:v libx265 -preset ultrafast -pix_fmt yuv420p12le -x265-params "$X265"
# PQ with the primaries and matrix left out
mk h_hevc10_pq_noprim.mkv $HD -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params "log-level=error:transfer=smpte2084"
mk h_av1_pq.mkv         $HD -c:v libsvtav1 -preset 11 -pix_fmt yuv420p10le \
   -svtav1-params "color-primaries=9:transfer-characteristics=16:matrix-coefficients=9:mastering-display=G(0.265,0.690)B(0.150,0.060)R(0.680,0.320)WP(0.3127,0.3290)L(1000,0.0001):content-light=1000,400"

echo "geometry"
# interlaced 1080i (TV recording): moving pattern, top field first
mk v_interlaced_h264.ts  -f lavfi -i "testsrc2=s=1920x1080:r=50:d=4" $TONE \
   -vf "tinterlace=interleave_top,setfield=tff" -c:v libx264 -preset ultrafast -flags +ildct+ilme -x264opts tff=1 -r 25 -c:a ac3
# DVD-like: MPEG-2 720x480 interlaced, 16:9 anamorphic (SAR 32:27) -> should display 853x480 with a square box
mk v_dvd_anamorphic.mpg  -f lavfi -i "testsrc2=s=854x480:r=60000/1001:d=4" $TONE \
   -vf "$CIRCLE,scale=720:480,setsar=32/27,tinterlace=interleave_top,setfield=tff" -c:v mpeg2video -b:v 6M -flags +ildct+ilme -field_order tt \
   -r 30000/1001 -aspect 16:9 -c:a ac3 -f dvd
# HDV-like: 1440x1080 with SAR 4:3 -> 1920x1080
mk v_anamorphic_h264.mkv -f lavfi -i "testsrc2=s=1920x1080:r=25:d=4" $TONE -vf "$CIRCLE,scale=1440:1080,setsar=4/3" -c:v libx264 -preset ultrafast -c:a aac
# phone video: landscape pixels, 90 degree display rotation -> should show portrait
mk v_tmp_land.mp4    $SRC $TONE -vf "$CIRCLE" -c:v libx264 -preset ultrafast -c:a aac
"${FF[@]}" -display_rotation 90 -i v_tmp_land.mp4 -c copy v_rotate90.mp4 && echo "  v_rotate90.mp4"; rm -f v_tmp_land.mp4

echo "audio codecs"
V=(-f lavfi -i "testsrc2=s=640x360:r=25:d=4")
S6=(-f lavfi -i "sine=f=440:d=4:sample_rate=48000" -af "pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0")
S8=(-f lavfi -i "sine=f=440:d=4:sample_rate=48000" -af "pan=7.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0|SL=c0|SR=c0")
VC=(-c:v libx264 -preset ultrafast)
mk a_truehd71.mkv  $V $S8 $VC -c:a truehd -strict -2
mk a_dts51.mkv     $V $S6 $VC -c:a dca -strict -2
mk a_flac51.mkv    $V $S6 $VC -c:a flac
mk a_opus51.mkv    $V $S6 $VC -c:a libopus
mk a_pcm24_71.mkv  $V $S8 $VC -c:a pcm_s24le
mk a_aac51.mp4     $V $S6 $VC -c:a aac
mk a_ac3_51.mkv    $V $S6 $VC -c:a ac3
mk a_eac3_51.mkv   $V $S6 $VC -c:a eac3
mk a_alac.mp4      $V $TONE $VC -c:a alac
mk a_mp3.mkv       $V $TONE $VC -c:a libmp3lame
mk a_mp2.ts        $V $TONE $VC -c:a mp2
mk a_mono.mkv      $V $TONE $VC -c:a aac -ac 1

echo "audio only"
mk o_music.mp3     $TONE -c:a libmp3lame
# Cover: make the JPEG first and then mux with -c copy (encoding with lavfi in one step leaves only 2 audio packets in the file)
"${FF[@]}" -f lavfi -i "testsrc2=s=500x500" -frames:v 1 cover.jpg
mk o_music_cover.mp3 -i o_music.mp3 -i cover.jpg -map 0 -map 1 -c copy -disposition:v attached_pic
rm -f cover.jpg
mk o_music.flac    $TONE -c:a flac

echo "subtitles"
cat > tmp.srt <<'EOF'
1
00:00:00,500 --> 00:00:02,000
第一句 SRT 字幕

2
00:00:02,000 --> 00:00:03,800
第二句 <i>斜体</i>
EOF
mk s_srt.mkv       $V -i tmp.srt $VC -c:s srt
mk s_webvtt.mkv    $V -i tmp.srt $VC -c:s webvtt
mk s_movtext.mp4   $V -i tmp.srt $VC -c:s mov_text
mk s_srt_in_ts.ts  $V -i tmp.srt $VC -c:s dvbsub 2>/dev/null; true
# two subtitle tracks (main + second subtitle): Chinese, then English with different timing
cat > tmp_en.srt <<'EOF2'
1
00:00:00,800 --> 00:00:02,500
First English line

2
00:00:02,500 --> 00:00:03,900
Second English line
EOF2
mk s_dual.mkv      $V -i tmp.srt -i tmp_en.srt -map 0:v -map 1 -map 2 $VC -c:s srt -metadata:s:s:0 language=chi -metadata:s:s:1 language=eng
rm -f tmp.srt tmp_en.srt
ls -la | awk '{print $5, $9}' | tail -n +2
