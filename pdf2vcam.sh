#!/usr/bin/env bash
# pdf2vcam.sh - Stream one or more PDF or image (PNG/JPG) files to Linux virtual camera(s) using v4l2loopback + ffmpeg.
#
# Usage: pdf2vcam.sh [options] <input_file> [input_file ...]
#   Supported inputs: .pdf, .png, .jpg, .jpeg
#   Options:
#     -d, --device-start NUM   Starting video device number (default: 10)
#     -r, --resolution WxH     Output resolution (default: 1280x720)
#     -f, --fps N              Output frame rate (default: 30)
#     -m, --mode MODE          "first", "perpage", or "slideshow" (default: first)
#     --slide-seconds SEC      Seconds per frame in slideshow mode (default: 5)
#     -p, --pages SPEC         PDF page selection, e.g. "2" or "1-3,5" (default: all)
#     --rotate DEG             Rotate clockwise: 0, 90, 180, or 270 (default: 0)
#     --hflip                  Horizontally mirror the output video
#     --dpi N                  PDF rasterization DPI (default: 150)
#     --bg COLOR               Letterbox/pillarbox padding color (default: white)
#     --pix-fmt FORMAT         Output pixel format for v4l2 (default: yuv420p)
#     --label NAME             Virtual camera card label (default: pdf2vcam)
#     -h, --help               Show this help message
#
# The script loads v4l2loopback (if needed) with enough /dev/videoX devices,
# renders PDF pages via pdftoppm (or reads PNG/JPG images directly), preserves
# aspect ratio with padding, and streams as yuv420p via ffmpeg until interrupted.

set -euo pipefail

# Defaults
DEVICE_START=10
RESOLUTION="1280x720"
FPS=30
MODE="first"
SLIDE_SECONDS="5"
PAGE_SPEC=""
ROTATE=0
HFLIP=0
DPI=150
BG_COLOR="white"
PIX_FMT="yuv420p"
CARD_LABEL="pdf2vcam"
DEV_PREFIX="${VIRTCAM_DEV_PREFIX:-/dev/video}"
INPUT_FILES=()

TMPDIR=""
FFMPEG_PIDS=()

print_help() {
  sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'
}

cleanup() {
  local pid
  for pid in "${FFMPEG_PIDS[@]:-}"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  for pid in "${FFMPEG_PIDS[@]:-}"; do
    if [[ -n "$pid" ]]; then
      wait "$pid" 2>/dev/null || true
    fi
  done
  if [[ -n "${TMPDIR:-}" && -d "$TMPDIR" ]]; then
    rm -rf "$TMPDIR"
  fi
}

trap cleanup EXIT INT TERM

# Parse arguments
while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--device-start) DEVICE_START="${2:?Missing value for $1}"; shift 2 ;;
    -r|--resolution)   RESOLUTION="${2:?Missing value for $1}"; shift 2 ;;
    -f|--fps)          FPS="${2:?Missing value for $1}"; shift 2 ;;
    -m|--mode)         MODE="${2:?Missing value for $1}"; shift 2 ;;
    --slide-seconds)   SLIDE_SECONDS="${2:?Missing value for $1}"; shift 2 ;;
    -p|--pages)        PAGE_SPEC="${2:?Missing value for $1}"; shift 2 ;;
    --rotate)          ROTATE="${2:?Missing value for $1}"; shift 2 ;;
    --hflip)           HFLIP=1; shift ;;
    --dpi)             DPI="${2:?Missing value for $1}"; shift 2 ;;
    --bg)              BG_COLOR="${2:?Missing value for $1}"; shift 2 ;;
    --pix-fmt)         PIX_FMT="${2:?Missing value for $1}"; shift 2 ;;
    --label)           CARD_LABEL="${2:?Missing value for $1}"; shift 2 ;;
    -h|--help)         print_help; exit 0 ;;
    --)                shift; INPUT_FILES+=("$@"); break ;;
    -*)
      echo "Error: Unknown option: $1" >&2
      print_help >&2
      exit 1
      ;;
    *)
      INPUT_FILES+=("$1")
      shift
      ;;
  esac
