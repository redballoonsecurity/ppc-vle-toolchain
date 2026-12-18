#!/usr/bin/env bash
# Run build stages in the builder container, keeping the install tree and the
# build directory in ./state so a later CI job can continue from them.
#
# usage: scripts/ci-run.sh [stage ...]     (no stage: the whole build)
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p out cache state/prefix state/build
docker run --rm -e OUT_OWNER="$(id -u):$(id -g)" ${JOBS:+-e JOBS="$JOBS"} \
    -v "$PWD/out:/out" -v "$PWD/cache:/cache" \
    -v "$PWD/state/prefix:/opt/rbs/toolchain" -v "$PWD/state/build:/work/build" \
    ppc-vle-builder "$@"
