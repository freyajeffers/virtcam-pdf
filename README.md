# virtcam-pdf

[![ShellCheck & Integration Tests](https://github.com/freyajeffers/virtcam-pdf/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/freyajeffers/virtcam-pdf/actions/workflows/shellcheck.yml)

Stream one or more local PDF or image (`.png`, `.jpg`, `.jpeg`) files to Linux V4L2 virtual camera device(s) (`/dev/videoX`) using `v4l2loopback` and `ffmpeg`.

## Requirements

- **OS:** Native Linux with kernel headers / `v4l2loopback` support
- **Packages:** `v4l2loopback-dkms` (or distro equivalent), `ffmpeg`, `poppler-utils` (`pdftoppm`, required only for PDF inputs)
- **Privileges:** Interactive `sudo` to load `v4l2loopback` on demand, or pre-load the module at boot for non-interactive / `systemd --user` execution (the script detects non-interactive sessions and exits cleanly with instructions instead of hanging on a password prompt)

### Install Dependencies (Debian / Ubuntu)

```bash
sudo apt update
sudo apt install -y v4l2loopback-dkms ffmpeg poppler-utils
```

## Quick Start

Make the script executable:

```bash
chmod +x pdf2vcam.sh
```

Stream the first page of a PDF to `/dev/video10`:

```bash
./pdf2vcam.sh document.pdf
```

Stream PNG or JPG images directly (no `pdftoppm` conversion needed):

```bash
./pdf2vcam.sh photo.png
./pdf2vcam.sh --mode slideshow --slide-seconds 4 front.jpg back.jpg
```

Stream selected pages from multiple PDFs and images across consecutive devices (`/dev/video10`, `/dev/video11`, ...):

```bash
./pdf2vcam.sh --mode perpage --pages 1-2,4 --resolution 1920x1080 deck.pdf appendix.png
```

Rotate a landscape scan and mirror it for preview-flipped camera UIs:

```bash
./pdf2vcam.sh --rotate 90 --hflip scan.pdf
```

Press `Ctrl+C` to stop streaming; the script terminates all spawned `ffmpeg` processes and deletes its temporary directory automatically.

## CLI Options

| Option | Default | Description |
| :--- | :--- | :--- |
| `-d, --device-start NUM` | `10` | Starting `/dev/videoX` device number |
| `-r, --resolution WxH` | `1280x720` | Output frame size (aspect ratio preserved with centered padding) |
| `-f, --fps N` | `30` | Output frame rate |
| `-m, --mode MODE` | `first` | `first` (single frame), `perpage` (one device per frame), or `slideshow` (cycle all frames on one device) |
| `--slide-seconds SEC` | `5` | Seconds per frame when using `--mode slideshow` (integer or decimal) |
| `-p, --pages SPEC` | *(all)* | PDF page selection such as `2` or `1-3,5` (only rasterizes requested pages) |
| `--rotate DEG` | `0` | Clockwise rotation: `0`, `90`, `180`, or `270` |
| `--hflip` | *(off)* | Horizontally mirror the video output |
| `--dpi N` | `150` | Rasterization DPI for PDF inputs |
| `--bg COLOR` | `white` | Letterbox/pillarbox padding color |
| `--pix-fmt FORMAT` | `yuv420p` | V4L2 output pixel format (`yuv420p` works with Chrome/Firefox/WebRTC) |
| `--label NAME` | `pdf2vcam` | Virtual camera label shown in browser/app camera pickers |
| `-h, --help` | — | Show usage information |

Use `--` before filenames starting with `-` (for example, `./pdf2vcam.sh -- -scan.pdf`).

## Running as a systemd User Service

Because `systemd --user` runs non-interactively without a TTY for `sudo`, pre-load `v4l2loopback` at boot so `/dev/video10` already exists and is writable by your user.

### 1. Pre-load `v4l2loopback` at Boot

```bash
echo "v4l2loopback" | sudo tee /etc/modules-load.d/v4l2loopback.conf
echo 'options v4l2loopback devices=1 video_nr=10 card_label="pdf2vcam" exclusive_caps=1' \
  | sudo tee /etc/modprobe.d/v4l2loopback.conf
sudo modprobe v4l2loopback devices=1 video_nr=10 card_label="pdf2vcam" exclusive_caps=1
```

### 2. Install the Script, Config, and Unit File

```bash
mkdir -p ~/.local/bin ~/.config/systemd/user
install -m 755 pdf2vcam.sh ~/.local/bin/pdf2vcam.sh
install -m 644 systemd/virtcam-pdf.service ~/.config/systemd/user/virtcam-pdf.service
```

Create `~/.config/virtcam-pdf.env` with your target input file(s) and any overrides:

```ini
VIRTCAM_INPUT=/home/YOUR_USER/Documents/sample.pdf
VIRTCAM_MODE=slideshow
VIRTCAM_SLIDE_SECONDS=5
VIRTCAM_PAGES=1-3
VIRTCAM_ROTATE=0
VIRTCAM_HFLIP=0
VIRTCAM_RESOLUTION=1920x1080
VIRTCAM_BG=white
```

### 3. Enable and Manage the Service

```bash
systemctl --user daemon-reload
systemctl --user enable --now virtcam-pdf.service
systemctl --user status virtcam-pdf.service
journalctl --user -u virtcam-pdf.service -f
```

## Testing & Continuous Integration

`.github/workflows/shellcheck.yml` runs syntax checks, ShellCheck, and the Bash integration test suite on pushes and pull requests touching `pdf2vcam.sh`, `tests/**`, or the workflow file (and supports manual runs via `workflow_dispatch`).

### Running Tests Locally

No root privileges or `v4l2loopback` kernel module are required—the integration suite stubs `lsmod`/`ffmpeg` and uses `VIRTCAM_DEV_PREFIX` against temporary device files while exercising real `pdftoppm` rendering:

```bash
bash -n pdf2vcam.sh tests/test_pdf2vcam.sh
shellcheck -x --severity=warning pdf2vcam.sh tests/test_pdf2vcam.sh
bash tests/test_pdf2vcam.sh
```

## Troubleshooting

- **Camera doesn't appear in Chrome/Firefox:** Confirm `exclusive_caps=1` was passed when loading `v4l2loopback` and restart the browser tab.
- **Permission denied on `/dev/video10`:** Add your user to the `video` group (`sudo usermod -aG video "$USER"`) and log back in.
- **Non-interactive sudo error under `systemd --user`:** Pre-load `v4l2loopback` at boot using the `/etc/modules-load.d` and `/etc/modprobe.d` steps above so the script detects the existing device and skips `modprobe`.