done

# Validate positional input arguments
if (( ${#INPUT_FILES[@]} == 0 )); then
  echo "Error: At least one input file is required" >&2
  print_help >&2
  exit 1
fi

if [[ ! "$RESOLUTION" =~ ^([0-9]+)x([0-9]+)$ ]]; then
  echo "Error: Invalid resolution '$RESOLUTION' (expected WxH, e.g. 1280x720)" >&2
  exit 1
fi
WIDTH="${BASH_REMATCH[1]}"
HEIGHT="${BASH_REMATCH[2]}"

if [[ "$MODE" != "first" && "$MODE" != "perpage" && "$MODE" != "slideshow" ]]; then
  echo "Error: Invalid mode '$MODE' (expected 'first', 'perpage', or 'slideshow')" >&2
  exit 1
fi

if [[ ! "$DEVICE_START" =~ ^[0-9]+$ || ! "$FPS" =~ ^[0-9]+$ || ! "$DPI" =~ ^[0-9]+$ ]]; then
  echo "Error: --device-start, --fps, and --dpi must be positive integers" >&2
  exit 1
fi

if [[ ! "$SLIDE_SECONDS" =~ ^[0-9]+([.][0-9]+)?$ ]] || [[ "$SLIDE_SECONDS" =~ ^0+([.]0+)?$ ]]; then
  echo "Error: Invalid --slide-seconds '$SLIDE_SECONDS' (expected a positive number, e.g. 5 or 2.5)" >&2
  exit 1
fi

if [[ "$ROTATE" != "0" && "$ROTATE" != "90" && "$ROTATE" != "180" && "$ROTATE" != "270" ]]; then
  echo "Error: Invalid --rotate '$ROTATE' (expected 0, 90, 180, or 270)" >&2
  exit 1
fi

# Validate and parse --pages spec (e.g. "2" or "1-3,5,8-10")
PAGE_RANGES=()
if [[ -n "$PAGE_SPEC" ]]; then
  if [[ ! "$PAGE_SPEC" =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]]; then
    echo "Error: Invalid --pages spec '$PAGE_SPEC' (expected e.g. '2' or '1-3,5')" >&2
    exit 1
  fi
  IFS=',' read -r -a raw_ranges <<< "$PAGE_SPEC"
  for token in "${raw_ranges[@]}"; do
    if [[ "$token" == *-* ]]; then
      r_start="${token%-*}"
      r_end="${token#*-}"
    else
      r_start="$token"
      r_end="$token"
    fi
    if (( r_start < 1 || r_end < r_start )); then
      echo "Error: Invalid page range '$token' in --pages '$PAGE_SPEC'" >&2
      exit 1
    fi
    PAGE_RANGES+=("${r_start}:${r_end}")
  done
fi

# Validate every input file and detect whether pdftoppm is required
NEEDS_PDFTOPPM=0
INPUT_TYPES=()
for input_file in "${INPUT_FILES[@]}"; do
  if [[ -z "$input_file" || ! -f "$input_file" ]]; then
    echo "Error: File not found: '$input_file'" >&2
    exit 1
  fi

  ext="${input_file##*.}"
  ext="${ext,,}"
  case "$ext" in
    pdf)
      INPUT_TYPES+=("pdf")
      NEEDS_PDFTOPPM=1
      ;;
    png|jpg|jpeg)
      INPUT_TYPES+=("image")
      ;;
    *)
      echo "Error: Unsupported file extension '.$ext' for '$input_file' (supported: .pdf, .png, .jpg, .jpeg)" >&2
      exit 1
      ;;
  esac
done

# Check required commands
if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "Error: Required command 'ffmpeg' not found in PATH" >&2
  exit 1
fi

if (( NEEDS_PDFTOPPM == 1 )) && ! command -v pdftoppm >/dev/null 2>&1; then
  echo "Error: Required command 'pdftoppm' not found in PATH (needed for PDF inputs)" >&2
  exit 1
fi

