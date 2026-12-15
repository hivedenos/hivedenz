#pragma once

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/xattr.h>

static int copy_attrs(int source, int target) {
    ssize_t size = flistxattr(source, NULL, 0);
    if (size < 0) return errno == ENOTSUP ? 0 : -errno;
    if (size == 0) return 0;
    char *names = malloc((size_t)size);
    if (!names) return -ENOMEM;
    int rc = 0;
    ssize_t used = flistxattr(source, names, (size_t)size);
    if (used < 0) { rc = -errno; goto done; }
    for (char *p = names; p < names + used; p += strlen(p) + 1) {
        ssize_t n = fgetxattr(source, p, NULL, 0);
        if (n < 0) { rc = -errno; break; }
        void *value = malloc(n ? (size_t)n : 1);
        if (!value) { rc = -ENOMEM; break; }
        ssize_t actual = fgetxattr(source, p, value, (size_t)n);
        if (actual < 0) rc = -errno;
        else if (actual != n) rc = -EAGAIN;
        else if (fsetxattr(target, p, value, (size_t)actual, 0) < 0) rc = -errno;
        free(value);
        if (rc) break;
    }
done:
    free(names);
    return rc;
}

static int same_file(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino &&
        a->st_size == b->st_size && a->st_mode == b->st_mode &&
        a->st_uid == b->st_uid && a->st_gid == b->st_gid &&
        a->st_nlink == b->st_nlink &&
        a->st_mtim.tv_sec == b->st_mtim.tv_sec &&
        a->st_mtim.tv_nsec == b->st_mtim.tv_nsec &&
        a->st_ctim.tv_sec == b->st_ctim.tv_sec &&
        a->st_ctim.tv_nsec == b->st_ctim.tv_nsec;
}
