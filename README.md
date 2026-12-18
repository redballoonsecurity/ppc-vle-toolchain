# GNU toolchain for PowerPC VLE, built from source

This repo builds the GNU toolchain for PowerPC VLE (`powerpc-eabivle`, e200
cores: MPC55xx, MPC56xx, MPC57xx) and publishes the result as GitHub releases.
It's built from a public source package, release 2017.R1 Update 2 of GCC
4.9.4 for e200 cores (`S32DS_PA_2017.R1_UP2_GCC.tar`), whose download URL and
checksum are in [`sources.txt`](sources.txt).

## What's in a release

| File | Contents |
| --- | --- |
| `gcc-4.9.4-powerpc-eabivle-x86_64-linux.tar.xz` | toolchain for x86-64 Linux hosts |
| `gcc-4.9.4-powerpc-eabivle-aarch64-linux.tar.xz` | toolchain for arm64 Linux hosts |
| `S32DS_PA_2017.R1_UP2_GCC.tar` | the source package that the toolchain is built from |
| `SHA256SUMS` | checksums of all of the above |

The toolchain contains:

- binutils 2.28, GCC 4.9.4 (C and C++, with LTO and Graphite) and newlib
  2.2.0, with the package's e200 patches (VLE, e200 cores, SPE, LSP);
- 37 multilibs: e200z0 (the default) and e200z2/z3/z4/z6/z7, with hardware
  floating point (`-mhard-float`), SPE (`-mspe`) and Book E (`-mno-vle`)
  variants;
- newlib-nano (`--specs=nano.specs`), with a libstdc++ built without
  exceptions, and the `ppc_vle` libgloss port: `nosys.specs` and
  `semihost.specs`;
- GDB 7.8.2 with the VLE patches (`powerpc-eabivle-gdb`), without Python and
  without a simulator.

The archive extracts to `gcc-4.9.4-powerpc-eabivle/`. It was built for
`/opt/rbs/toolchain/gcc-4.9.4-powerpc-eabivle`, but you can extract it
anywhere.

## Using it

```sh
powerpc-eabivle-gcc -mcpu=e200z4 -mhard-float -O2 -c foo.c          # VLE code
powerpc-eabivle-gcc -mcpu=e200z4 --specs=nano.specs --specs=nosys.specs \
    -O2 foo.c -o foo.elf                                              # link with newlib-nano
powerpc-eabivle-as -mvle foo.s -o foo.o                               # VLE assembly
```

## Host requirements

Built on Debian bookworm. It needs glibc 2.36 or later (Debian 12, Ubuntu
23.04): the build links libstdc++ statically, and bookworm's uses glibc 2.36's
`arc4random`. The compiler and binutils need nothing else.
`powerpc-eabivle-gdb` also needs these Debian packages:

```sh
apt-get install libexpat1 libncurses6 libtinfo6 zlib1g
```

## Building locally

Needs Docker and about 15 GB of free disk.

```sh
docker build -t ppc-vle-builder .
mkdir -p out cache
docker run --rm -e OUT_OWNER="$(id -u):$(id -g)" \
    -v "$PWD/out:/out" -v "$PWD/cache:/cache" ppc-vle-builder
```

- `out/` receives the toolchain tarball and `out/sources/`.
- `cache/` keeps the source download between runs. It's optional.
- `JOBS` (default: all CPUs) sets the parallelism: `docker run -e JOBS=8 ...`.
- `docker run ... ppc-vle-builder <stage> ...` runs only the named stages (see
  `ALL_STAGES` in `build.sh`, plus `package` and `run_checks`). CI uses this
  to split the build into jobs that each fit in GitHub's 6-hour job limit;
  [`scripts/ci-run.sh`](scripts/ci-run.sh) runs stages with the state kept in
  `./state`.
- To make a failed build resumable, keep the build and install directories in
  volumes: add `-v vle-build:/work/build -v vle-prefix:/opt/rbs/toolchain`.
  Each finished stage leaves a stamp, and a rerun skips the stamped stages.
  Delete the volumes (`docker volume rm vle-build vle-prefix`) to start from
  scratch.

The build runs [`scripts/check.sh`](scripts/check.sh) on the result. There's
no simulator that runs VLE code, so it compiles and links C and C++ programs
for several multilibs, with newlib and newlib-nano, and checks that the code
in them, the libraries' included, is VLE (or Book E for `-mno-vle`). It also
checks the multilib list against the expected one
(`reference/multilib.txt`), newlib-nano's headers, linking with
`--sysroot=<toolchain>/powerpc-eabivle/newlib`, VLE assembly, LTO, Graphite
and GDB.
[`scripts/test-runtime.sh`](scripts/test-runtime.sh) runs the same checks on a
release tarball in a clean `debian:bookworm-slim` image.

## Sources and patches

[`sources.txt`](sources.txt) pins the source package by SHA-256. It holds the
upstream tarballs (GCC 4.9.4, binutils 2.28, newlib 2.2.0, GDB 7.8.2, and
GCC's prerequisites gmp 4.3.2, mpfr 3.0.1, mpc 0.9, isl 0.12.2 and CLooG
0.18.4) and the e200 patches, in `ELe200/patches_applied/`.

The package doesn't include the script that applies the patches.
Some patches build on others, so [`patches.txt`](patches.txt) lists an order
in which they all apply.

The target libraries are built with the following options
- newlib single-threaded and with `-Os -ffunction-sections -fdata-sections`
- libstdc++ for newlib-nano with `-Os -fno-exceptions`
- GCC with `--with-headers=yes` (otherwise libgcov can't write profiling data), from
a source directory named `src_gcc` (its path ends up in libstdc++), and
without debug info.

These 2014-2018 sources are built with Debian bookworm's GCC 12: GCC 4.9 as
C++98, older C code with `-fcommon`, and with current `config.guess` and
`config.sub` in GCC's prerequisites, so they build on arm64 hosts.

## Licenses

GCC, binutils and GDB are under the GNU GPL; the GCC runtime libraries are
under the GCC Runtime Library Exception; newlib and libgloss are under the
licenses in their `COPYING.NEWLIB` and `COPYING.LIBGLOSS`. The toolchain
includes these and `patches.txt` in `share/doc/powerpc-eabivle/`. Each release
attaches the complete source package it was built from.
