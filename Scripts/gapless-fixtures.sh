#!/usr/bin/env bash
# Writes gapless track pairs for `aetherctl gapless` (AE#1288).
#
#   Scripts/gapless-fixtures.sh <out-dir>
#
# One continuous 441 Hz sine (44.1 kHz stereo, 12 s, one period is exactly 100 samples) is cut at
# sample 264637 into track 1 and track 2, so a gap shows up as silence and a lost or doubled sample
# as a jump in the sine's phase at the join. The cut is deliberately not a multiple of any codec's
# frame size (AAC 1024, MP3 1152, Opus 960 at 48 kHz), so every encoder pads the end of track 1.
#
# Each half is then encoded once per format. Needs ffmpeg (libmp3lame, libopus), lame, flac and
# afconvert (macOS). Output is generated audio and never goes into git.
set -euo pipefail

out=${1:?usage: Scripts/gapless-fixtures.sh <out-dir>}
mkdir -p "$out"
cut=264637
total=$((44100 * 12))

ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i "sine=frequency=441:sample_rate=44100:duration=12" \
    -af "volume=4,pan=stereo|c0=c0|c1=c0" -fflags +bitexact -c:a pcm_s16le "$out/whole.wav"
ffmpeg -hide_banner -loglevel error -y -i "$out/whole.wav" \
    -af "atrim=start_sample=0:end_sample=$cut" -fflags +bitexact -c:a pcm_s16le "$out/t1.wav"
ffmpeg -hide_banner -loglevel error -y -i "$out/whole.wav" \
    -af "atrim=start_sample=$cut:end_sample=$total,asetpts=PTS-STARTPTS" -fflags +bitexact -c:a pcm_s16le "$out/t2.wav"

for n in 1 2; do
    flac --silent --force -o "$out/flac-$n.flac" "$out/t$n.wav"
    afconvert -f m4af -d alac "$out/t$n.wav" "$out/alac-$n.m4a"
    afconvert -f m4af -d aac -b 256000 "$out/t$n.wav" "$out/aac-$n.m4a"
    lame --quiet -b 192 "$out/t$n.wav" "$out/mp3lame-$n.mp3"
    # -t leaves out the Xing/LAME frame, so the decoder has no delay or padding to trim.
    lame --quiet -t -b 192 "$out/t$n.wav" "$out/mp3plain-$n.mp3"
    ffmpeg -hide_banner -loglevel error -y -i "$out/t$n.wav" -c:a libopus -b:a 128k "$out/opus-$n.opus"
done

# The reference join: both halves decoded by ffmpeg and laid end to end. It shows the seam the
# format itself leaves (padding it cannot describe, a codec that needs a run-in), which a player
# cannot do better than. `aetherctl gapless --analyze ref-<format>.wav` reads it.
for pair in flac-%.flac alac-%.m4a aac-%.m4a mp3lame-%.mp3 mp3plain-%.mp3 opus-%.opus; do
    a="$out/${pair/\%/1}"
    b="$out/${pair/\%/2}"
    name=${pair%%-*}
    ffmpeg -hide_banner -loglevel error -y -i "$a" -i "$b" \
        -filter_complex "[0:a][1:a]concat=n=2:v=0:a=1" -fflags +bitexact -c:a pcm_f32le "$out/ref-$name.wav"
done

echo "wrote $(ls "$out" | wc -l | tr -d ' ') files to $out (cut at sample $cut)"