run_privileged() {
  if (( EUID == 0 )); then
    "$@"
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    sudo -n "$@"
  elif [[ -t 0 ]] && command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    echo "Error: Cannot load v4l2loopback without interactive sudo." >&2
    echo "Pre-load the module at boot via /etc/modules-load.d/v4l2loopback.conf and /etc/modprobe.d/v4l2loopback.conf, or run interactively with sudo." >&2
    exit 1
  fi
}

# Ensure v4l2loopback is loaded with the exact target /dev/videoX devices
load_v4l2loopback() {
  local needed=$1
  local last_dev=$((DEVICE_START + needed - 1))
  local video_nrs
  video_nrs=$(seq -s, "$DEVICE_START" "$last_dev")

  local all_present=1
  local dev
  for dev in $(seq "$DEVICE_START" "$last_dev"); do
    if [[ ! -e "${DEV_PREFIX}${dev}" ]]; then
      all_present=0
      break
    fi
  done

  if lsmod | grep -q '^v4l2loopback\b' && (( all_present == 1 )); then
    for dev in $(seq "$DEVICE_START" "$last_dev"); do
      if [[ ! -w "${DEV_PREFIX}${dev}" ]]; then
        echo "Error: /dev/video${dev} exists but is not writable by '$USER' (add your user to the 'video' group)." >&2
        exit 1
      fi
    done
    return 0
  fi

  if lsmod | grep -q '^v4l2loopback\b'; then
    run_privileged modprobe -r v4l2loopback || run_privileged rmmod v4l2loopback || true
  fi

  run_privileged modprobe v4l2loopback \
    devices="$needed" \
    video_nr="$video_nrs" \
    card_label="$CARD_LABEL" \
    exclusive_caps=1
}

build_vf() {
  local filters=()
  case "$ROTATE" in
    90)  filters+=("transpose=1") ;;
    180) filters+=("transpose=1" "transpose=1") ;;
    270) filters+=("transpose=2") ;;
  esac
  if (( HFLIP == 1 )); then
    filters+=("hflip")
  fi
  filters+=("scale=${WIDTH}:${HEIGHT}:force_original_aspect_ratio=decrease")
  filters+=("pad=${WIDTH}:${HEIGHT}:(ow-iw)/2:(oh-ih)/2:color=${BG_COLOR}")

  local IFS=','
  echo "${filters[*]}"
}

stream_image() {
  local img_path=$1
  local dev_num=$2
  local vf
  vf=$(build_vf)

  ffmpeg -hide_banner -loglevel warning \
    -re -loop 1 -framerate "$FPS" -f image2 -i "$img_path" \
    -vf "$vf" -r "$FPS" -pix_fmt "$PIX_FMT" -f v4l2 "${DEV_PREFIX}${dev_num}"
}

stream_slideshow() {
  local dev_num=$1
  shift
  local frames=("$@")
  local concat_file="${TMPDIR}/slideshow.ffconcat"
  local vf
  vf=$(build_vf)

  : > "$concat_file"
  local frame escaped abs_frame
  for frame in "${frames[@]}"; do
    abs_frame=$(readlink -f "$frame")
    escaped="${abs_frame//\'/\'\\\'\'}"
    printf "file '%s'\nduration %s\n" "$escaped" "$SLIDE_SECONDS" >> "$concat_file"
  done
  # Repeat final frame so ffmpeg concat demuxer honors its duration
  abs_frame=$(readlink -f "${frames[-1]}")
  escaped="${abs_frame//\'/\'\\\'\'}"
  printf "file '%s'\n" "$escaped" >> "$concat_file"

  ffmpeg -hide_banner -loglevel warning \
    -re -stream_loop -1 -f concat -safe 0 -i "$concat_file" \
    -vf "$vf" -r "$FPS" -pix_fmt "$PIX_FMT" -f v4l2 "${DEV_PREFIX}${dev_num}"
}

# Build ordered frame list across all input files
PAGES=()
if (( NEEDS_PDFTOPPM == 1 )) || [[ "$MODE" == "slideshow" ]]; then
  TMPDIR=$(mktemp -d)
