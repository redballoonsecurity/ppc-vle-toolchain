#!/usr/bin/env bash
# Check an installed powerpc-eabivle toolchain. Needs only bash, coreutils and
# the toolchain, so it can run both in the build container and in a clean
# runtime image.
#
# There's no simulator that runs VLE code, so the checks compile and link
# programs and inspect the result: VLE multilibs must produce VLE code (and
# -mno-vle ones Book E code) in both the program and the libraries linked in.
#
# usage: check.sh <toolchain prefix>
set -euo pipefail

PREFIX=${1:?usage: check.sh <toolchain prefix>}
HERE=$(cd "$(dirname "$0")" && pwd)
REFERENCE=$HERE/../reference/multilib.txt
T=$PREFIX/bin/powerpc-eabivle
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"
failures=0

pass() { printf 'ok    %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; failures=$((failures + 1)); }

"$T-gcc" --version | head -1
"$T-ld" --version | head -1
if [[ -x "$T-gdb" ]]; then "$T-gdb" --version | head -1; fi

# 1. The expected multilibs (37 entries: e200z0 to e200z7, with hardware
#    floating point, SPE and Book E variants), so a change to the patches
#    can't drop one unnoticed.
if diff -u "$REFERENCE" <("$T-gcc" -print-multi-lib) > "$TMP/multilib.diff"; then
    pass "multilib list matches reference/multilib.txt ($(wc -l < "$REFERENCE") entries)"
else
    fail "multilib list differs from reference/multilib.txt:"
    cat "$TMP/multilib.diff"
fi

# 2. Compile and link programs for several multilibs, with newlib and
#    newlib-nano, and check the code is VLE (or Book E).
cat > "$TMP/hello.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(void) {
    volatile double a = 1.5, b = 2.25;
    char *p = malloc(32);
    snprintf(p, 32, "%d %lld", (int)(a * b * 100), 123456789012LL);
    printf("hello %s\n", p);
    int empty = strcmp(p, "") == 0;
    free(p);
    return empty;
}
EOF
cat > "$TMP/hello.cpp" <<'EOF'
#include <cstdio>
#include <stdexcept>
#include <string>
#include <vector>
int main() {
    std::vector<std::string> v;
    v.push_back("hello");
    v.push_back("c++");
    try {
        throw std::runtime_error(v[0] + " " + v[1]);
    } catch (const std::exception &e) {
        std::printf("%s\n", e.what());
    }
    return 0;
}
EOF

