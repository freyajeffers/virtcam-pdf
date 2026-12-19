# virtcam-pdf

Stream a local PDF or image (`.png`, `.jpg`, `.jpeg`) to one or more Linux V4L2 virtual camera devices (`/dev/videoX`) using `v4l2loopback` and `ffmpeg`.

## Requirements

- **OS:** Native Linux with kernel headers / `v4l2loopback` support
- **Packages:** `v4l2loopback-dkms` (or distro equivalent), `ffmpeg`, `poppler-utils` (`pdftoppm`, required for PDF inputs)
- **Privileges:** `sudo` to load `v4l2loopback` on demand (or pre-load the module at boot for passwordless user-service execution)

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

Stream a PNG or JPG image directly (no `pdftoppm` conversion needed):

```bash
./pdf2vcam.sh photo.png
./pdf2vcam.sh scan.jpg
```

Stream every page of a multi-page PDF to consecutive devices (`/dev/video10`, `/dev/video11`, ...):

```bash
./pdf2vcam.sh --mode perpage --resolution 1920x1080 document.pdf
```

Press `Ctrl+C` to stop streaming; the script terminates all spawned `ffmpeg` processes and deletes its temporary directory automatically.

## CLI Options

| Option | Default | Description |
| :--- | :--- | :--- |
| `-d, --device-start NUM` | `10` | Starting `/dev/videoX` device number |
| `-r, --resolution WxH` | `1280x720` | Output frame size (aspect ratio preserved with centered padding) |
| `-f, --fps N` | `30` | Output frame rate |
| `-m, --mode MODE` | `first` | `first` (single device) or `perpage` (one device per PDF page) |
| `--dpi N` | `150` | Rasterization DPI for PDF inputs |
| `--bg COLOR` | `white` | Letterbox/pillarbox padding color |
| `--pix-fmt FORMAT` | `yuv420p` | V4L2 output pixel format (`yuv420p` works with Chrome/Firefox/WebRTC) |
| `--label NAME` | `pdf2vcam` | Virtual camera label shown in browser/app camera pickers |
| `-h, --help` | — | Show usage information |

## Running as a systemd User Service

Because user services cannot prompt interactively for `sudo`, pre-load `v4l2loopback` at boot so `/dev/video10` already exists when the service starts.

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

Create `~/.config/virtcam-pdf.env` with your target file and any overrides:

```ini
VIRTCAM_INPUT=/home/YOUR_USER/Documents/sample.pdf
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

## Troubleshooting

- **Camera doesn't appear in Chrome/Firefox:** Confirm `exclusive_caps=1` was passed when loading `v4l2loopback` and restart the browser tab.
- **Permission denied on `/dev/video10`:** Add your user to the `video` group (`sudo usermod -aG video "$USER"`) and log back in.
