#!/usr/bin/env bash
#
# ffmpeg_assemble.sh
#
# Creates dist/teaser-75s.mp4 from assets/ using ffmpeg.
#
# Expectations:
# - Place footage in assets/footage/ named exactly:
#   shot01_establish.mp4, shot02_stairs.mp4, shot03_quake.mp4,
#   shot04_fall.mp4, shot05_splash.mp4, shot06_title.png,
#   shot07_sage.mp4, shot08_fantasy.mp4, shot09_power.mp4,
#   shot10_battle.mp4, shot11_return.mp4
# - Place audio in assets/audio/:
#   vo.wav, music_full.wav
# - Place SFX (optional) in assets/audio/sfx/:
#   sfx_earthquake.wav, sfx_whoosh.wav, sfx_splash.wav, sfx_explosion.wav
# - Subtitles file (optional) at assets/subtitles/teaser-75s.srt
#
# High-level steps:
# 1. Normalizes each shot (framerate, resolution, duration)
# 2. Builds crossfade transitions (1s each) between shots using xfade
# 3. Mixes audio: original clip audio + music + voiceover + sfx (simple mixing)
# 4. Writes dist/teaser-75s.mp4
#
# NOTE: This script aims to be practical and readable rather than extremely optimised.
# Adjust volumes, crossfade duration, and other parameters below as needed.

set -euo pipefail

# ---- Config ----
TMPDIR="tmp_assemble"
DISTDIR="dist"
ASSETS_DIR="assets"
FOOTAGE_DIR="${ASSETS_DIR}/footage"
AUDIO_DIR="${ASSETS_DIR}/audio"
SFX_DIR="${AUDIO_DIR}/sfx"
SUBS_FILE="${ASSETS_DIR}/subtitles/teaser-75s.srt"

OUT_VIDEO="${DISTDIR}/teaser-75s.mp4"
CROSSFADE_DUR=1    # seconds
FPS=30
WIDTH=1920
HEIGHT=1080
CRF=18
PRESET="veryfast"

# Shots list and durations (seconds) — must match the SRT and assets you were given
SHOTS=(
  "shot01_establish.mp4"  # 5s
  "shot02_stairs.mp4"     # 7s
  "shot03_quake.mp4"      # 6s
  "shot04_fall.mp4"       # 9s
  "shot05_splash.mp4"     # 4s
  "shot06_title.png"      # 5s (title image turned into 5s video)
  "shot07_sage.mp4"       # 8s
  "shot08_fantasy.mp4"    # 8s
  "shot09_power.mp4"      # 10s
  "shot10_battle.mp4"     # 8s
  "shot11_return.mp4"     # 5s
)
DURS=(5 7 6 9 4 5 8 8 10 8 5)  # sum = 75

VO_FILE="${AUDIO_DIR}/vo.wav"
MUSIC_FILE="${AUDIO_DIR}/music_full.wav"

# Optional sfx map (start times in seconds relative to timeline start).
# If files missing they'll be skipped. Adjust times to taste.
declare -A SFX_MAP=(
  ["${SFX_DIR}/sfx_earthquake.wav"]=12   # when quake shot happens
  ["${SFX_DIR}/sfx_whoosh.wav"]=18
  ["${SFX_DIR}/sfx_splash.wav"]=27
  ["${SFX_DIR}/sfx_explosion.wav"]=62
)

# Volumes (simple linear multipliers)
MUSIC_VOL=0.6
VO_VOL=1.0
BASE_VOL=1.0   # original clip audio

# ---- End config ----

if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "ffmpeg not found. Install ffmpeg and try again."
  exit 1
fi

mkdir -p "${TMPDIR}"
mkdir -p "${DISTDIR}"

echo "Preparing and normalizing clips..."

# Preprocess each shot into tmp/clipNN.mp4 (uniform fps, size, duration).
IDX=0
CLIP_FILES=()
for i in "${!SHOTS[@]}"; do
  src="${FOOTAGE_DIR}/${SHOTS[$i]}"
dur="${DURS[$i]}"
out="${TMPDIR}/clip$(printf '%02d' $IDX).mp4"
  CLIP_FILES+=("$out")

  if [ ! -f "$src" ]; then
    echo "ERROR: missing asset: $src"
    exit 1
  fi

  # If PNG (title), make a still video of specified duration
  ext="