fi

for idx in "${!INPUT_FILES[@]}"; do
  input_file="${INPUT_FILES[$idx]}"
  input_type="${INPUT_TYPES[$idx]}"

  if [[ "$input_type" == "image" ]]; then
    PAGES+=("$input_file")
  else
    out_dir="${TMPDIR}/input_${idx}"
    mkdir -p "$out_dir"
    if (( ${#PAGE_RANGES[@]} == 0 )); then
      pdftoppm -png -r "$DPI" "$input_file" "${out_dir}/page"
      mapfile -t rendered < <(find "$out_dir" -maxdepth 1 -type f -name 'page-*.png' | sort -V)
      if (( ${#rendered[@]} == 0 )); then
        echo "Error: pdftoppm produced no pages from '$input_file'" >&2
        exit 1
      fi
      PAGES+=("${rendered[@]}")
    else
      range_idx=0
      for range_pair in "${PAGE_RANGES[@]}"; do
        r_start="${range_pair%:*}"
        r_end="${range_pair#*:}"
        range_dir="${out_dir}/range_${range_idx}"
        mkdir -p "$range_dir"
        pdftoppm -png -r "$DPI" -f "$r_start" -l "$r_end" "$input_file" "${range_dir}/page"
        mapfile -t rendered < <(find "$range_dir" -maxdepth 1 -type f -name 'page-*.png' | sort -V)
        if (( ${#rendered[@]} == 0 )); then
          echo "Error: Page range ${r_start}-${r_end} produced no pages from '$input_file'" >&2
          exit 1
        fi
        PAGES+=("${rendered[@]}")
        range_idx=$((range_idx + 1))
      done
    fi
  fi
done

PAGE_COUNT=${#PAGES[@]}
if (( PAGE_COUNT == 0 )); then
  echo "Error: No renderable frames found across input files" >&2
  exit 1
fi

if [[ "$MODE" == "slideshow" ]]; then
  load_v4l2loopback 1
  echo "Streaming slideshow of $PAGE_COUNT frame(s) (${SLIDE_SECONDS}s/frame) to ${DEV_PREFIX}${DEVICE_START} (${RESOLUTION} @ ${FPS}fps, ${PIX_FMT}). Press Ctrl+C to stop."
  stream_slideshow "$DEVICE_START" "${PAGES[@]}" &
  FFMPEG_PIDS+=($!)
  wait "${FFMPEG_PIDS[0]}"
elif [[ "$MODE" == "first" || "$PAGE_COUNT" -eq 1 ]]; then
  load_v4l2loopback 1
  if (( PAGE_COUNT > 1 )); then
    echo "Streaming frame 1 of $PAGE_COUNT (${PAGES[0]}) to ${DEV_PREFIX}${DEVICE_START} (${RESOLUTION} @ ${FPS}fps, ${PIX_FMT}). Use --mode perpage or --mode slideshow for all $PAGE_COUNT frames. Press Ctrl+C to stop."
  else
    echo "Streaming ${PAGES[0]} to ${DEV_PREFIX}${DEVICE_START} (${RESOLUTION} @ ${FPS}fps, ${PIX_FMT}). Press Ctrl+C to stop."
  fi
  stream_image "${PAGES[0]}" "$DEVICE_START" &
  FFMPEG_PIDS+=($!)
  wait "${FFMPEG_PIDS[0]}"
else
  load_v4l2loopback "$PAGE_COUNT"
  echo "Streaming $PAGE_COUNT frames from ${#INPUT_FILES[@]} input(s) to ${DEV_PREFIX}${DEVICE_START}..$((DEVICE_START + PAGE_COUNT - 1)) (${RESOLUTION} @ ${FPS}fps, ${PIX_FMT}). Press Ctrl+C to stop."
  for idx in "${!PAGES[@]}"; do
    DEV=$((DEVICE_START + idx))
    stream_image "${PAGES[$idx]}" "$DEV" &
    FFMPEG_PIDS+=($!)
  done
  wait
fi
