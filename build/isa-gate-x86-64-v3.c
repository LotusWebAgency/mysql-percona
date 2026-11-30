/* x86-64-v3 gate for the -v3 images' executables (mysqld and the clients).
 *
 * A v3 build is compiled with -march=x86-64-v3 and dies with SIGILL, at some
 * arbitrary point, on a CPU without AVX2/BMI/FMA. This check exits 127 with a
 * message that names the fix instead. glibc 2.44 no longer enforces the
 * ISA-needed GNU property, so the loader would not refuse the binary.
 *
 * It sits in .preinit_array, not in a constructor: mysqld links ~70 bundled
 * abseil/protobuf shared libraries built with the same v3 flags, and glibc runs
 * their initializers before any constructor of the executable, but after its
 * preinit functions. (None of them has IFUNC relocations, which would run even
 * earlier; tests/uarch.sh would catch it.) Preinit runs after libc's early
 * init, so write() and _exit() are safe.
 *
 * It is compiled on its own with the baseline flags and joins only executable
 * links (server-cmake.sh), so neither PGO nor LTO can inline or drop it.
 * stage.sh asserts the marker string is in every v3 executable and in no
 * baseline one; tests/uarch.sh proves the refusal on an emulated CPU without
 * AVX2. Adapted from lotuswebagency/php.
 */
#include <unistd.h>

#define ISA_GATE_MESSAGE \
	"mysql-percona: this build requires an x86-64-v3 CPU (AVX2, BMI1/2, FMA); this CPU does not support it. " \
	"Use the image tag without the -v3 suffix.\n"

__attribute__((used, noinline))
static void mysql_percona_isa_gate(void)
{
	__builtin_cpu_init();
	if (!__builtin_cpu_supports("x86-64-v3")) {
		static const char message[] = ISA_GATE_MESSAGE;
		ssize_t ignored = write(2, message, sizeof(message) - 1);
		(void)ignored;
		_exit(127);
	}
}

__attribute__((section(".preinit_array"), used))
static void (*mysql_percona_isa_gate_entry)(void) = mysql_percona_isa_gate;
