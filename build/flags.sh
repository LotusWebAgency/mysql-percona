# Sourced: exports the compiler, compile and link flags for one uarch.
# Compilers are called by their real path: ccache resolves the /usr/local/bin
# symlinks to Wolfi's openssf wrapper script, which then execs a binary that
# does not exist. The hardening is set explicitly instead: GCC's -fhardened set,
# spelled out, without _GLIBCXX_ASSERTIONS. It bounds-checks only libstdc++
# containers, which MySQL's parser, strings and buffers mostly don't use, and
# cost ~4% TPS with the rest (sysbench, 2026-11-25). Zeroed locals stay: an
# authenticated SQL user reading uninitialized memory is the realistic threat.
# FORTIFY goes in separately (FORTIFY_FLAGS): MySQL prepends its own
# -D_FORTIFY_SOURCE=2 to the per-build-type flags, which come after CFLAGS on
# the command line, so the override has to sit in those flags (server-cmake.sh).
# -fno-plt (calls bind through the GOT, already read-only under -z now) and
# -fno-semantic-interposition (nothing interposes symbols inside our own
# libraries) let calls inline and skip a jump; with -O3 they are +6.5-11% TPS.
# Wolfi's gcc defaults to -mtune=sapphirerapids (arm64 neoverse-v2), so -march
# and -mtune are always explicit.
case "$(uname -m):${1:-baseline}" in
  x86_64:baseline)  isa="-march=x86-64-v2 -mtune=generic";  cfi="-fcf-protection=full"; cetld="-Wl,-z,cet-report=error" ;;
  x86_64:v3)        isa="-march=x86-64-v3 -mtune=generic";  cfi="-fcf-protection=full"; cetld="-Wl,-z,cet-report=error" ;;
  aarch64:baseline) isa="-march=armv8-a -mtune=generic";    cfi="-mbranch-protection=standard" ;;
  aarch64:v3)       isa="-march=armv9-a -mtune=neoverse-v2"; cfi="-mbranch-protection=standard" ;;
  *) echo "flags.sh: unsupported $(uname -m):${1:-}" >&2; return 1 ;;
esac
export CC=/usr/bin/gcc CXX=/usr/bin/g++
hardening="-fno-plt -fno-semantic-interposition -fstack-protector-strong -fstack-clash-protection ${cfi} -ftrivial-auto-var-init=zero"
export CFLAGS="${isa} ${hardening}"
export CXXFLAGS="${isa} ${hardening}"
export FORTIFY_FLAGS="-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3"
export LDFLAGS="-Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack ${cetld:-}"
