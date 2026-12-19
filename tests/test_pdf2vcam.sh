#!/usr/bin/env bash
# Integration tests for pdf2vcam.sh (argument parsing, page selection, filters, slideshow, sudo guard).
# Runs without root or v4l2loopback by stubbing lsmod/ffmpeg and using VIRTCAM_DEV_PREFIX.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/pdf2vcam.sh"

PASS_COUNT=0
FAIL_COUNT=0

TEST_TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TEST_TMP"
}
trap cleanup EXIT

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "PASS: $1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "FAIL: $1" >&2
}

assert_eq() {
  local expected=$1
  local actual=$2
  local label=$3
  if [[ "$actual" == "$expected" ]]; then
    pass "$label"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_contains() {
  local haystack=$1
  local needle=$2
  local label=$3
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (expected output to contain '$needle'; got: $haystack)"
  fi
}

assert_fails_with() {
  local label=$1
  local expected_substr=$2
  shift 2
  local out
  local rc=0
  out=$("$@" 2>&1) || rc=$?
  if (( rc != 0 )) && [[ "$out" == *"$expected_substr"* ]]; then
    pass "$label"
  else
    fail "$label (rc=$rc, expected '$expected_substr', got: $out)"
  fi
}

# Create a minimal valid 4-page PDF fixture without external Python packages
create_4page_pdf() {
  local out_pdf=$1
  python3 - "$out_pdf" << 'EOF'
import sys

out_path = sys.argv[1]
objs = []
objs.append(b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
objs.append(b"2 0 obj\n<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 >>\nendobj\n")
for p in range(4):
    obj_num = 3 + p
    objs.append(
        f"{obj_num} 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>\nendobj\n".encode()
    )

buf = bytearray(b"%PDF-1.4\n")
offsets = [0]
for obj in objs:
    offsets.append(len(buf))
    buf.extend(obj)

xref_pos = len(buf)
buf.extend(f"xref\n0 {len(objs) + 1}\n".encode())
buf.extend(b"0000000000 65535 f \n")
for off in offsets[1:]:
    buf.extend(f"{off:010d} 00000 n \n".encode())

buf.extend(
    f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode()
)
with open(out_path, "wb") as f:
    f.write(buf)
EOF
}

# Create a minimal valid 1x1 PNG fixture
create_png() {
  local out_png=$1
  python3 - "$out_png" << 'EOF'
import base64, sys
# 1x1 white PNG
png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC"
with open(sys.argv[1], "wb") as f:
    f.write(base64.b64decode(png_b64))
EOF
}

# Build stub bin directory for end-to-end streaming assertions
STUB_BIN="${TEST_TMP}/bin"
mkdir -p "$STUB_BIN"

cat > "${STUB_BIN}/lsmod" << 'EOF'
#!/usr/bin/env bash
if [[ "${STUB_V4L2_LOADED:-1}" == "1" ]]; then
  echo "Module                  Size  Used by"
  echo "v4l2loopback           49152  0"
else
  echo "Module                  Size  Used by"
fi
EOF
chmod +x "${STUB_BIN}/lsmod"

cat > "${STUB_BIN}/ffmpeg" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
log_file="${STUB_FFMPEG_LOG:?}"
printf '%s\n' "$*" >> "$log_file"
# If concat input was passed, snapshot it before pdf2vcam cleans up TMPDIR
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-i" && "$arg" == *.ffconcat && -n "${STUB_CONCAT_COPY:-}" ]]; then
    cp "$arg" "$STUB_CONCAT_COPY"
  fi
  prev="$arg"
done
EOF
chmod +x "${STUB_BIN}/ffmpeg"

# Create fixtures
FIX_PDF="${TEST_TMP}/four_pages.pdf"
FIX_PNG="${TEST_TMP}/sample.png"
FIX_DASH_PNG="${TEST_TMP}/-leading-dash.png"
FIX_TXT="${TEST_TMP}/notes.txt"
create_4page_pdf "$FIX_PDF"
create_png "$FIX_PNG"
create_png "$FIX_DASH_PNG"
echo "plain text" > "$FIX_TXT"

# Fake writable /dev/video10..15 devices
DEV_DIR="${TEST_TMP}/dev"
mkdir -p "$DEV_DIR"
for n in 10 11 12 13 14 15; do
  : > "${DEV_DIR}/video${n}"
done

# --- 1. CLI Help & Argument Validation ---
help_out=$("$SCRIPT" --help)
assert_contains "$help_out" "--slide-seconds" "--help documents --slide-seconds"
assert_contains "$help_out" "--pages" "--help documents --pages"
assert_contains "$help_out" "--rotate" "--help documents --rotate"
assert_contains "$help_out" "--hflip" "--help documents --hflip"

assert_fails_with "missing input file" "At least one input file is required" "$SCRIPT"
assert_fails_with "unknown flag" "Unknown option: --bogus" "$SCRIPT" --bogus "$FIX_PNG"
assert_fails_with "missing file path" "File not found" "$SCRIPT" "${TEST_TMP}/does_not_exist.pdf"
assert_fails_with "unsupported extension" "Unsupported file extension '.txt'" "$SCRIPT" "$FIX_TXT"
assert_fails_with "invalid resolution" "Invalid resolution" "$SCRIPT" -r 1280 "$FIX_PNG"
assert_fails_with "invalid mode" "Invalid mode" "$SCRIPT" -m invalid "$FIX_PNG"
assert_fails_with "invalid rotate" "Invalid --rotate" "$SCRIPT" --rotate 45 "$FIX_PNG"
assert_fails_with "zero slide-seconds" "Invalid --slide-seconds" "$SCRIPT" --slide-seconds 0 "$FIX_PNG"
assert_fails_with "reversed page range" "Invalid page range '4-2'" "$SCRIPT" --pages 4-2 "$FIX_PDF"
assert_fails_with "zero page number" "Invalid page range '0'" "$SCRIPT" --pages 0 "$FIX_PDF"
assert_fails_with "malformed pages spec" "Invalid --pages spec" "$SCRIPT" --pages "1--3" "$FIX_PDF"

# --- 2. Dash-prefixed filename via -- ---
LOG_DASH="${TEST_TMP}/ffmpeg_dash.log"
: > "$LOG_DASH"
PATH="${STUB_BIN}:${PATH}" \
  VIRTCAM_DEV_PREFIX="${DEV_DIR}/video" \
  STUB_FFMPEG_LOG="$LOG_DASH" \
  "$SCRIPT" -- "$FIX_DASH_PNG" >/dev/null
assert_contains "$(cat "$LOG_DASH")" "-leading-dash.png" "-- allows filenames starting with '-'"

# --- 3. Video filter chain (--rotate 90 --hflip) & yuv420p ---
LOG_VF="${TEST_TMP}/ffmpeg_vf.log"
: > "$LOG_VF"
PATH="${STUB_BIN}:${PATH}" \
  VIRTCAM_DEV_PREFIX="${DEV_DIR}/video" \
  STUB_FFMPEG_LOG="$LOG_VF" \
  "$SCRIPT" --rotate 90 --hflip -r 1920x1080 --bg black "$FIX_PNG" >/dev/null
vf_line=$(cat "$LOG_VF")
assert_contains "$vf_line" "transpose=1,hflip,scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=black" "--rotate 90 --hflip builds expected ffmpeg filter chain"
assert_contains "$vf_line" "-pix_fmt yuv420p" "forces yuv420p pixel format"

# --- 4. PDF --pages selection + perpage mode (real pdftoppm) ---
LOG_PAGES="${TEST_TMP}/ffmpeg_pages.log"
: > "$LOG_PAGES"
PATH="${STUB_BIN}:${PATH}" \
  VIRTCAM_DEV_PREFIX="${DEV_DIR}/video" \
  STUB_FFMPEG_LOG="$LOG_PAGES" \
  "$SCRIPT" --mode perpage --pages 2,4 "$FIX_PDF" >/dev/null
page_calls=$(wc -l < "$LOG_PAGES" | tr -d ' ')
assert_eq "2" "$page_calls" "--pages 2,4 spawns exactly 2 perpage ffmpeg streams"
pages_log=$(cat "$LOG_PAGES")
assert_contains "$pages_log" "${DEV_DIR}/video10" "streams first selected page to device 10"
assert_contains "$pages_log" "${DEV_DIR}/video11" "streams second selected page to device 11"
assert_contains "$pages_log" "page-2.png" "renders page 2 from PDF"
assert_contains "$pages_log" "page-4.png" "renders page 4 from PDF"

# --- 5. Multi-file + --mode slideshow with --slide-seconds ---
LOG_SLIDE="${TEST_TMP}/ffmpeg_slide.log"
CONCAT_SNAP="${TEST_TMP}/slideshow_snap.ffconcat"
: > "$LOG_SLIDE"
PATH="${STUB_BIN}:${PATH}" \
  VIRTCAM_DEV_PREFIX="${DEV_DIR}/video" \
  STUB_FFMPEG_LOG="$LOG_SLIDE" \
  STUB_CONCAT_COPY="$CONCAT_SNAP" \
  "$SCRIPT" --mode slideshow --slide-seconds 2.5 --pages 1-2 "$FIX_PDF" "$FIX_PNG" >/dev/null
slide_log=$(cat "$LOG_SLIDE")
assert_contains "$slide_log" "-stream_loop -1 -f concat -safe 0" "slideshow uses ffmpeg concat demuxer"
concat_text=$(cat "$CONCAT_SNAP")
assert_contains "$concat_text" "duration 2.5" "slideshow honors --slide-seconds 2.5"
assert_contains "$concat_text" "sample.png" "slideshow includes trailing PNG input after PDF pages"
file_entries=$(grep -c "^file " "$CONCAT_SNAP")
assert_eq "4" "$file_entries" "slideshow writes 3 frames + repeated final frame (4 file entries)"

# --- 6. Non-interactive sudo detection when module is unloaded ---
NO_SUDO_BIN="${TEST_TMP}/nosudo_bin"
mkdir -p "$NO_SUDO_BIN"
cp "${STUB_BIN}/lsmod" "${STUB_BIN}/ffmpeg" "$NO_SUDO_BIN/"
# Stub sudo to fail non-interactive check (-n)
cat > "${NO_SUDO_BIN}/sudo" << 'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "${NO_SUDO_BIN}/sudo"

non_int_out=""
non_int_rc=0
non_int_out=$(PATH="${NO_SUDO_BIN}:${PATH}" \
  STUB_V4L2_LOADED=0 \
  VIRTCAM_DEV_PREFIX="${DEV_DIR}/missing_video" \
  "$SCRIPT" "$FIX_PNG" </dev/null 2>&1) || non_int_rc=$?
if (( non_int_rc != 0 )) && [[ "$non_int_out" == *"Cannot load v4l2loopback without interactive sudo"* ]]; then
  pass "non-interactive sudo guard fails cleanly without hanging"
else
  fail "non-interactive sudo guard (rc=$non_int_rc, out=$non_int_out)"
fi

echo ""
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
(( FAIL_COUNT == 0 ))
