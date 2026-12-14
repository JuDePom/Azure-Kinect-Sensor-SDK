# arm64 build scripts

Scripts to build this SDK for arm64 (Raspberry Pi 4/5, NVIDIA Jetson Orin/Thor)
and produce installable `.deb` packages. The arm64 build fixes they rely on
(-Werror neutralized, system libusb, missing `<limits>` includes) are part of
the `arm64` branch source tree, not applied at build time.

## Build

Native on aarch64 hardware:

```
scripts/arm64/build-arm64.sh
```

Or in a container (produces binaries for glibc 2.35 targets such as JetPack 6
/ Ubuntu 22.04 when built from `Dockerfile.jammy`):

```
docker build -f scripts/arm64/Dockerfile.jammy -t k4a-arm64 .
docker run --platform linux/arm64 --rm -v "$PWD":/host -w /host k4a-arm64 \
  scripts/arm64/build-arm64.sh
```

Outputs in `arm64-debs/`: `libk4a1.4`, `libk4a1.4-dev`, `k4a-tools`.

Environment overrides: `SRC`, `BUILD_DIR`, `OUT_DIR`, `MIN_LIBC` (glibc floor
declared in Depends — must be the build machine's glibc or lower), `DEPTHENGINE`
(path to an arm64 `libdepthengine.so.2.0` for the smoke test).

## Install on a target

The depth engine is a closed-source binary not included here. Copy an arm64
`libdepthengine.so.2.0` (from the Microsoft Debian package) to
`/usr/lib/aarch64-linux-gnu/libk4a1.4/`, then:

```
sudo dpkg -i libk4a1.4_1.4.2_arm64.deb libk4a1.4-dev_1.4.2_arm64.deb [k4a-tools_1.4.2_arm64.deb]
echo /usr/lib/aarch64-linux-gnu/libk4a1.4 | sudo tee /etc/ld.so.conf.d/libk4a1.4-depthengine.conf
sudo ldconfig
```

The `ld.so.conf.d` entry is needed because this build does not embed the
`$ORIGIN/libk4a1.4` RUNPATH of Microsoft's package.

Install `scripts/99-k4a.rules` to `/etc/udev/rules.d/` and
`sudo udevadm control --reload-rules && sudo udevadm trigger` for non-root USB
access.

## Test with a real device

```
scripts/arm64/test-device.sh
```

Records color-only, binned and unbinned depth+color+IMU captures, then replays
them through libk4arecord. Under qemu-user, pass `--device=/dev/bus/usb` to the
container and expect the depth engine to need GLX indirect (the script handles
this when a host X socket is mounted).