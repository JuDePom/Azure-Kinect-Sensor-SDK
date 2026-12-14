#!/bin/bash
# Build Azure Kinect SDK for arm64 and produce .deb packages.
#
# Run natively on aarch64 (Jetson, Raspberry Pi) or under qemu-user:
#   docker run --platform linux/arm64 --rm -v "$PWD":/host -w /host \
#     <image built from Dockerfile.jammy> scripts/arm64/build-arm64.sh
#
# Environment overrides:
#   SRC          source tree (default: repo root)
#   BUILD_DIR    build directory (default: $SRC/build-arm64)
#   OUT_DIR      where .deb files are written (default: $SRC/arm64-debs)
#   MIN_LIBC     minimum glibc to declare in .deb Depends (default: the build
#                machine's own glibc; use 2.35 when targeting JetPack 6)
#   DEPTHENGINE  path to an arm64 libdepthengine.so.2.0 for the smoke test (optional)
set -u
SRC=${SRC:-$(cd "$(dirname "$0")/../.." && pwd)}
BUILD_DIR=${BUILD_DIR:-$SRC/build-arm64}
OUT_DIR=${OUT_DIR:-$SRC/arm64-debs}
log(){ echo "[$(date +%H:%M:%S)] $*"; }

[ "$(uname -m)" = "aarch64" ] || { echo "FATAL: not aarch64 (run inside a linux/arm64 container)"; exit 1; }
mkdir -p "$OUT_DIR"

# The .deb must declare the glibc of the machine that BUILDS it, or dpkg on the
# target refuses the package ("version GLIBC_2.38 not found").
if [ -z "${MIN_LIBC:-}" ]; then
  MIN_LIBC=$(ldd --version | head -1 | grep -oE '[0-9]+\.[0-9]+$')
fi
log "glibc of build machine: $MIN_LIBC"

########################################
log STEP_SUBMODULE_FIXES
########################################
# The pinned upstream submodule commits do not build with gcc-13/14. Apply the
# two small fixes here so this branch needs no forked submodule repositories.
sed -i 's/ -Werror"/"/g' \
  "$SRC/extern/azure_c_shared/src/configs/azure_iot_build_rules.cmake" \
  "$SRC/extern/azure_c_shared/src/deps/umock-c/CMakeLists.txt" \
  "$SRC/extern/azure_c_shared/src/deps/umock-c/deps/ctest/CMakeLists.txt" \
  "$SRC/extern/azure_c_shared/src/testtools/ctest/CMakeLists.txt"
for f in "$SRC/extern/libebml/src/src/EbmlSInteger.cpp" "$SRC/extern/libebml/src/src/StdIOCallback.cpp"; do
  grep -q '#include <limits>' "$f" || sed -i '1i #include <limits>' "$f"
done

########################################
log STEP_CONFIGURE
########################################
cmake -S "$SRC" -B "$BUILD_DIR" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DVERSION_STR=1.4.2 \
  -DK4A_BUILD_DOCS=OFF \
  -DK4A_VALIDATE_CLANG_FORMAT=OFF \
  -Duse_openssl=OFF -Duse_socketio=OFF \
  -DK4A_TURNED_ON_GIT_SUBMODULES_RECURSE=BOOL=TRUE \
  -DOpenCV_REQUIRED=FALSE \
  -DCMAKE_INSTALL_PREFIX=/usr \
  -DCMAKE_C_FLAGS="-Wno-error=implicit-function-declaration -Wno-error=int-conversion -Wno-error=incompatible-pointer-types" \
  -DCMAKE_CXX_FLAGS="-include cstdint"
rc=$?; echo "CONFIGURE_EXIT=$rc"; [ $rc -ne 0 ] && exit 1

########################################
log STEP_BUILD_LIBS
########################################
cd "$BUILD_DIR"
ninja k4a k4arecord; rc=$?; echo "LIBS_EXIT=$rc"
[ $rc -ne 0 ] && { log "libs build FAILED"; exit 1; }

