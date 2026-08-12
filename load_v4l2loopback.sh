#!/usr/bin/env bash
# load_v4l2loopback.sh – Helper to load v4l2loopback with a specific number of devices.
# Usage: load_v4l2loopback.sh <device_start> <device_count>

set -euo pipefail
START=$1
COUNT=$2

# Remove any existing module (ignore errors)
sudo modprobe -r v4l2loopback || true

# Load with desired parameters
sudo modprobe v4l2loopback devices=$COUNT video_nr=$START card_label="pdf2vcam" exclusive_caps=1
