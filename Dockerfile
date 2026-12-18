# Build environment for the PowerPC VLE toolchain.
#
# Debian bookworm (glibc 2.36, GCC 12). GCC 4.9 predates GCC 12 by eight
# years: build.sh compiles it as C++98 and works around the other differences.
#
# texinfo is left out on purpose: without makeinfo, the 2014-2017 sources skip
# rebuilding their manuals, which newer texinfo versions reject.
FROM debian:bookworm

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential bison flex m4 patch autotools-dev \
        curl ca-certificates xz-utils bzip2 file \
        zlib1g-dev libexpat1-dev libncurses-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /work
COPY build.sh sources.txt patches.txt /work/
COPY reference /work/reference
COPY scripts /work/scripts

# Mount a directory on /out to receive the toolchain tarball and the sources.
# Optional mounts: /cache to reuse source downloads; /work/build and
# /opt/rbs/toolchain to resume a failed build or continue it in another
# container (see build.sh). Arguments to `docker run` select build stages.
ENTRYPOINT ["/work/build.sh"]
