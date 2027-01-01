// Preloaded into Wine by WINE_PRELOAD. Windows turns AMX on when a program first uses it.
// Linux wants to be asked, and Wine doesn't ask, so the Windows speech library dies on its
// first AMX instruction. This makes the request the library's Linux build makes for itself.
// Processors without AMX refuse it, which changes nothing.
#define _GNU_SOURCE
#include <sys/syscall.h>
#include <unistd.h>

__attribute__((constructor)) static void allow_amx(void) {
    syscall(SYS_arch_prctl, 0x1023 /* ARCH_REQ_XCOMP_PERM */, 18 /* XTILEDATA */);
}
