#!/usr/bin/env bash
set -euo pipefail
#
# Builds libffi for one Android ABI into dist/android-<abi>/:
#
#   lib/libffi.a
#   include/ffi.h, include/ffitarget.h   (generated per architecture)
#   LICENSE                              (upstream's; MIT requires it to travel)
#
# Run scripts/fetch.sh first. Runs on Linux and macOS hosts. Every build is
# checked afterwards: each archive member must carry the ABI's architecture,
# the archive must link into a shared library without text relocations, and
# tests/smoke.c must link against it. The smoke binary runs where the host can
# execute it, natively or through SMOKE_RUNNER.
#
# Usage: build-android.sh --variant <abi> [--ndk <path>] [--src-dir <path>] [--jobs N]
#        build-android.sh --list-variants
#

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT_DIR/config.env"

SRC_DIR="$ROOT_DIR/.libffi/libffi-$LIBFFI_VERSION"
NDK="${ANDROID_NDK_HOME:-}"
VARIANT=""
JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"

VARIANTS="arm64-v8a armeabi-v7a x86 x86_64"

usage() {
    cat <<USAGE
Usage: $(basename "$0") --variant <abi> [--ndk <path>] [--src-dir <path>] [--jobs N]
       $(basename "$0") --list-variants

  --variant        one of: $VARIANTS
  --ndk            NDK $NDK_VERSION (default: \$ANDROID_NDK_HOME)
  --src-dir        unpacked libffi sources (default: $SRC_DIR)
  --jobs N         parallel make jobs (default: $JOBS)
  --list-variants  print every variant, one per line, and exit

Environment:
  SMOKE_RUNNER     command that executes the smoke binary, for an ABI the host
                   cannot run itself (for example qemu-aarch64-static)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --variant)   VARIANT="$2"; shift 2 ;;
        --variant=*) VARIANT="${1#*=}"; shift ;;
        --ndk)       NDK="$2"; shift 2 ;;
        --ndk=*)     NDK="${1#*=}"; shift ;;
        --src-dir)   SRC_DIR="$2"; shift 2 ;;
        --src-dir=*) SRC_DIR="${1#*=}"; shift ;;
        --jobs)      JOBS="$2"; shift 2 ;;
        --jobs=*)    JOBS="${1#*=}"; shift ;;
        --list-variants) printf '%s\n' $VARIANTS; exit 0 ;;
        -h|--help)   usage; exit 0 ;;
        *)           echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
done

# MACHINE is the e_machine name every object must carry, as llvm-readelf
# prints it.
case "$VARIANT" in
    arm64-v8a)   HOST=aarch64-linux-android;    TARGET=aarch64-linux-android;    MACHINE="AArch64" ;;
    armeabi-v7a) HOST=arm-linux-androideabi;    TARGET=armv7a-linux-androideabi; MACHINE="ARM" ;;
    x86)         HOST=i686-linux-android;       TARGET=i686-linux-android;       MACHINE="Intel 80386" ;;
    x86_64)      HOST=x86_64-linux-android;     TARGET=x86_64-linux-android;     MACHINE="Advanced Micro Devices X86-64" ;;
    *) echo "Invalid --variant '$VARIANT'" >&2; usage >&2; exit 1 ;;
esac

[ -n "$NDK" ] || { echo "Pass --ndk or set ANDROID_NDK_HOME" >&2; exit 1; }
[ -x "$SRC_DIR/configure" ] || { echo "No libffi sources in $SRC_DIR; run scripts/fetch.sh" >&2; exit 1; }

revision="$(sed -n 's/^Pkg.Revision *= *//p' "$NDK/source.properties")"
[ "$revision" = "$NDK_REVISION" ] || { echo "Expected NDK $NDK_REVISION, got '$revision' in $NDK" >&2; exit 1; }

case "$(uname -s)" in
    # The macOS prebuilts are universal binaries under the x86_64 name.
    Darwin) TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/darwin-x86_64" ;;
    Linux)  TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/linux-x86_64" ;;
    *) echo "Unsupported host $(uname -s)" >&2; exit 1 ;;
