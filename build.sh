#!/usr/bin/env bash
# Build the GNU toolchain for PowerPC VLE (powerpc-eabivle, e200 cores)
# from a source package that is public, without sign-in:
# GCC 4.9.4 for e200 cores, release 2017.R1 Update 2.
#
# Produces, in $OUT_DIR:
#   gcc-<VERSION>-powerpc-eabivle-<arch>-linux.tar.xz   the toolchain
#   sources/                                           the source package (GPL)
#
# The toolchain installs to $PREFIX, but it is relocatable: it can be extracted
# anywhere.
#
# The package holds the upstream tarballs and the e200 patches, but not the
# script they were built with. This script applies the patches in the order
# listed in patches.txt and builds GCC with 37 multilibs
# (reference/multilib.txt), newlib and newlib-nano.
#
# Stages (ALL_STAGES below): binutils, a bootstrap GCC (C only), newlib,
# newlib-nano, the final GCC (C/C++, libgcc, libstdc++), libstdc++ again
# against newlib-nano, installing the nano libraries, stripping the target
# libraries' debug info, and GDB. Then packaging and scripts/check.sh.
#
# usage: build.sh              the whole build, then package and check
#        build.sh <stage> ...  only these stages ("package" and "run_checks"
#                              are also accepted); CI uses this to split the
#                              build into jobs
#
# Each finished stage leaves a stamp in $BUILD/.stamps and is skipped by later
# runs. To resume a failed build instead of starting over, keep $BUILD and the
# install directory between runs:
#   docker run --rm -v vle-build:/work/build -v vle-prefix:/opt/rbs/toolchain ...
# A stage that failed part way restarts from the beginning of that stage.
set -euo pipefail

VERSION=4.9.4
SRC_RELEASE=2017.R1-UP2
TARGET=powerpc-eabivle
NAME=gcc-$VERSION-$TARGET
PREFIX=${PREFIX:-/opt/rbs/toolchain/$NAME}
ARCH=$(uname -m)
JOBS=${JOBS:-$(nproc)}
PKGVERSION="$SRC_RELEASE source build"

WORK=${WORK:-/work}
CACHE=${CACHE:-/cache}      # optional: reused source downloads
OUT_DIR=${OUT_DIR:-/out}
SRC=$WORK/src
BUILD=$WORK/build
NANO_PREFIX=$BUILD/nano-install
STAMPS=$BUILD/.stamps

# The source package, and the versions inside it.
SRC_TAR=S32DS_PA_2017.R1_UP2_GCC.tar
PKG_DIR=$SRC/ELe200
BINUTILS_SRC=$SRC/binutils-2.28
GCC_SRC=$SRC/gcc-4.9.4
NEWLIB_SRC=$SRC/newlib-2.2.0
GDB_SRC=$SRC/gdb-7.8.2
# GCC's prerequisites, built in-tree so the compiler doesn't depend on host
# libraries. isl and CLooG enable Graphite (-floop-*).
GCC_PREREQS=(gmp-4.3.2.tar.gz mpfr-3.0.1.tar.gz mpc-0.9.tar.gz isl-0.12.2.tar.bz2
             cloog-0.18.4.tar.gz)

# Host compiler flags. These 2014-2017 sources predate the GCC 12 of the build
# image: GCC 4.9 is written in C++98 (C++17, GCC 12's default, rejects some of
# it), and older C code relies on -fcommon (the default until GCC 10). The
# host programs link libstdc++ and libgcc statically, so they only need glibc.
HOST_CFLAGS="-O2 -fcommon"
HOST_CXXFLAGS="-O2 -std=gnu++98"
HOST_LDFLAGS="-static-libstdc++ -static-libgcc"
host_env() {
    env CFLAGS="$HOST_CFLAGS" CXXFLAGS="$HOST_CXXFLAGS" LDFLAGS="$HOST_LDFLAGS" "$@"
}

# Flags for the target libraries (built without debug info, see
# strip_target_libs):
# - newlib and libgloss, full and nano: size-optimized, with a section per
#   function and per variable, so the linker can drop what a program doesn't
#   use (--gc-sections);
# - libgcc and libstdc++: GCC's default -O2 (libstdc++ adds per-function
#   sections itself);
# - libstdc++ for newlib-nano: C++ size-optimized and without exceptions (its
#   std::__throw_* functions abort), like the nano libstdc++ of Arm's
#   toolchains.
NEWLIB_FLAGS="-Os -ffunction-sections -fdata-sections"
GCC_TARGET_FLAGS="-O2"
GCC_TARGET_CXXFLAGS="-O2"
NANO_LIBSTDCXX_FLAGS="-Os -fno-exceptions"

