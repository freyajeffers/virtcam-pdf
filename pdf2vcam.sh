#!/usr/bin/env bash
# pdf2vcam.sh - Stream a PDF file to a Linux virtual camera using v4l2loopback + ffmpeg.
#
# Usage: pdf2vcam.sh [options] <pdf_file>
#   Options:
#     -d, --device-start NUM   Starting video device number (default: 10)
#     -r, --resolution WxH     Output resolution (default: 1280x720)
#     -f, --fps N              Output frame rate (default: 30)
#     -m, --mode MODE          "first" (static first page) or "perpage" (one device per page)
#     --dpi N                  PDF rasterization DPI (default: 150)
#     --bg COLOR               Letterbox/pillarbox padding color (default: white)
#     --pix-fmt FORMAT         Output pixel format for v4l2 (default: yuv420p)
#     --label NAME             Virtual camera card label (default: pdf2vcam)
#     -h, --help               Show this help message
#
# The script loads v4l2loopback (if needed) with enough /dev/videoX devices,
# renders the PDF pages to PNGs via pdftoppm, preserves aspect ratio with
# padding, and streams each page as yuv420p via ffmpeg until interrupted.

set -euo pipefail

# Defaults
DEVICE_START=10
RESOLUTION="1280x720"
FPS=30
MODE="first"
DPI=150
BG_COLOR="white"
PIX_FMT="yuv420p"
CARD_LABEL="pdf2vcam"
POSITIONAL_ARGS=()

TMPDIR=""
FFMPEG_PIDS=()

print_help() {
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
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
    --dpi)             DPI="${2:?Missing value for $1}"; shift 2 ;;
    --bg)              BG_COLOR="${2:?Missing value for $1}"; shift 2 ;;
    --pix-fmt)         PIX_FMT="${2:?Missing value for $1}"; shift 2 ;;
    --label)           CARD_LABEL="${2:?Missing value for $1}"; shift 2 ;;
    -h|--help)         print_help; exit 0 ;;
    --)                shift; POSITIONAL_ARGS+=("$@"); break ;;
    -*)
      echo "Error: Unknown option: $1" >&2
      print_help >&2
      exit 1
      ;;
    *)
      POSITIONAL_ARGS+=("$1")
      shift
      ;;
  esac
done

# Validate positional PDF argument
if (( ${#POSITIONAL_ARGS[@]} == 0 )); then
  echo "Error: PDF file argument missing" >&2
  print_help >&2
  exit 1
elif (( ${#POSITIONAL_ARGS[@]} > 1 )); then
  echo "Error: Expected 1 PDF file, got ${#POSITIONAL_ARGS[@]}: ${POSITIONAL_ARGS[*]}" >&2
  exit 1
fi
PDF="${POSITIONAL_ARGS[0]}"

if [[ ! -f "$PDF" ]]; then
  echo "Error: File not found: $PDF" >&2
  exit 1
fi

if [[ ! "$RESOLUTION" =~ ^([0-9]+)x([0-9]+)$ ]]; then
  echo "Error: Invalid resolution '$RESOLUTION' (expected WxH, e.g. 1280x720)" >&2
  exit 1
fi
WIDTH="${BASH_REMATCH[1]}"
HEIGHT="${BASH_REMATCH[2]}"

if [[ "$MODE" != "first" && "$MODE" != "perpage" ]]; then
  echo "Error: Invalid mode '$MODE' (expected 'first' or 'perpage')" >&2
  exit 1
fi

if [[ ! "$DEVICE_START" =~ ^[0-9]+$ || ! "$FPS" =~ ^[0-9]+$ || ! "$DPI" =~ ^[0-9]+$ ]]; then
  echo "Error: --device-start, --fps, and --dpi must be positive integers" >&2
  exit 1
fi

# Check required commands
for cmd in pdftoppm ffmpeg; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '$cmd' not found in PATH" >&2
    exit 1
  fi
done

# Ensure v4l2loopback is loaded with the exact target /dev/videoX devices
load_v4l2loopback() {
  local needed=$1
  local last_dev=$((DEVICE_START + needed - 1))
  local video_nrs
  video_nrs=$(seq -s, "$DEVICE_START" "$last_dev")

  local all_present=1
  local dev
  for dev in $(seq "$DEVICE_START" "$last_dev"); do
    if [[ ! -e "/dev/video${dev}" ]]; then
      all_present=0
      break
    fi
  done

  if lsmod | grep -q '^v4l2loopback\b' && (( all_present == 1 )); then
    return 0
  fi

  if lsmod | grep -q '^v4l2loopback\b'; then
    sudo modprobe -r v4l2loopback || sudo rmmod v4l2loopback || true
  fi

  sudo modprobe v4l2loopback \
    devices="$needed" \
    video_nr="$video_nrs" \
    card_label="$CARD_LABEL" \
    exclusive_caps=1
}

stream_image() {
  local img_path=$1
  local dev_num=$2
  local vf="scale=${WIDTH}:${HEIGHT}:force_original_aspect_ratio=decrease,pad=${WIDTH}:${HEIGHT}:(ow-iw)/2:(oh-ih)/2:color=${BG_COLOR}"

  ffmpeg -hide_banner -loglevel warning \
    -re -loop 1 -framerate "$FPS" -f image2 -i "$img_path" \
    -vf "$vf" -r "$FPS" -pix_fmt "$PIX_FMT" -f v4l2 "/dev/video${dev_num}"
}

# Render PDF pages into a temporary directory
TMPDIR=$(mktemp -d)
pdftoppm -png -r "$DPI" "$PDF" "$TMPDIR/page"

# Collect rendered pages in natural numeric order (handles zero-padded page-01.png, etc.)
mapfile -t PAGES < <(find "$TMPDIR" -maxdepth 1 -type f -name 'page-*.png' | sort -V)
PAGE_COUNT=${#PAGES[@]}

if (( PAGE_COUNT == 0 )); then
  echo "Error: pdftoppm produced no pages from '$PDF'" >&2
  exit 1
fi

if [[ "$MODE" == "first" ]]; then
  load_v4l2loopback 1
  echo "Streaming page 1 of $PAGE_COUNT to /dev/video${DEVICE_START} (${RESOLUTION} @ ${FPS}fps, ${PIX_FMT}). Press Ctrl+C to stop."
  stream_image "${PAGES[0]}" "$DEVICE_START" &
  FFMPEG_PIDS+=($!)
  wait "${FFMPEG_PIDS[0]}"
else
  load_v4l2loopback "$PAGE_COUNT"
  echo "Streaming $PAGE_COUNT pages to /dev/video${DEVICE_START}..$((DEVICE_START + PAGE_COUNT - 1)) (${RESOLUTION} @ ${FPS}fps, ${PIX_FMT}). Press Ctrl+C to stop."
  for idx in "${!PAGES[@]}"; do
    DEV=$((DEVICE_START + idx))
    stream_image "${PAGES[$idx]}" "$DEV" &
    FFMPEG_PIDS+=($!)
  done
  wait
fi