########################################
log STEP_DEB_LIBS
########################################
# DEB_COMPONENT_INSTALL: only the requested component is installed, so missing
# tools at this stage do not block packaging.
make_deb() { # $1=component $2=package name $3=Depends
  local comp="$1" pkgname="$2" depends="$3"
  cat > "$BUILD_DIR/cpack-${comp}.cmake" <<EOF
include("$BUILD_DIR/CPackConfig.cmake")
set(CPACK_GENERATOR "DEB")
set(CPACK_COMPONENTS_ALL "${comp}")
set(CPACK_COMPONENTS_GROUPING ONE_PER_GROUP)
set(CPACK_DEB_COMPONENT_INSTALL ON)
set(CPACK_PACKAGE_NAME "${pkgname}")
set(CPACK_PACKAGE_VERSION "1.4.2")
set(CPACK_PACKAGE_FILE_NAME "${pkgname}_1.4.2_arm64")
set(CPACK_DEBIAN_PACKAGE_ARCHITECTURE "arm64")
set(CPACK_DEBIAN_PACKAGE_MAINTAINER "k4a arm64 local build <local@localhost>")
set(CPACK_DEBIAN_PACKAGE_DESCRIPTION "Azure Kinect Sensor SDK 1.4.2 built for arm64")
set(CPACK_DEBIAN_PACKAGE_SECTION "libs")
set(CPACK_DEBIAN_PACKAGE_PRIORITY "optional")
set(CPACK_DEBIAN_PACKAGE_DEPENDS "${depends}")
set(CPACK_PACKAGING_INSTALL_PREFIX "/usr")
EOF
  touch "$BUILD_DIR/.cpack-marker"
  (cd "$BUILD_DIR" && cpack --config "cpack-${comp}.cmake") || { echo "CPACK_${comp}_FAIL"; return 1; }
  # With DEB_COMPONENT_INSTALL cpack names the file after the component; grab the
  # newest .deb written by this invocation.
  local produced; produced=$(find "$BUILD_DIR" -maxdepth 1 -name '*.deb' -newer "$BUILD_DIR/.cpack-marker" | head -1)
  [ -f "$produced" ] || { echo "CPACK_${comp}_NO_DEB"; return 1; }
  mv "$produced" "$OUT_DIR/${pkgname}_1.4.2_arm64.deb"
  # Component mode also misnames the Package field; fix control by repack.
  # NEVER "dpkg-deb -x foo.deb /": the "./" entry of the deb carries its mode.
  # dpkg-deb -b copies the source dir mode into "./", so staging must be 755.
  local d; d=$(mktemp -d)
  chmod 755 "$d"
  dpkg-deb -R "$OUT_DIR/${pkgname}_1.4.2_arm64.deb" "$d" \
    && sed -i "s/^Package:.*/Package: ${pkgname}/" "$d/DEBIAN/control" \
    && dpkg-deb -b -Zxz "$d" "$OUT_DIR/.tmp.deb" >/dev/null \
    && mv "$OUT_DIR/.tmp.deb" "$OUT_DIR/${pkgname}_1.4.2_arm64.deb" && rm -rf "$d" \
    && log "deb produced: ${pkgname}_1.4.2_arm64.deb"
}
make_deb runtime libk4a1.4 "libc6 (>= $MIN_LIBC), libgcc-s1, libstdc++6, libudev1, zlib1g"
make_deb development libk4a1.4-dev "libk4a1.4 (= 1.4.2)"

########################################
log STEP_BUILD_ALL
########################################
ninja -k 0; rc=$?; echo "ALL_EXIT=$rc"
ninja -k 0 k4arecorder deversion calibration_info $(cat "$BUILD_DIR/bin/unit_test_list.txt" | tr '\n' ' ') 2>&1 | tail -5
echo "TOOLS_UT_EXIT=$?"

########################################
log STEP_DEB_TOOLS
########################################
if [ $rc -eq 0 ]; then
  make_deb tools k4a-tools "libc6 (>= $MIN_LIBC), libgcc-s1, libstdc++6, libudev1, zlib1g, libk4a1.4 (= 1.4.2), libsoundio2, libgl1, libx11-6, libjpeg-turbo8"
else
  log "full build failed - skipping tools deb"
fi

########################################
log STEP_TESTS_UNIT
########################################
# k4a does not register its tests with CTest; RunTestList.py is the official CI runner.
cd "$BUILD_DIR"
python3 "$SRC/scripts/RunTestList.py" --list bin/unit_test_list.txt --bin bin/ 2>&1 | tail -80
echo "UNIT_EXIT=${PIPESTATUS[0]}"

########################################
log STEP_SMOKE
########################################
if [ -n "${DEPTHENGINE:-}" ] && [ -f "${DEPTHENGINE}" ]; then
  cp "$DEPTHENGINE" "$BUILD_DIR/bin/libdepthengine.so.2.0"
  log "libdepthengine.so.2.0 placed next to the binaries"
  "$BUILD_DIR/bin/deversion"; echo "DEVERSION_EXIT=$?"
fi
for lib in "$BUILD_DIR/bin/libk4a.so.1.4" "$BUILD_DIR/bin/libk4arecord.so.1.4"; do
  ldd -r "$lib" 2>&1 | grep -c 'undefined' | xargs -I{} echo "$lib undefined={}"
done
log DONE
exit 0