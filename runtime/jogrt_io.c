/* POSIX IO helpers referenced by std.io / std.fs (libc builds only).
 * Mirrors seed runtime/jogrt.c for errno, stdin read, binary stdio,
 * dirent d_name access, and mkdir (mode_t width differs by OS). */

#include <dirent.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

int jogrt_errno(void) {
    return errno;
}

/* Hide struct dirent layout from Jog; return NULL when ent is null. */
const char *jogrt_dirent_name(const void *ent) {
    const struct dirent *entry = ent;
    if (!entry) {
        return NULL;
    }
    return entry->d_name;
}

/* Hide mode_t width: always create with 0777 (umask applies). */
int jogrt_mkdir(const char *path) {
    if (!path) {
        return -1;
    }
    return mkdir(path, 0777);
}

intptr_t jogrt_stdin_read(void *buf, size_t cap) {
    if (!buf || cap == 0) {
        return -1;
    }
    if (cap > (size_t)INTPTR_MAX) {
        cap = (size_t)INTPTR_MAX;
    }
    for (;;) {
        ssize_t got = read(0, buf, cap);
        if (got >= 0) {
            return (intptr_t)got;
        }
        if (errno != EINTR) {
            return -1;
        }
    }
}

/* No text-mode translation on POSIX; flush stdout to match seed. */
_Bool jogrt_stdio_binary(void) {
    return fflush(stdout) == 0;
}