${src##*.}"
  if [[ "$ext" =~ ^(png|jpg|jpeg)$ ]]; then
    echo " - Converting image $src -> $out (${dur}s)"
    ffmpeg -y -loop 1 -i "$src" -t "$dur" -r $FPS \
      -vf "scale=${WIDTH}:${HEIGHT}:force_original_aspect_ratio=decrease,pad=${WIDTH}:${HEIGHT}:(ow-iw)/2:(oh-ih)/2,format=yuv420p" \
      -c:v libx264 -preset $PRESET -crf $CRF -pix_fmt yuv420p \
      -an "$out"
  else
    echo " - Normalizing video $src -> $out (${dur}s)"
    # Trim/extend to desired duration with -t, scale & pad to target
    ffmpeg -y -i "$src" -t "$dur" -r $FPS \
      -vf "scale=${WIDTH}:${HEIGHT}:force_original_aspect_ratio=decrease,pad=${WIDTH}:${HEIGHT}:(ow-iw)/2:(oh-ih)/2,format=yuv420p" \
      -c:v libx264 -preset $PRESET -crf $CRF -c:a aac -ar 48000 -ac 2 \
      -pix_fmt yuv420p "$out"
  fi

  IDX=$((IDX+1))
done

echo "Building xfade chain for video and acrossfade for audio..."

# Build filter_complex programmatically
FILTER_V=""
FILTER_A=""
LABEL_V_PRE="v"
LABEL_A_PRE="a"
# inputs for ffmpeg command (clips)
INPUT_ARGS=()
for f in "${CLIP_FILES[@]}"; do
  INPUT_ARGS+=("-i" "$f")
done

# Create per-input labels and setpts/asetpts
for idx in "${!CLIP_FILES[@]}"; do
  FILTER_V+="";
  FILTER_A+="";
done

# We'll generate a filter that:
# - sets pts for every video and audio stream
# - sequentially xfade videos with duration CROSSFADE_DUR and computed offset
# - sequentially acrossfade audios with d=CROSSFADE_DUR
#
# Labeling convention:
#  [v0],[a0] ... inputs
#  after first xfade result -> [vx1] and [ax1], then combine with next input [v2][a2] -> [vx2], etc.

# Build setpts/format for all video and audio inputs
VCNT=${#CLIP_FILES[@]}
for i in $(seq 0 $((VCNT-1))); do
  FILTER_V+="[${i}:v]setpts=PTS-STARTPTS,format=yuv420p,scale=${WIDTH}:${HEIGHT}[v${i}];"
  FILTER_A+="[${i}:a]asetpts=PTS-STARTPTS[a${i}];"
done

# Now generate chained xfade/acrossfade filters
# compute cumulative offsets:
offset=0
# first input is seeded
cur_v_label="v0"
cur_a_label="a0"
chain_index=1

for i in $(seq 1 $((VCNT-1))); do
  prev_dur="${DURS[$((i-1))]}"
  # offset for xfade between (i-1) and i is cumulative offset + prev_dur - CROSSFADE_DUR
  offset=$((offset + prev_dur - CROSSFADE_DUR))
  # generate xfade: [cur_v_label][v{i}]xfade=transition=fade:duration=CROSSFADE_DUR:offset=OFFSET[vx{chain_index}]
  FILTER_V+="[${cur_v_label}][v${i}]xfade=transition=fade:duration=${CROSSFADE_DUR}:offset=${offset}[vx${chain_index}];"
  # generate acrossfade: [cur_a_label][a{i}]acrossfade=d=CROSSFADE_DUR[ax{chain_index}];
  FILTER_A+="[${cur_a_label}][a${i}]acrossfade=d=${CROSSFADE_DUR}[ax${chain_index}];"
  # update labels
  cur_v_label="vx${chain_index}"
  cur_a_label="ax${chain_index}"
  chain_index=$((chain_index+1))
done

# final labels:
FINAL_V_LABEL="${cur_v_label}"
FINAL_A_LABEL="${cur_a_label}"

# Combine video and audio filter strings
FILTER_COMPLEX="${FILTER_V}${FILTER_A}"

# Build ffmpeg command with all normalized clip inputs, filter_complex to produce one video+audio output file (temp)
FINAL_TEMP_VIDEO="${TMPDIR}/final_video_temp.mp4"

# Prepare ffmpeg args
FFMPEG_CMD=(ffmpeg -y)
FFMPEG_CMD+=("${INPUT_ARGS[@]}")
FFMPEG_CMD+=("-filter_complex" "${FILTER_COMPLEX}")
FFMPEG_CMD+=("-map" "[${FINAL_V_LABEL}]" "-map" "[${FINAL_A_LABEL}]"
FFMPEG_CMD+=("-c:v" "libx264" "-preset" "$PRESET" "-crf" "$CRF" "-c:a" "aac" "-ar" "48000" "-ac" "2")
FFMPEG_CMD+=("$FINAL_TEMP_VIDEO")

echo "Running ffmpeg to build core video (this may take a while)..."
# Run the constructed ffmpeg command
"${FFMPEG_CMD[@]}"

echo "Core video assembled: ${FINAL_TEMP_VIDEO}"

# ---- Audio mixing: mix core audio with music + voice + SFX ----
echo "Mixing audio tracks (core audio + music + voice + sfx)..."

MIX_FILTER=""
MIX_INPUTS_ARGS=()
MAP_AUDIO_STREAMS=0

# Core audio is input 0 in the next ffmpeg run
MIX_INPUTS_ARGS+=("-i" "$FINAL_TEMP_VIDEO")
# map core audio as [base]
# Music
if [ -f "$MUSIC_FILE" ]; then
  MIX_INPUTS_ARGS+=("-i" "$MUSIC_FILE")
  MUSIC_INDEX=$((MAP_AUDIO_STREAMS+1))
else
  MUSIC_INDEX=""
fi

# Voice
if [ -f "$VO_FILE" ]; then
  MIX_INPUTS_ARGS+=("-i" "$VO_FILE")
  VO_INDEX=$((MAP_AUDIO_STREAMS+ ( [ -z "$MUSIC_INDEX" ] && echo 1 || echo 2 )))
fi

# Add SFX inputs that exist
SFX_PRESENT=()
for sfx in "${!SFX_MAP[@]}"; do
  if [ -f "$sfx" ]; then
    MIX_INPUTS_ARGS+=("-i" "$sfx")
    SFX_PRESENT+=("$sfx")
  fi
done

# Build filter_complex to align SFX with adelay and then amix everything
# We'll:
# - take [0:a] as base audio (from final_temp_video)
# - optionally scale music volume with volume filter
# - optionally scale vo volume
# - for each sfx, apply adelay (start ms) then pad/scale
# - finally amix all together

FC=""
INPUT_COUNT=0
# label base audio
FC+="[0:a]aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo[base];"
INPUT_COUNT=$((INPUT_COUNT+1))

next_input_index=1
if [ -f "$MUSIC_FILE" ]; then
  FC+="[${next_input_index}:a]adelay=0|0,volume=${MUSIC_VOL}[music];"
  next_input_index=$((next_input_index+1))
  INPUT_COUNT=$((INPUT_COUNT+1))
fi

if [ -f "$VO_FILE" ]; then
  # no delay: voice file must be prepared to match timeline
  FC+="[${next_input_index}:a]adelay=0|0,volume=${VO_VOL}[vo];"
  next_input_index=$((next_input_index+1))
  INPUT_COUNT=$((INPUT_COUNT+1))
fi

# SFX: for each present sfx, compute adelay from SFX_MAP
sfx_idx=0
for sfx_file in "${SFX_PRESENT[@]}"; do
  start_time=${SFX_MAP[$sfx_file]}
  # adelay expects ms for each channel: "delays|delays"
  delay_ms=$((start_time*1000))
  FC+="[${next_input_index}:a]adelay=${delay_ms}|${delay_ms},volume=1.0[sfx${sfx_idx}];"
  next_input_index=$((next_input_index+1))
  INPUT_COUNT=$((INPUT_COUNT+1))
sfx_idx=$((sfx_idx+1))
done

# Now build amix input labels list
AMIX_INPUT_LABELS="[base]"
if [ -f "$MUSIC_FILE" ]; then
  AMIX_INPUT_LABELS+="[music]"
fi
if [ -f "$VO_FILE" ]; then
  AMIX_INPUT_LABELS+="[vo]"
fi
for i in $(seq 0 $((sfx_idx-1))); do
  AMIX_INPUT_LABELS+="[sfx${i}]"
done

# total inputs to amix
TOT_AMIX_INPUTS=1
[ -f "$MUSIC_FILE" ] && TOT_AMIX_INPUTS=$((TOT_AMIX_INPUTS+1))
[ -f "$VO_FILE" ] && TOT_AMIX_INPUTS=$((TOT_AMIX_INPUTS+1))
TOT_AMIX_INPUTS=$((TOT_AMIX_INPUTS + sfx_idx))

# final amix filter
FC+="${AMIX_INPUT_LABELS}amix=inputs=${TOT_AMIX_INPUTS}:dropout_transition=2,volume=1.0[finala];"

# Build final ffmpeg call: inputs are FINAL_TEMP_VIDEO + optional music/vo/sfx
FFMIX_CMD=(ffmpeg -y)
FFMIX_CMD+=("${MIX_INPUTS_ARGS[@]}")
FFMIX_CMD+=("-filter_complex" "$FC")
# map video from first input (0:v) and audio from [finala]
FFMIX_CMD+=("-map" "0:v" "-map" "[finala]")
FFMIX_CMD+=("-c:v" "copy" "-c:a" "aac" "-b:a" "192k" "$OUT_VIDEO")

echo "Running final mix..."
"${FFMIX_CMD[@]}"

# If subtitles exist, hardburn them (optional). We'll create a burned-in version if SRT exists.
if [ -f "$SUBS_FILE" ]; then
  echo "Burning subtitles into final video (creating ${DISTDIR}/teaser-75s.subtitled.mp4)..."
  ffmpeg -y -i "$OUT_VIDEO" -vf "subtitles=${SUBS_FILE}:force_style='FontName=NotoSansDevanagari,Fontsize=36,PrimaryColour=&HFFFFFF&'" -c:a copy "${DISTDIR}/teaser-75s.subtitled.mp4"
  echo "Subtitled video: ${DISTDIR}/teaser-75s.subtitled.mp4"
fi

echo "Cleaning up tmp files..."
# keep tmp if you want debug
# rm -rf "${TMPDIR}"

echo "Done. Output: ${OUT_VIDEO}
