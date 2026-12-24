#!/usr/bin/env bash
# Fail if the C core gains memory that every caller shares: a writable global or `static` variable,
# or a call to a libc function that keeps one. Linux only (it reads ELF symbols); takes seconds.
#
# Why. Two threads that each use their own Cyrinx objects can only race through such memory. The
# thread sanitizer finds a race only if two tests happen to touch it at the same moment, and it is
# slow, so a pull request's checks run it over just the tests that start threads or share an object
# with another test. For the others this check looks for the memory itself. It does not prove that
# there is no race: it reads names, not how an allowed variable is used, and it does not compile the
# Accelerate path or the Apple audio bridge. The whole suite still runs under the thread sanitizer
# after a merge.
#
# To add an entry to `allowed`, say here why it is safe:
#   g_crc32_table, g_crc32_ready, g_crc32_init_lock  a table filled once, under the lock, before an
#                  atomic flag says it is ready
#   last_reply_ms  NOT safe: sessions share one reply timer. Kept only until that is fixed.
set -euo pipefail
cd "$(dirname "$0")/.."
[ "$(uname)" = Linux ] || { echo "$0 runs on Linux only" >&2; exit 2; }

allowed='cyrinx_bulk.o g_crc32_init_lock
cyrinx_bulk.o g_crc32_ready
cyrinx_bulk.o g_crc32_table
cyrinx.o cyrinx_ingest_frame.last_reply_ms'
stateful='asctime|ctime|drand48|gmtime|lgamma|lgammaf|localtime|rand|random|setlocale|srand|strerror|strtok'

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# shared <objects>: print "<object> <symbol>" for everything writable, and each stateful call.
# Without position-independent code, constant tables of pointers are read-only like any constant.
compile() {
    clang -std=c11 -O1 -fno-pic -Dkiss_fft_scalar=double -ISources/CCyrinx -ISources/CCyrinx/include \
        -ISources/CCyrinx/kissfft -c "$1" -o "$work/$(basename "$1" .c).o"
}
shared() {
    for object in "$@"; do
        nm "$object" | awk -v object="$(basename "$object")" -v stateful="^($stateful)\$" '
            $(NF - 1) ~ /^[bBdDCuV]$/ { print object, $NF }
            $(NF - 1) == "U" && $NF ~ stateful { print object, $NF }'
    done
}

# The check must see a hidden counter and a stateful call, and must not object to constants.
cat >"$work/control.c" <<'EOF'
#include <stdlib.h>
static const char *const names[] = {"a", "b"};
__attribute__((weak)) int weak_control;
int control(int i) {
    static int calls;
    return ++calls + rand() + names[i & 1][0];
}
EOF
compile "$work/control.c"
found="$(shared "$work/control.o" | sort | tr '\n' ' ')"
if [ "$found" != "control.o control.calls control.o rand control.o weak_control " ]; then
    echo "self-check failed: found '$found'" >&2
    exit 1
fi
rm "$work/control.o"

find Sources/CCyrinx -name '*.c' | sort >"$work/sources"
count="$(wc -l <"$work/sources")"
while IFS= read -r source; do
    compile "$source"
done <"$work/sources"
# Objects are named after their files, so two files of one name would hide each other.
[ "$(find "$work" -name '*.o' | wc -l)" -eq "$count" ] || { echo "two C files share a name" >&2; exit 1; }
shared "$work"/*.o | sort >"$work/found"
if ! diff <(echo "$allowed" | sort) "$work/found" >"$work/diff"; then
    echo "memory shared by every caller of the C core changed (< no longer there, > new):" >&2
    grep '^[<>]' "$work/diff" >&2
    echo "keep state in the object the caller owns, or see the list in $0" >&2
    exit 1
fi
echo "$count C files: no shared writable memory beyond the $(wc -l <"$work/found") listed variables"
