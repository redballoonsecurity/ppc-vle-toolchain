#!/usr/bin/env bash
# Install a built toolchain tarball into a clean image and run check.sh
# there. This catches missing runtime libraries.
#
# usage: scripts/test-runtime.sh out/gcc-*-powerpc-eabivle-<arch>-linux.tar.xz [image]
set -euo pipefail

TARBALL=$(realpath "${1:?usage: test-runtime.sh <toolchain tarball> [image]}")
IMAGE=${2:-debian:bookworm-slim}
REPO=$(cd "$(dirname "$0")/.." && pwd)

# Run on the tarball's host architecture (emulated if it isn't this machine's).
case "$TARBALL" in
    *-x86_64-linux.tar.xz) PLATFORM=linux/amd64 ;;
    *-aarch64-linux.tar.xz) PLATFORM=linux/arm64 ;;
    *) echo "error: can't tell the host architecture of $TARBALL" >&2; exit 1 ;;
esac

docker run --rm --platform "$PLATFORM" \
    -v "$TARBALL:/toolchain.tar.xz:ro" \
    -v "$REPO/scripts:/checks/scripts:ro" \
    -v "$REPO/reference:/checks/reference:ro" \
    "$IMAGE" bash -euc '
        apt-get update -qq
        # Runtime libraries for powerpc-eabivle-gdb (README lists them).
        apt-get install -y -qq --no-install-recommends \
            xz-utils libexpat1 libncurses6 libtinfo6 zlib1g > /dev/null
        mkdir -p /opt/rbs/toolchain
        tar -C /opt/rbs/toolchain -xJf /toolchain.tar.xz
        /checks/scripts/check.sh /opt/rbs/toolchain/gcc-*-powerpc-eabivle
    '
