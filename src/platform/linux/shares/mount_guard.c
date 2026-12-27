#define _GNU_SOURCE
#include <blkid/blkid.h>
#include <fcntl.h>
#include <libmount/libmount.h>
#include <linux/openat2.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#define PATH_CAP 241
#define UUID_CAP 65

static bool within(const char *path, const char *root) {
    size_t len = strlen(root);
    return !strncmp(path, root, len) && (path[len] == '/' || path[len] == '\0');
}

static bool controlled(int fd) {
    struct stat st;
    return !fstat(fd, &st) && st.st_uid == 0 && !(st.st_mode & 0022);
}

static bool mount_id(int fd, uint64_t *id) {
    struct statx info;
    if (statx(fd, "", AT_EMPTY_PATH, STATX_MNT_ID, &info) ||
        !(info.stx_mask & STATX_MNT_ID)) return false;
    *id = info.stx_mnt_id;
    return true;
}

/* Walk component by component so all ancestors are administrator-controlled.
 * The last directory may be owned by users, but they cannot replace its entry. */
static int open_share(const char *mount, const char *path, uint64_t *id) {
    size_t mount_len = strlen(mount);
    if (!within(path, mount) || mount_len < 2) return -1;
    int fd = open("/", O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return -1;
    bool found = false;
    const char *start = path + 1;
    for (;;) {
        char component[PATH_CAP];
        const char *slash = strchr(start, '/');
        size_t len = slash ? (size_t)(slash - start) : strlen(start);
        if (!len || len >= sizeof component || !controlled(fd)) break;
        memcpy(component, start, len);
        component[len] = '\0';
        if (!strcmp(component, ".") || !strcmp(component, "..")) break;
        const struct open_how how = {
            .flags = O_PATH | O_DIRECTORY | O_CLOEXEC,
            .resolve = RESOLVE_NO_SYMLINKS | (found ? RESOLVE_NO_XDEV : 0),
        };
        int next = (int)syscall(SYS_openat2, fd, component, &how, sizeof how);
        if (next < 0) break;
        if ((size_t)(start - path) + len == mount_len) {
            uint64_t parent_id;
            if (!mount_id(fd, &parent_id) || !mount_id(next, id) || *id == parent_id) {
                close(next);
                break;
            }
            found = true;
        }
        close(fd);
        fd = next;
        if (!slash) {
            if (found) return fd;
            break;
        }
        start = slash + 1;
    }
    close(fd);
    return -1;
}

static bool device_uuid(const char *source, char uuid[UUID_CAP]) {
    int fd = open(source, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return false;
    bool ok = false;
    struct stat st;
    blkid_probe probe = NULL;
    const char *id;
    size_t len;
    if (!fstat(fd, &st) && S_ISBLK(st.st_mode) && (probe = blkid_new_probe()) &&
        !blkid_probe_set_device(probe, fd, 0, 0) && !blkid_do_safeprobe(probe) &&
        !blkid_probe_lookup_value(probe, "UUID", &id, &len) && len > 1 && len <= UUID_CAP) {
        memcpy(uuid, id, len);
        uuid[len - 1] = '\0';
        ok = true;
    }
    if (probe) blkid_free_probe(probe);
    close(fd);
    return ok;
}

/* Pin the selected directory while inspecting mountinfo and the backing filesystem.
 * No nested mount below an exported directory may widen the approved boundary. */
int hv_share_mount(const char *mount, const char *path, char uuid[UUID_CAP], char root[PATH_CAP]) {
    uint64_t id;
    int fd = open_share(mount, path, &id);
    if (fd < 0) return 0;
    bool ok = false;
    struct libmnt_table *table = mnt_new_table_from_file("/proc/self/mountinfo");
    struct libmnt_iter *iter = mnt_new_iter(MNT_ITER_FORWARD);
    struct libmnt_fs *fs;
    if (!table || !iter) goto done;
    int step;
    while (!(step = mnt_table_next_fs(table, iter, &fs))) {
        const char *target = mnt_fs_get_target(fs);
        if (!target) goto done;
        if ((uint64_t)mnt_fs_get_id(fs) == id) {
            const char *source = mnt_fs_get_srcpath(fs);
            const char *fs_root = mnt_fs_get_root(fs);
            if (strcmp(target, mount) || !source || strncmp(source, "/dev/", 5) ||
                !fs_root || strlen(fs_root) >= PATH_CAP || mnt_fs_is_netfs(fs) ||
                mnt_fs_is_pseudofs(fs) || !device_uuid(source, uuid)) goto done;
            memcpy(root, fs_root, strlen(fs_root) + 1);
            ok = true;
        } else if (within(target, path)) {
            ok = false;
            goto done;
        }
    }
    if (step < 0) ok = false;
done:
    if (iter) mnt_free_iter(iter);
    if (table) mnt_free_table(table);
    close(fd);
    return ok;
}