esac

CC_CMD="$TOOLCHAIN/bin/clang --target=$TARGET$ANDROID_API"
READELF="$TOOLCHAIN/bin/llvm-readelf"
BUILD_DIR="$ROOT_DIR/.build/android-$VARIANT"
OUT_DIR="$ROOT_DIR/dist/android-$VARIANT"

echo "==> android-$VARIANT ($TARGET$ANDROID_API, NDK $revision)"

rm -rf "$BUILD_DIR" "$OUT_DIR"
mkdir -p "$BUILD_DIR" "$OUT_DIR/lib" "$OUT_DIR/include"

# Static trampolines map their code from the file that contains it, which they
# find by parsing /proc/self/maps. Native libraries are mapped straight out of
# the APK on Android, so closures use an anonymous executable mapping instead,
# which an app that runs V8's JIT is allowed to create.
(
    cd "$BUILD_DIR"
    CC="$CC_CMD" CCAS="$CC_CMD" CPP="$CC_CMD -E" \
    AR="$TOOLCHAIN/bin/llvm-ar" RANLIB="$TOOLCHAIN/bin/llvm-ranlib" \
    NM="$TOOLCHAIN/bin/llvm-nm" STRIP="$TOOLCHAIN/bin/llvm-strip" \
    OBJDUMP="$TOOLCHAIN/bin/llvm-objdump" READELF="$READELF" LD="$TOOLCHAIN/bin/ld.lld" \
    CFLAGS="-O2 -g -fPIC -ffunction-sections -fdata-sections" \
        "$SRC_DIR/configure" --host="$HOST" \
        --enable-static --disable-shared --with-pic --disable-docs \
        --disable-exec-static-tramp \
        > configure.log 2>&1 || { cat configure.log; exit 1; }
    make -j"$JOBS" > make.log 2>&1 || { cat make.log; exit 1; }
)

cp "$BUILD_DIR/.libs/libffi.a" "$OUT_DIR/lib/"
cp "$BUILD_DIR/include/ffi.h" "$BUILD_DIR/include/ffitarget.h" "$OUT_DIR/include/"
cp "$SRC_DIR/LICENSE" "$OUT_DIR/LICENSE"

# --- verification ------------------------------------------------------------

LIB="$OUT_DIR/lib/libffi.a"

machines="$("$READELF" -h "$LIB" | sed -n 's/^ *Machine: *//p' | sort -u)"
[ "$machines" = "$MACHINE" ] || { echo "Expected machine '$MACHINE' in every member, got '$machines'" >&2; exit 1; }

# The runtime links the archive into a shared library, and the Android loader
# rejects text relocations from API 23 on. libffi's assembly is where one would
# come from, so link every member.
SHARED="$BUILD_DIR/libffi-check.so"
$CC_CMD -shared -Wl,--whole-archive "$LIB" -Wl,--no-whole-archive -Wl,-z,text -Wl,-z,defs \
    -Wl,-z,max-page-size=16384 -o "$SHARED"
if "$READELF" -d "$SHARED" | grep -q TEXTREL; then
    echo "The archive needs text relocations" >&2
    exit 1
fi

SMOKE="$BUILD_DIR/smoke"
$CC_CMD -Werror -static -I"$OUT_DIR/include" "$ROOT_DIR/tests/smoke.c" "$LIB" -o "$SMOKE"

ran="linked"
if [ -n "${SMOKE_RUNNER:-}" ]; then
    $SMOKE_RUNNER "$SMOKE"
    ran="linked and ran ($SMOKE_RUNNER)"
elif [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ]; then
    case "$VARIANT" in
        x86|x86_64) "$SMOKE"; ran="linked and ran" ;;
    esac
fi

echo "    machine $machines, API $ANDROID_API, no text relocations, smoke test $ran"
echo "    -> $OUT_DIR"