# The instruction set of a function in a linked program: "vle" if its first
# instructions are VLE ones (e_*, se_*), "booke" otherwise. The function is
# found by address, since objdump labels it with only one of its names
# (newlib-nano's printf is also iprintf).
isa_of() {  # $1: elf, $2: function
    local addr code
    addr=$("$T-nm" "$1" | awk -v f="$2" '$3 == f && $2 ~ /^[Tt]$/ {print $1; exit}')
    [[ -n "$addr" ]] || { echo "missing"; return; }
    code=$("$T-objdump" -d --start-address=0x$addr --stop-address=$((16#$addr + 32)) "$1")
    if grep -qE $'\t(e|se)_' <<< "$code"; then
        echo "vle"
    else
        echo "booke"
    fi
}

# $1: description, $2: elf, $3: expected ISA, rest: functions to check
check_isa() {
    local desc=$1 elf=$2 want=$3 f got bad=""
    shift 3
    for f in "$@"; do
        got=$(isa_of "$elf" "$f")
        [[ "$got" == "$want" ]] || bad+=" $f=$got"
    done
    if [[ -z "$bad" ]]; then
        pass "$desc: $want code in $*"
    else
        fail "$desc: expected $want code:$bad"
    fi
}

MULTILIBS=(
    ""
    "-mcpu=e200z2"
    "-mcpu=e200z4"
    "-mcpu=e200z4 -mhard-float"
    "-mcpu=e200z4 -mspe"
    "-mcpu=e200z7 -mhard-float -mspe"
    "-mcpu=e200z4 -mno-vle"
    "-mcpu=e200z6 -mhard-float -mno-vle"
)

for flags in "${MULTILIBS[@]}"; do
    want=vle
    [[ "$flags" == *-mno-vle* ]] && want=booke
    dir=$("$T-gcc" $flags -print-multi-directory)
    for specs in "--specs=nosys.specs" "--specs=nano.specs --specs=nosys.specs" \
                 "--specs=semihost.specs"; do
        desc="C   [${flags:-default} $specs] ($dir)"
        # shellcheck disable=SC2086
        if "$T-gcc" $flags $specs -O2 "$TMP/hello.c" -o "$TMP/hello.elf" 2> "$TMP/err"; then
            pass "$desc: compiles and links"
        else
            fail "$desc: build failed"; head -5 "$TMP/err"; continue
        fi
        check_isa "$desc" "$TMP/hello.elf" $want main malloc printf memcpy
    done
    desc="C++ [${flags:-default}] ($dir)"
    # shellcheck disable=SC2086
    if "$T-g++" $flags --specs=nosys.specs -O2 "$TMP/hello.cpp" -o "$TMP/hello-cpp.elf" \
            2> "$TMP/err"; then
        pass "$desc: compiles and links"
        check_isa "$desc" "$TMP/hello-cpp.elf" $want main __cxa_throw
    else
        fail "$desc: build failed"; head -5 "$TMP/err"
    fi
done

# newlib-nano must compile against the nano newlib.h (its struct _reent is
# smaller) and link libc_nano.a, with and without
# --sysroot=<toolchain>/powerpc-eabivle/newlib.
for sysroot in "" "--sysroot=$PREFIX/powerpc-eabivle/newlib"; do
    desc="newlib-nano${sysroot:+ with --sysroot=<toolchain>/powerpc-eabivle/newlib}"
    # shellcheck disable=SC2086
    "$T-gcc" $sysroot --specs=nano.specs --specs=nosys.specs -O2 "$TMP/hello.c" \
        -o "$TMP/nano.elf" -Wl,-Map="$TMP/nano.map" 2> /dev/null
    # shellcheck disable=SC2086
    if grep -q '_REENT_SMALL' <<< "$("$T-gcc" $sysroot --specs=nano.specs -dM -E \
            -include newlib.h - < /dev/null)" \
       && grep -q 'libc_nano\.a' "$TMP/nano.map"; then
        pass "$desc: nano newlib.h and libc_nano.a"
    else
        fail "$desc: --specs=nano.specs didn't use the nano newlib.h and libc_nano.a"
    fi
done

# C++ with newlib-nano links libstdc++_nano.a, built without exceptions: its
# std::__throw_* functions abort instead of throwing.
if "$T-g++" --specs=nano.specs --specs=nosys.specs -O2 "$TMP/hello.cpp" \
        -o "$TMP/nano-cpp.elf" -Wl,-Map="$TMP/nano-cpp.map" 2> "$TMP/err" \
   && grep -q 'libstdc++_nano\.a' "$TMP/nano-cpp.map"; then
    pass "C++ with newlib-nano links libstdc++_nano.a"
else
    fail "C++ with newlib-nano:"; head -5 "$TMP/err"
fi

# VLE code sections carry SHF_PPC_VLE (objdump shows "VLE"), which is what
# disassemblers use to detect VLE.
"$T-gcc" -mcpu=e200z4 -O2 -c "$TMP/hello.c" -o "$TMP/hello.o"
if "$T-objdump" -h "$TMP/hello.o" | grep -A1 ' \.text' | grep -q VLE; then
    pass "VLE objects have VLE code sections"
else
    fail "no VLE flag on the code sections of a VLE object:"
    "$T-objdump" -h "$TMP/hello.o"
fi

# Projects can also link with --sysroot=<toolchain>/powerpc-eabivle/newlib.
if "$T-gcc" --sysroot="$PREFIX/powerpc-eabivle/newlib" -mcpu=e200z4 \
        --specs=nano.specs --specs=nosys.specs -O2 "$TMP/hello.c" -o "$TMP/sysroot.elf" \
        2> "$TMP/err"; then
    pass "links with --sysroot=<toolchain>/powerpc-eabivle/newlib"
else
    fail "link with --sysroot=<toolchain>/powerpc-eabivle/newlib failed"; head -5 "$TMP/err"
fi

# 3. The assembler and objdump handle VLE instructions on their own
#    (`as -mvle`, outside the compiler driver).
cat > "$TMP/vle.s" <<'EOF'
    .section .text, "axv"
    .globl f
f:
    e_li    %r3, 0x1234
    e_add16i %r3, %r3, 1
    se_add  %r3, %r4
    e_bl    f
    se_blr
EOF
if "$T-as" -mvle "$TMP/vle.s" -o "$TMP/vle.o" 2> "$TMP/err" \
   && dis=$("$T-objdump" -d "$TMP/vle.o") \
   && grep -q 'e_add16i' <<< "$dis" && grep -q 'se_blr' <<< "$dis"; then
    pass "as -mvle assembles VLE, objdump disassembles it"
else
    fail "VLE assembly/disassembly:"; cat "$TMP/err"; echo "${dis:-}"
fi

# 4. LTO goes through the linker plugin; Graphite needs isl and CLooG.
if "$T-gcc" -flto -O2 --specs=nosys.specs "$TMP/hello.c" -o "$TMP/lto.elf" 2> "$TMP/err"; then
    pass "LTO build links"
else
    fail "LTO build failed"; cat "$TMP/err"
fi
cat > "$TMP/loop.c" <<'EOF'
double a[64][64], b[64][64];
void f(void) {
    for (int j = 0; j < 64; j++)
        for (int i = 0; i < 64; i++)
            a[i][j] += b[i][j];
}
EOF
if "$T-gcc" -std=c99 -O2 -floop-interchange -c "$TMP/loop.c" -o "$TMP/loop.o" 2> "$TMP/err"; then
    pass "Graphite (-floop-interchange) works"
else
    fail "Graphite:"; cat "$TMP/err"
fi

# 5. GDB knows VLE and reads VLE programs.
if [[ -x "$T-gdb" ]]; then
    if out=$("$T-gdb" -nx -batch -ex 'file '"$TMP/sysroot.elf" -ex 'x/3i main' 2>&1) \
       && grep -qE '(e|se)_' <<< "$out"; then
        pass "gdb disassembles VLE code"
    else
        fail "gdb could not disassemble a VLE program:"; echo "$out"
    fi
else
    fail "no $T-gdb"
fi

echo
if (( failures )); then
    echo "$failures check(s) failed"
    exit 1
fi
echo "all checks passed"
