#!/bin/bash
# On-device tests with a real Azure Kinect attached (run after build-arm64.sh).
# Pass --device=/dev/bus/usb to the container when building under docker.
#
# Environment overrides:
#   SRC         source tree (default: repo root)
#   BUILD_DIR   build directory (default: $SRC/build-arm64)
#   OUT_DIR     recordings destination (default: /tmp)
#   DEPTHENGINE path to an arm64 libdepthengine.so.2.0 (optional; required for
#               depth modes)
set -u
SRC=${SRC:-$(cd "$(dirname "$0")/../.." && pwd)}
BUILD_DIR=${BUILD_DIR:-$SRC/build-arm64}
OUT_DIR=${OUT_DIR:-/tmp}
BIN=$BUILD_DIR/bin
log(){ echo "[$(date +%H:%M:%S)] $*"; }

# The host uvcvideo driver grabs the UVC interfaces that libuvc (k4a) must claim.
rmmod uvcvideo 2>/dev/null && log "uvcvideo removed from host kernel"
lsmod 2>/dev/null | grep -q uvcvideo && log "WARNING: uvcvideo still loaded (run: sudo modprobe -r uvcvideo)"

# The official depth engine is an OpenGL pipeline (needs GL >= 4.4). Under
# qemu-user llvmpipe's JIT crashes, so prefer GLX indirect to a host X server;
# on real arm64 hardware neither workaround is needed.
if [ -S /tmp/.X11-unix/X1 ] || [ -S /tmp/.X11-unix/X0 ]; then
  export DISPLAY=$(ls /tmp/.X11-unix | head -1 | sed 's/X/:/'); export LIBGL_ALWAYS_INDIRECT=1
  GLRUN() { "$@"; }
  log "GL: indirect to host X server $DISPLAY"
elif command -v xvfb-run >/dev/null; then
  export LIBGL_ALWAYS_SOFTWARE=1
  GLRUN() { xvfb-run -a -s "-screen 0 640x480x24" "$@"; }
  log "GL: Xvfb + llvmpipe (emulated JIT - SIGSEGV risk under qemu-user)"
else
  GLRUN() { "$@"; }
  log "GL: none - depth modes will fail with error 204"
fi

[ -n "${DEPTHENGINE:-}" ] && [ -f "${DEPTHENGINE}" ] && cp "$DEPTHENGINE" "$BIN/libdepthengine.so.2.0"

log STEP_DEV_LIST
"$BIN/k4arecorder" --list; echo "LIST_EXIT=$?"

log STEP_DEV_VERSION
"$BIN/deversion" 2>&1 | tee "$OUT_DIR/deversion.log" | head -30; echo "DEVERSION_EXIT=$?"

log STEP_DEV_RECORD_COLORONLY
# -d off: exercises the UVC color stream (libuvc + system libusb) and IMU
# without the depth engine. No X/GL needed.
for try in 1 2; do
  ( unset DISPLAY LIBGL_ALWAYS_INDIRECT; timeout 240 "$BIN/k4arecorder" --device 0 -d off -c 720p -r 15 -l 2 \
      "$OUT_DIR/live_color.mkv" ) > "$OUT_DIR/rec_color.log" 2>&1
  rc=$?; echo "RECORD_COLOR_EXIT=$rc (try=$try)"
  [ $rc -eq 0 ] && break
done
tail -6 "$OUT_DIR/rec_color.log"
ls -la "$OUT_DIR/live_color.mkv" 2>/dev/null

log STEP_DEV_RECORD_BINNED
GLRUN timeout 240 "$BIN/k4arecorder" --device 0 -d nfov_2x2binned -c 1080p -r 15 -l 2 \
    "$OUT_DIR/live_binned.mkv" > "$OUT_DIR/rec_binned.log" 2>&1
echo "RECORD_BINNED_EXIT=$?"; tail -8 "$OUT_DIR/rec_binned.log"
ls -la "$OUT_DIR/live_binned.mkv" 2>/dev/null

log STEP_DEV_RECORD_UNBINNED
GLRUN timeout 420 "$BIN/k4arecorder" --device 0 -d nfov_unbinned -c 720p -r 15 -l 2 \
    "$OUT_DIR/live_unbinned.mkv" > "$OUT_DIR/rec_unbinned.log" 2>&1
echo "RECORD_UNBINNED_EXIT=$?"; tail -8 "$OUT_DIR/rec_unbinned.log"
ls -la "$OUT_DIR/live_unbinned.mkv" 2>/dev/null

log STEP_DEV_PLAYBACK
cat > /tmp/pb.c <<'EOF'
#include <k4a/k4a.h>
#include <k4arecord/playback.h>
#include <stdio.h>
int main(int argc, char** argv){
    (void)argc;
    k4a_playback_t p = NULL;
    if (k4a_playback_open(argv[1], &p) != K4A_RESULT_SUCCEEDED){ printf("OPEN_FAIL\n"); return 1; }
    k4a_record_configuration_t cfg;
    if (k4a_playback_get_record_configuration(p, &cfg) == K4A_RESULT_SUCCEEDED)
        printf("depth_mode=%d color_fmt=%d color_res=%d fps=%d tracks(c/d/ir/imu)=%d/%d/%d/%d\n",
               (int)cfg.depth_mode, (int)cfg.color_format, (int)cfg.color_resolution,
               (int)cfg.camera_fps, cfg.color_track_enabled, cfg.depth_track_enabled,
               cfg.ir_track_enabled, cfg.imu_track_enabled);
    k4a_calibration_t cal; k4a_playback_get_calibration(p, &cal);
    printf("calib_loaded: depth_mode=%d color_res=%d\n",
           (int)cal.depth_mode, (int)cal.color_resolution);
    unsigned caps=0, sci=0, imu=0; k4a_capture_t c; k4a_imu_sample_t s;
    while (k4a_playback_get_next_capture(p, &c) == K4A_WAIT_RESULT_SUCCEEDED){
        if (k4a_capture_get_depth_image(c)) caps++;
        if (k4a_capture_get_color_image(c)) sci++;
        k4a_capture_release(c);
    }
    while (k4a_playback_get_next_imu_sample(p, &s) == K4A_WAIT_RESULT_SUCCEEDED) imu++;
    printf("captures=%u depth=%u color=%u imu=%u\n", caps + sci, caps, sci, imu);
    k4a_playback_close(p);
    printf("PLAYBACK_OK\n"); return 0;
}
EOF
gcc /tmp/pb.c -o /tmp/pb -I"$SRC/include" -I"$BUILD_DIR/src/sdk/include" -I"$BUILD_DIR/src/record/sdk/include" -L"$BUILD_DIR/bin" -Wl,-rpath,"$BUILD_DIR/bin" -lk4arecord -lk4a 2>/tmp/pb.err || { cat /tmp/pb.err; echo PB_COMPILE_FAIL; }
for f in "$OUT_DIR/live_color.mkv" "$OUT_DIR/live_binned.mkv" "$OUT_DIR/live_unbinned.mkv"; do
  [ -f "$f" ] && { log "playback $f"; timeout 180 /tmp/pb "$f"; echo "PB_EXIT=$?"; }
done
log STEP_DEV_DONE