# The patches change some texinfo manuals. MAKEINFO=true skips rebuilding them
# (the image has no texinfo; newer versions reject these manuals anyway).
MAKE=(make MAKEINFO=true)

log() { printf '\n==> [%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# Remove a finished build tree: a full build needs a lot of disk otherwise.
# Leave it first: GDB aborts when started from a deleted directory.
done_with() { cd "$WORK"; rm -rf "$1"; }

# Run a stage unless an earlier run already finished it.
stage() {
    if [[ -e "$STAMPS/$1" ]]; then
        log "$1: done in an earlier run, skipping"
        return
    fi
    "$1"
    mkdir -p "$STAMPS"
    touch "$STAMPS/$1"
}

fetch_sources() {
    log "Fetching sources"
    mkdir -p "$CACHE" "$SRC"
    local name sha url
    while read -r name sha url; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        if ! echo "$sha  $CACHE/$name" | sha256sum -c --quiet - 2>/dev/null; then
            echo "downloading $name"
            curl -fsSL --retry 5 --retry-delay 10 -o "$CACHE/$name.part" "$url"
            mv "$CACHE/$name.part" "$CACHE/$name"
            echo "$sha  $CACHE/$name" | sha256sum -c -
        fi
    done < "$WORK/sources.txt"
}

# Apply the e200 patches to one source tree, in patches.txt order. A patch that
# doesn't apply cleanly stops the build.
# $1: tree name in patches.txt, $2: source directory
apply_patches() {
    local tree=$1 dir=$2 t p n=0
    while read -r t p; do
        [[ -z "$t" || "$t" == \#* || "$t" != "$tree" ]] && continue
        patch -d "$dir" -p1 --forward --batch --quiet --no-backup-if-mismatch \
            < "$PKG_DIR/patches_applied/$p"
        n=$((n + 1))
    done < "$WORK/patches.txt"
    echo "$tree: applied $n patches"
}

extract_sources() {
    log "Extracting sources"
    rm -rf "$PKG_DIR" "$BINUTILS_SRC" "$GCC_SRC" "$NEWLIB_SRC" "$GDB_SRC"
    local t
    local tarballs=(binutils-2.28.tar.bz2 gcc-4.9.4.tar.bz2 newlib-2.2.0.tar.gz
                    gdb-7.8.2.tar.gz "${GCC_PREREQS[@]}")
    tar -C "$SRC" -xf "$CACHE/$SRC_TAR" ELe200/patches_applied \
        "${tarballs[@]/#/ELe200/}"
    for t in binutils-2.28.tar.bz2 gcc-4.9.4.tar.bz2 newlib-2.2.0.tar.gz gdb-7.8.2.tar.gz; do
        tar -C "$SRC" -xf "$PKG_DIR/$t"
    done
    apply_patches binutils "$BINUTILS_SRC"
    apply_patches gcc "$GCC_SRC"
    apply_patches newlib "$NEWLIB_SRC"
    apply_patches gdb "$GDB_SRC"

    local p dir
    for p in "${GCC_PREREQS[@]}"; do
        dir=${p%.tar.*}
        tar -C "$GCC_SRC" -xf "$PKG_DIR/$p"
        ln -sfn "$dir" "$GCC_SRC/${dir%%-*}"
        # Their config.guess and config.sub (2009-2013) don't know aarch64
        # hosts. Use Debian's current ones (from autotools-dev).
        find "$GCC_SRC/$dir" -name config.guess -exec cp /usr/share/misc/config.guess {} \;
        find "$GCC_SRC/$dir" -name config.sub -exec cp /usr/share/misc/config.sub {} \;
    done
    # The tarballs are big; only the extracted trees are needed from here on.
    rm -f "$PKG_DIR"/*.tar.*
}

build_binutils() {
    log "binutils"
    rm -rf "$BUILD/binutils"
    mkdir -p "$BUILD/binutils" && cd "$BUILD/binutils"
    # ld needs a sysroot to accept GCC's --sysroot (see configure_gcc).
    host_env "$BINUTILS_SRC/configure" --target=$TARGET --prefix="$PREFIX" \
        --with-pkgversion="$PKGVERSION" --with-sysroot="$PREFIX/$TARGET" \
        --enable-plugins --disable-nls --disable-werror \
        --disable-gdb --disable-sim --disable-gold
    "${MAKE[@]}" -j"$JOBS"
    "${MAKE[@]}" install-strip
    done_with "$BUILD/binutils"
}

# A C-only compiler with no libc, used to build newlib. Its default CPU must
# be the final compiler's (e200z0), since newlib's default multilib is built
# with no -mcpu option.
build_gcc_bootstrap() {
    log "bootstrap GCC"
    rm -rf "$BUILD/gcc1" "$BUILD/gcc1-install"
    mkdir -p "$BUILD/gcc1" && cd "$BUILD/gcc1"
    host_env "$GCC_SRC/configure" --target=$TARGET --prefix="$BUILD/gcc1-install" \
        --with-pkgversion="$PKGVERSION" --with-cpu=e200z0 \
        --enable-languages=c --without-headers --with-newlib \
        --disable-shared --disable-threads --disable-decimal-float \
        --disable-libssp --disable-nls --disable-lto \
        --with-as="$PREFIX/bin/$TARGET-as" --with-ld="$PREFIX/bin/$TARGET-ld"
    "${MAKE[@]}" -j"$JOBS" all-gcc
    "${MAKE[@]}" install-gcc
}

# $1: build dir, $2: prefix, rest: extra configure options
build_newlib() {
    local dir=$1 prefix=$2
    shift 2
    rm -rf "$dir"
    mkdir -p "$dir" && cd "$dir"
    PATH="$BUILD/gcc1-install/bin:$PATH" \
    CFLAGS_FOR_TARGET="$NEWLIB_FLAGS" \
    "$NEWLIB_SRC/configure" --target=$TARGET --prefix="$prefix" \
        --disable-nls "$@"
    PATH="$BUILD/gcc1-install/bin:$PATH" "${MAKE[@]}" -j"$JOBS"
    PATH="$BUILD/gcc1-install/bin:$PATH" "${MAKE[@]}" install
    done_with "$dir"
}

build_newlib_full() {
    log "newlib"
    # Single-threaded: these bare-metal libraries have no OS to provide locks,
    # so stdio takes none.
    build_newlib "$BUILD/newlib" "$PREFIX" \
        --enable-newlib-io-long-long --enable-newlib-register-fini \
        --disable-newlib-multithread
}

build_newlib_nano() {
    log "newlib-nano"
    # newlib-nano's usual size-reducing options, on top of the full newlib's.
    build_newlib "$BUILD/newlib-nano" "$NANO_PREFIX" \
        --enable-newlib-io-long-long --enable-newlib-register-fini \
        --disable-newlib-multithread \
        --enable-newlib-reent-small \
        --enable-newlib-nano-malloc \
        --enable-lite-exit \
        --enable-newlib-global-atexit \
        --enable-newlib-nano-formatted-io \
        --disable-newlib-fvwrite-in-streamio \
        --disable-newlib-fseek-optimization \
        --disable-newlib-wide-orient \
        --disable-newlib-unbuf-stream-opt
}

# $1: build dir, $2: prefix, rest: extra configure options
#
# C and C++, with the GCC prerequisites in-tree.
#
# - The sysroot is the target directory under the prefix: newlib-nano's
#   nano.specs finds its headers through it (-isystem =/include/newlib-nano).
#   GCC relocates it with the toolchain.
# - --with-headers=yes says newlib's headers are there. Without it,
#   --with-newlib builds libgcc without libc (inhibit_libc): no __eprintf, and
#   a libgcov that can't write profiling data. They are in <sysroot>/include,
#   where newlib installs them, rather than GCC's default <sysroot>/usr/include.
# - GCC is configured as ../src_gcc/configure: the source paths end up in the
#   target libraries (__FILE__ in libstdc++'s debug mode messages), and this
#   keeps them short and independent of the source directory's name.
configure_gcc() {
    local dir=$1 prefix=$2
    shift 2
    rm -rf "$dir"
    mkdir -p "$dir" && cd "$dir"
    ln -sfn "$GCC_SRC" ../src_gcc
    CFLAGS_FOR_TARGET="$GCC_TARGET_FLAGS" CXXFLAGS_FOR_TARGET="$GCC_TARGET_CXXFLAGS" \
    host_env ../src_gcc/configure --target=$TARGET --prefix="$prefix" \
        --with-pkgversion="$PKGVERSION" --with-sysroot="$prefix/$TARGET" \
        --with-cpu=e200z0 --enable-languages=c,c++ \
        --disable-shared --disable-threads --disable-decimal-float \
        --with-gnu-as --with-gnu-ld --with-newlib --with-headers=yes \
        --with-native-system-header-dir=/include \
        --disable-libstdcxx-pch --disable-libssp --disable-libmudflap \
        --disable-libstdcxx-verbose --disable-nls \
        --enable-cloog-backend=isl "$@"
}

build_gcc_final() {
    log "final GCC"
    configure_gcc "$BUILD/gcc2" "$PREFIX"
    "${MAKE[@]}" -j"$JOBS"
    "${MAKE[@]}" install-strip
    done_with "$BUILD/gcc2"
    done_with "$BUILD/gcc1"
    done_with "$BUILD/gcc1-install"
}

# libstdc++ built against the newlib-nano headers, for libstdc++_nano.a, which
# C++ programs linked with nano.specs use. GCC finds the nano headers and
# libraries because they are installed under its prefix.
build_libstdcxx_nano() {
    log "libstdc++ for newlib-nano"
    GCC_TARGET_CXXFLAGS=$NANO_LIBSTDCXX_FLAGS configure_gcc "$BUILD/gcc3" "$NANO_PREFIX" \
        --with-as="$PREFIX/bin/$TARGET-as" --with-ld="$PREFIX/bin/$TARGET-ld"
    "${MAKE[@]}" -j"$JOBS" all-gcc
    "${MAKE[@]}" -j"$JOBS" all-target-libgcc
    "${MAKE[@]}" -j"$JOBS" all-target-libstdc++-v3
    "${MAKE[@]}" install-target-libstdc++-v3
    done_with "$BUILD/gcc3"
}

# Install the nano libraries next to the full ones, under the names that
# nano.specs (from the libgloss port, libgloss/ppc_vle) links against.
#
# Also make newlib available under powerpc-eabivle/newlib, for projects that
# link with --sysroot=<toolchain>/powerpc-eabivle/newlib.
install_nano_libs() {
    log "Installing newlib-nano libraries"
    local dir lib
    while IFS=';' read -r dir _; do
        local ldir=$PREFIX/$TARGET/lib/$dir ndir=$NANO_PREFIX/$TARGET/lib/$dir
        for lib in c g m nosys semihost sim stdc++ supc++; do
            if [[ -e "$ndir/lib$lib.a" ]]; then
                cp "$ndir/lib$lib.a" "$ldir/lib${lib}_nano.a"
            fi
        done
    done < <("$PREFIX/bin/$TARGET-gcc" -print-multi-lib)
    mkdir -p "$PREFIX/$TARGET/include/newlib-nano"
    cp "$NANO_PREFIX/$TARGET/include/newlib.h" "$PREFIX/$TARGET/include/newlib-nano/"
    done_with "$NANO_PREFIX"

    # The nano.specs of this libgloss release links the nano libraries but
    # leaves the preprocessor on the full newlib's newlib.h. That one doesn't
    # define _REENT_SMALL, so code compiled with it disagrees with libc_nano.a
    # on the layout of struct _reent (stdin/stdout/stderr, among others). Add
    # the lines that put include/newlib-nano first, as upstream newlib's ARM
    # nano.specs does.
    local specs
    while IFS= read -r -d '' specs; do
        grep -q newlib-nano "$specs" && continue
        awk '{ print }
             /^%rename link_gcc_c_sequence/ {
                 print "%rename cpp_unique_options\t\tnano_cpp_unique_options"
                 print ""
                 print "*cpp_unique_options:"
                 print "-isystem =/include/newlib-nano %(nano_cpp_unique_options)"
             }' "$specs" > "$specs.new"
        mv "$specs.new" "$specs"
    done < <(find "$PREFIX/$TARGET/lib" -name nano.specs -print0)

    mkdir -p "$PREFIX/$TARGET/newlib"
    ln -sfn ../lib "$PREFIX/$TARGET/newlib/lib"
    ln -sfn ../include "$PREFIX/$TARGET/newlib/include"
}

# libgcc's Makefile always compiles with -g. Ship the target libraries without
# debug info, which makes them much smaller; `strip --strip-debug` keeps their
# other symbols.
#
# newlib installs libg.a as a hard link to libc.a. strip rewrites a file with
# several links in place, so two strips running on the two names at once
# corrupt it. Strip each inode once: the other name sees the result.
strip_target_libs() {
    log "Stripping debug info from the target libraries"
    find "$PREFIX/$TARGET/lib" "$PREFIX/lib/gcc/$TARGET" \
        -path "$PREFIX/lib/gcc/$TARGET/*/plugin" -prune -o \
        -type f \( -name '*.a' -o -name '*.o' \) -printf '%i\t%p\0' |
        sort -z -u -t $'\t' -k1,1 | cut -z -f2- |
        xargs -0 -P "$JOBS" -n 16 "$PREFIX/bin/$TARGET-strip" --strip-debug
}

# GDB 7.8.2 with the VLE patches (VLE disassembly and e200 registers). The
# tarball is a combined binutils-gdb tree; only GDB is built from it. No
# Python: GDB 7.8 predates the Python 3 C API that Debian ships. No simulator:
# GDB's PowerPC simulator doesn't run VLE code.
build_gdb() {
    log "GDB"
    rm -rf "$BUILD/gdb"
    mkdir -p "$BUILD/gdb" && cd "$BUILD/gdb"
    host_env "$GDB_SRC/configure" --target=$TARGET --prefix="$PREFIX" \
        --with-pkgversion="$PKGVERSION" \
        --without-python --without-guile --with-expat --enable-tui \
        --disable-nls --disable-werror \
        --disable-binutils --disable-gas --disable-ld --disable-gold \
        --disable-gprof --disable-sim
    "${MAKE[@]}" -j"$JOBS" all-gdb
    "${MAKE[@]}" install-strip-gdb
    done_with "$BUILD/gdb"
}

install_notices() {
    log "Installing license notices"
    local doc=$PREFIX/share/doc/$TARGET
    mkdir -p "$doc"
    cp "$GCC_SRC/COPYING" "$GCC_SRC/COPYING3" "$GCC_SRC/COPYING.LIB" \
       "$GCC_SRC/COPYING3.LIB" "$GCC_SRC/COPYING.RUNTIME" "$doc/"
    cp "$NEWLIB_SRC/COPYING.NEWLIB" "$NEWLIB_SRC/COPYING.LIBGLOSS" "$doc/"
    cp "$WORK/patches.txt" "$doc/"
    cat > "$doc/README" <<EOF
GNU toolchain for PowerPC VLE (powerpc-eabivle, e200 cores): GCC $VERSION,
binutils 2.28, newlib 2.2.0 and GDB 7.8.2, with the e200 patches, built from the
public source package for e200 cores, release $SRC_RELEASE
($SRC_TAR).

The complete corresponding source code is attached to the release that this
build came from; patches.txt lists the order the patches were applied in.
GCC, binutils and GDB are under the GNU GPL (see COPYING3); the GCC runtime
libraries are covered by the GCC Runtime Library Exception (COPYING.RUNTIME);
newlib and libgloss are under the licenses in COPYING.NEWLIB and
COPYING.LIBGLOSS.
EOF
}

package() {
    log "Packaging"
    mkdir -p "$OUT_DIR/sources"
    local tarball=$OUT_DIR/$NAME-$ARCH-linux.tar.xz
    tar -C "$(dirname "$PREFIX")" -cf - "$NAME" | xz -T0 -6 > "$tarball"
    local name sha url
    while read -r name sha url; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        cp "$CACHE/$name" "$OUT_DIR/sources/"
    done < "$WORK/sources.txt"
    # The container runs as root; OUT_OWNER=uid:gid hands the files back.
    if [[ -n "${OUT_OWNER:-}" ]]; then
        chown -R "$OUT_OWNER" "$OUT_DIR"
    fi
    ls -la "$OUT_DIR" "$OUT_DIR/sources"
}

run_checks() {
    log "Checking the toolchain"
    "$WORK/scripts/check.sh" "$PREFIX"
}

# The full build, in order. CI runs it in several jobs, a few stages each, so
# each job fits in the runners' time limit (see .github/workflows/build.yml).
ALL_STAGES=(
    build_binutils build_gcc_bootstrap build_newlib_full build_newlib_nano
    build_gcc_final build_libstdcxx_nano install_nano_libs strip_target_libs
    build_gdb
)

# usage: build.sh [stage ...]
# With no arguments, runs every stage, then packages and checks the result.
# With arguments, runs only the named stages (and "package" / "run_checks").
main() {
    export PATH="$PREFIX/bin:$PATH"
    mkdir -p "$BUILD"
    local s
    for s in "$@"; do
        if ! declare -F "$s" > /dev/null; then
            echo "unknown stage: $s (stages: ${ALL_STAGES[*]} package run_checks)" >&2
            exit 2
        fi
    done
    fetch_sources
    extract_sources
    if (( $# )); then
        for s in "$@"; do
            case $s in
                package|run_checks) install_notices; "$s" ;;
                *) stage "$s" ;;
            esac
        done
        log "Done: $*"
        return
    fi
    for s in "${ALL_STAGES[@]}"; do
        stage "$s"
    done
    install_notices
    # Package first, so a failed check still leaves the tarball to inspect.
    package
    run_checks
    log "Done"
}

# Sourcing the script (for experiments) defines the stages without running them.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
