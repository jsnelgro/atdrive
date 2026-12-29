#define _GNU_SOURCE
#include "CFileMoves.h"

#if defined(__linux__)
#include <fcntl.h>
#include <sys/syscall.h>
#include <unistd.h>
#else
#include <stdio.h>
#endif

int atdrive_move_exclusive(const char *from, const char *to) {
#if defined(__linux__)
    // musl doesn't expose a renameat2 wrapper. Filesystems that can't guarantee a
    // no-replace rename (NFS, 9p) refuse: ExclusiveMove.swift has what to do then.
    return syscall(SYS_renameat2, AT_FDCWD, from, AT_FDCWD, to, 1u /* RENAME_NOREPLACE */);
#else
    return renamex_np(from, to, RENAME_EXCL);
#endif
}
