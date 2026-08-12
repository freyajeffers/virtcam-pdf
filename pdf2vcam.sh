#!/usr/bin/env bash
# pdf2vcam.sh – Convert a PDF (or image) to a virtual camera using v4l2loopback + ffmpeg.
#
# Usage: pdf2vcam.sh [options] <pdf_file>
#   Options:
#     -d, --device-start NUM   Starting video device number (default: 10)
#     -r, --resolution WxH    Output resolution (default: 1280x720)
#     -f, --fps N              Output frame rate (default: 30)
#     -m, --mode MODE          "first" (static first page) or "perpage" (one device per page)
#     -s, --slideshow-fps N   FPS for page‑change when using perpage mode (default: 1)
#
# The script loads v4l2loopback (if not already loaded) with enough devices,
# converts the PDF pages to PNGs via pdftoppm, and streams each PNG to the
# corresponding /dev/videoX device using ffmpeg in a loop.

set -euo pipefail

# Default values
DEVICE_START=10
RESOLUTION="1280x720"
FPS=30
MODE="first"      # or "perpage"
SLIDE_FPS=1

print_help() {
  grep '^#' "$0" | cut -c3-
}

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    -d|--device-start) DEVICE_START=$2; shift 2;;
    -r|--resolution)   RESOLUTION=$2; shift 2;;
    -f|--fps)          FPS=$2; shift 2;;
    -m|--mode)         MODE=$2; shift 2;;
    -s|--slideshow-fps) SLIDE_FPS=$2; shift 2;;
    -h|--help) print_help; exit 0;;
    *) PDF="$1"; shift;;
  esac
done

if [[ -z "${PDF:-}" ]]; then
  echo "Error: PDF file argument missing"
  print_help
  exit 1
fi

# Ensure v4l2loopback is loaded with enough devices
load_v4l2loopback() {
  local needed=$1
  if lsmod | grep -q v4l2loopback; then
    local current=$(cat /sys/module/v4l2loopback/parameters/devices 2>/dev/null || echo 0)
    if (( needed > current )); then
      sudo rmmod v4l2loopback || true
      sudo modprobe v4l2loopback devices=$needed video_nr=$DEVICE_START card_label="pdf2vcam" exclusive_caps=1
    fi
  else
    sudo modprobe v4l2loopback devices=$needed video_nr=$DEVICE_START card_label="pdf2vcam" exclusive_caps=1
  fi
}

# Convert PDF to a temporary PNG directory
TMPDIR=$(mktemp -d)
# Use 150 DPI for decent quality
pdftoppm -png -r 150 "$PDF" "$TMPDIR/page"
PAGE_COUNT=$(ls "$TMPDIR"/page-*.png 2>/dev/null | wc -l)

if [[ "$MODE" == "first" ]]; then
  # Static first page on a single device
  load_v4l2loopback 1
  ffmpeg -re -loop 1 -f image2 -i "$TMPDIR/page-1.png" \
    -vf "scale=${RESOLUTION}" -r $FPS -f v4l2 \
    /dev/video${DEVICE_START}
else
  # Per‑page devices (one camera per page)
  load_v4l2loopback $PAGE_COUNT
  for i in $(seq 1 $PAGE_COUNT); do
    DEV=$((DEVICE_START + i - 1))
    ffmpeg -re -loop 1 -f image2 -i "$TMPDIR/page-$i.png" \
      -vf "scale=${RESOLUTION}" -r $FPS -f v4l2 \
      /dev/video${DEV} &
  done
  wait
fi

# Clean up
rc=$?
rm -rf "$TMPDIR"
exit $rc
