#define _GNU_SOURCE
#include <blkid/blkid.h>
#include <fcntl.h>
#include <inttypes.h>
#include <libmount/libmount.h>
#include <limits.h>
#include <linux/btrfs.h>
#include <linux/fs.h>
#include <linux/openat2.h>
#include <stdio.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/random.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <systemd/sd-bus.h>
#include <systemd/sd-device.h>
#include <time.h>
#include <unistd.h>
#include "file_metadata.h"

/* The caller pins a trusted directory and supplies a single component. Never
 * block on a FIFO supplied in place of a config, journal or advisory lock. */
static int file_info(int fd, struct stat *st) {
    if (fstat(fd, st)) return -errno;
    if (!S_ISREG(st->st_mode) || st->st_nlink != 1 ||
        (st->st_uid != 0 && st->st_uid != geteuid()) || (st->st_mode & 06022)) return -EINVAL;
    return 0;
}

static int open_file(int dir, const char *name, int flags, struct stat *st) {
    int fd = openat(dir, name, O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY | flags, 0600);
    if (fd < 0) return -errno;
    int rc = file_info(fd, st);
    if (rc) close(fd);
    return rc ? rc : fd;
}

int hv_snapraid_open(int dir, const char *name, uint64_t *size) {
    struct stat st;
    int fd = open_file(dir, name, O_RDONLY, &st);
    if (fd >= 0) *size = st.st_size;
    return fd;
}

static int unchanged(int dir, const char *name, const struct stat *original) {
    struct stat current;
    if (fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW)) return -errno;
    return same_file(original, &current) ? 0 : -EAGAIN;
}

/* Compare the complete expected revision without allocating another image. */
static int read_image(int fd, void *output, const void *expected, size_t size) {
    unsigned char buffer[8192];
    size_t pos = 0;
    while (pos < size) {
        size_t count = size - pos;
        if (count > sizeof buffer) count = sizeof buffer;
        void *bytes = output ? (unsigned char *)output + pos : buffer;
        ssize_t n = pread(fd, bytes, count, pos);
        if (n < 0) return -errno;
        if (!n || (expected && memcmp(bytes, (const unsigned char *)expected + pos, n)))
            return -EAGAIN;
        pos += n;
    }
    return 0;
}

int hv_snapraid_read(int dir, const char *name, int fd, void *output, size_t size) {
    struct stat st;
    int rc = file_info(fd, &st);
    if (rc) return rc;
    if ((uint64_t)st.st_size != size) return -EAGAIN;
    rc = read_image(fd, output, NULL, size);
    return rc ? rc : unchanged(dir, name, &st);
}

static int prepare(int fd, const unsigned char *desired, size_t size, int src,
                   const struct stat *original) {
    for (size_t pos = 0; pos < size;) {
        ssize_t n = write(fd, desired + pos, size - pos);
        if (n < 0) return -errno;
        if (!n) return -EIO;
        pos += n;
    }
    if (src >= 0) {
        /* Do not broaden an inherited default ACL when restoring the old mode. */
        if (fremovexattr(fd, "system.posix_acl_access") && errno != ENODATA && errno != ENOTSUP)
            return -errno;
        if (fchown(fd, original->st_uid, original->st_gid) ||
            fchmod(fd, original->st_mode & 07777)) return -errno;
        int rc = copy_attrs(src, fd);
        if (rc) return rc;
    }
    return fsync(fd) ? -errno : 0;
}

/* flock serializes cooperating editors; check the image and inode immediately
 * before commit for other local writers. A positive result means committed
 * but not known to be durable, never a safe signal to repeat the operation. */
int hv_snapraid_replace(int dir, const char *name, const void *expected, size_t old_size,
                        const void *desired, size_t new_size) {
    char lock_name[NAME_MAX + 1], temp[64];
    int length = snprintf(lock_name, sizeof lock_name, "%s.hivedenz.lock", name);
    if (length < 0 || (size_t)length >= sizeof lock_name) return -ENAMETOOLONG;
    struct stat lock_st, original, staged;
    int lock = open_file(dir, lock_name, O_RDWR | O_CREAT, &lock_st);
    if (lock < 0) return lock;
    int rc = 0, src = -1, created = 0;
    if (flock(lock, LOCK_EX | LOCK_NB)) { rc = -errno; goto done; }
    src = open_file(dir, name, O_RDONLY, &original);
    if (src < 0 && src != -ENOENT) { rc = src; goto done; }
    if ((expected != NULL) != (src >= 0) || (src >= 0 && (uint64_t)original.st_size != old_size)) {
        rc = -EAGAIN;
        goto done;
    }
    if (desired) {
        uint64_t nonce;
        if (getrandom(&nonce, sizeof nonce, 0) != sizeof nonce) { rc = -EIO; goto done; }
        snprintf(temp, sizeof temp, ".hivedenz.%016" PRIx64, nonce);
        int fd = open_file(dir, temp, O_WRONLY | O_CREAT | O_EXCL, &staged);
        if (fd < 0) { rc = fd; goto done; }
        created = 1;
        rc = prepare(fd, desired, new_size, src, &original);
        if (!rc) rc = file_info(fd, &staged);
        if (close(fd) && !rc) rc = -errno;
        if (rc) goto done;
    }
    if (src >= 0 && (rc = read_image(src, NULL, expected, old_size))) goto done;
    if ((rc = unchanged(dir, lock_name, &lock_st))) goto done;
    if (created && (rc = unchanged(dir, temp, &staged))) goto done;
    if (src >= 0 && (rc = unchanged(dir, name, &original))) goto done;
    if (desired) {
        if (renameat2(dir, temp, dir, name, src < 0 ? RENAME_NOREPLACE : 0)) {
            rc = -errno;
            goto done;
        }
        created = 0;
    } else if (src < 0) goto done;
    else if (unlinkat(dir, name, 0)) { rc = -errno; goto done; }
    if (fsync(dir)) rc = 1;
done:
    if (created) unlinkat(dir, temp, 0);
    if (src >= 0) close(src);
    close(lock);
    return rc;
}

/* Only a unique superblock counts. Do not rely on the blkid cache, /dev links,
 * or a filesystem label for identity. */
static int probe_uuid(int fd, const char *uuid, const char *type, char (*discovered)[256]) {
    blkid_probe probe = blkid_new_probe();
    if (!probe) return -ENOMEM;
    const char *actual, *format;
    int result = -EIO;
    if (!blkid_probe_set_device(probe, fd, 0, 0) &&
        !blkid_probe_enable_superblocks(probe, 1) &&
        !blkid_probe_set_superblocks_flags(probe, BLKID_SUBLKS_UUID | BLKID_SUBLKS_TYPE) &&
        !blkid_do_safeprobe(probe) &&
        !blkid_probe_lookup_value(probe, "UUID", &actual, NULL) &&
        !blkid_probe_lookup_value(probe, "TYPE", &format, NULL)) {
        result = (!uuid || !strcasecmp(actual, uuid)) && (!type || !strcmp(format, type));
        if (result && discovered) {
            size_t len = strlen(actual);
            if (!len || len >= sizeof *discovered) result = 0;
            else memcpy(*discovered, actual, len + 1);
        }
    }
    blkid_free_probe(probe);
    return result;
}

int hv_snapraid_uuid_matches(int fd, const char *uuid) {
    return probe_uuid(fd, uuid, NULL, NULL);
}

static int open_path(int base, const char *path, int flags) {
    struct open_how how = { .flags = flags | O_CLOEXEC, .resolve = RESOLVE_NO_SYMLINKS };
    if (base != AT_FDCWD) how.resolve |= RESOLVE_BENEATH | RESOLVE_NO_XDEV;
    return syscall(SYS_openat2, base, path, &how, sizeof how);
}

int hv_snapraid_directory(const char *path) {
    return open_path(AT_FDCWD, path, O_RDONLY | O_DIRECTORY);
}

static int mount_id(int fd, uint64_t *id) {
    struct statx st;
    if (statx(fd, "", AT_EMPTY_PATH, STATX_MNT_ID, &st) || !(st.stx_mask & STATX_MNT_ID)) return -1;
    *id = st.stx_mnt_id;
    return 0;
}

static int btrfs_uuid_matches(const struct btrfs_ioctl_fs_info_args *fs, const char *uuid) {
    sd_id128_t expected;
    return sd_id128_from_string(uuid, &expected) >= 0 &&
        !memcmp(expected.bytes, fs->fsid, sizeof fs->fsid);
}

static int single_btrfs(int root, const char *uuid, dev_t *source,
                        struct btrfs_ioctl_fs_info_args *fs) {
    if (ioctl(root, BTRFS_IOC_FS_INFO, fs) || fs->num_devices != 1 ||
        (uuid && !btrfs_uuid_matches(fs, uuid))) return -1;
    struct btrfs_ioctl_dev_info_args dev = { .devid = fs->max_id };
    struct stat st;
    if (ioctl(root, BTRFS_IOC_DEV_INFO, &dev) || stat((const char *)dev.path, &st) ||
        !S_ISBLK(st.st_mode)) return -1;
    *source = st.st_rdev;
    return 0;
}

struct hv_identity { uint32_t major, minor; uint64_t mount_id; };
struct hv_discovered { char uuid[256]; int read_only; };

/* Btrfs subvolume mounts can have different anonymous device numbers even
 * when they share the same superblock. Use the mounted FSID, not the source
 * string, which can spell the same backing device in several ways. */
static int distinct_btrfs(struct libmnt_fs *mount,
                          const struct btrfs_ioctl_fs_info_args *original) {
    int fd = hv_snapraid_directory(mnt_fs_get_target(mount));
    if (fd < 0) return 0;
    uint64_t id;
    struct btrfs_ioctl_fs_info_args fs = {0};
    int distinct = !mount_id(fd, &id) && id == (uint64_t)mnt_fs_get_id(mount) &&
        !ioctl(fd, BTRFS_IOC_FS_INFO, &fs) && memcmp(fs.fsid, original->fsid, sizeof fs.fsid);
    close(fd);
    return distinct;
}

/* Resolve the exact, visible mount rather than the backing directory exposed
 * after unmount. The caller keeps root pinned while checking the parent WWID. */
static int resolve_mount(int root, const char *path, const char *uuid, const char *data,
                         uint64_t observed_id, struct hv_identity *identity,
                         struct hv_discovered *discovered) {
    uint64_t id;
    if (mount_id(root, &id) || (discovered && id != observed_id)) return -1;
    struct libmnt_table *table = mnt_new_table_from_file("/proc/self/mountinfo");
    if (!table) return -1;
    struct libmnt_iter *it = mnt_new_iter(MNT_ITER_FORWARD);
    int result = -1, fd = -1;
    if (!it) goto done;
    struct libmnt_fs *fs, *found = NULL;
    int next;
    while ((next = mnt_table_next_fs(table, it, &fs)) == 0) {
        const char *target = mnt_fs_get_target(fs);
        if (!target) goto done;
        if (!strcmp(target, path)) {
            if (found || (uint64_t)mnt_fs_get_id(fs) != id) goto done;
            found = fs;
        } else if (data && !strncmp(target, data, strlen(data)) && target[strlen(data)] == '/') {
            goto done;
        }
    }
    if (next != 1 || !found || !mnt_fs_get_root(found) || strcmp(mnt_fs_get_root(found), "/"))
        goto done;
    /* The source string may be a pinned /proc/.../fd path. Never trust it
     * as a block node. Btrfs uses an anonymous mount device number. */
    const char *type = mnt_fs_get_fstype(found);
    if (!type) goto done;
    dev_t source = mnt_fs_get_devno(found);
    const int is_btrfs = !strcmp(type, "btrfs");
    struct btrfs_ioctl_fs_info_args btrfs = {0};
    if (is_btrfs) {
        if (single_btrfs(root, uuid, &source, &btrfs)) goto done;
    } else if (strcmp(type, "ext4") && strcmp(type, "xfs")) goto done;
    sd_device *device = NULL;
    if (sd_device_new_from_devnum(&device, 'b', source) < 0) goto done;
    fd = sd_device_open(device, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY);
    sd_device_unref(device);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) || !S_ISBLK(st.st_mode) || st.st_rdev != source) goto done;
    /* A bind of the entire filesystem has root '/' too. Reject aliases. */
    mnt_reset_iter(it, MNT_ITER_FORWARD);
    while ((next = mnt_table_next_fs(table, it, &fs)) == 0) {
        if (fs == found) continue;
        if (mnt_fs_get_devno(fs) == mnt_fs_get_devno(found)) goto done;
        const char *other_type = mnt_fs_get_fstype(fs);
        if (discovered && is_btrfs && other_type && !strcmp(other_type, "btrfs") &&
            !distinct_btrfs(fs, &btrfs)) goto done;
    }
    if (next != 1 || probe_uuid(fd, uuid, type, discovered ? &discovered->uuid : NULL) != 1)
        goto done;
    if (discovered) {
        if (is_btrfs && !btrfs_uuid_matches(&btrfs, discovered->uuid)) goto done;
        struct statvfs stats;
        int block_read_only;
        if (fstatvfs(root, &stats) || ioctl(fd, BLKROGET, &block_read_only)) goto done;
        discovered->read_only = block_read_only || (stats.f_flag & ST_RDONLY);
    }
    *identity = (struct hv_identity){major(source), minor(source), id};
    result = 0;
done:
    if (fd >= 0) close(fd);
    mnt_free_iter(it);
    mnt_unref_table(table);
    return result;
}

int hv_snapraid_mount(int root, const char *path, const char *uuid, const char *data,
                     struct hv_identity *identity) {
    return resolve_mount(root, path, uuid, data, 0, identity, NULL);
}

int hv_snapraid_discover(int root, const char *path, uint64_t observed_id,
                        struct hv_identity *identity, struct hv_discovered *discovered) {
    return resolve_mount(root, path, NULL, NULL, observed_id, identity, discovered);
}

int hv_snapraid_same_mount(int root, const char *path) {
    int fd = hv_snapraid_directory(path);
    if (fd < 0) return 0;
    uint64_t before, after;
    int same = !mount_id(root, &before) && !mount_id(fd, &after) && before == after;
    close(fd);
    return same;
}

struct hv_capacity { uint64_t total, available, used, parity; int parity_exists, content_exists; };

static int metadata(int root, const char *path, int *exists, uint64_t *allocated) {
    char parent[PATH_MAX];
    const char *leaf = strrchr(path, '/');
    size_t length = leaf ? (size_t)(leaf - path) : 1;
    if (length >= sizeof parent) return -1;
    memcpy(parent, leaf ? path : ".", length);
    parent[length] = 0;
    int dir = open_path(root, parent, O_DIRECTORY | O_PATH);
    if (dir < 0) return -1;
    int result = -1;
    if (!faccessat(dir, ".", W_OK | X_OK, AT_EACCESS)) {
        int fd = open_path(dir, leaf ? leaf + 1 : path, O_PATH);
        if (fd < 0 && errno == ENOENT) result = 0;
        if (fd >= 0) {
            struct stat st;
            if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_nlink == 1 &&
                !faccessat(fd, "", R_OK | W_OK, AT_EMPTY_PATH | AT_EACCESS)) {
                *exists = 1;
                if (allocated) *allocated = (uint64_t)st.st_blocks * 512;
                result = 0;
            }
            close(fd);
        }
    }
    close(dir);
    return result;
}

static int walk_data_dir(int root, const char *data, int create, int allow_missing) {
    if (!strcmp(data, ".")) {
        return faccessat(root, "", X_OK | R_OK, AT_EMPTY_PATH | AT_EACCESS) ? -1 : 0;
    }
    int cur = root;
    const char *p = data;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *slash = strchr(p, '/');
        size_t len = slash ? (size_t)(slash - p) : strlen(p);
        if (len == 0 || len > NAME_MAX) {
            if (cur != root) close(cur);
            return -1;
        }
        char seg[NAME_MAX + 1];
        memcpy(seg, p, len);
        seg[len] = 0;
        int next = open_path(cur, seg, O_DIRECTORY | O_PATH);
        if (next < 0 && errno == ENOENT) {
            if (create) {
                if (mkdirat(cur, seg, 0755) && errno != EEXIST) {
                    if (cur != root) close(cur);
                    return -1;
                }
                next = open_path(cur, seg, O_DIRECTORY | O_PATH);
            } else if (allow_missing) {
                int rc = faccessat(cur, "", W_OK | X_OK, AT_EMPTY_PATH | AT_EACCESS);
                if (cur != root) close(cur);
                return rc ? -1 : 0;
            }
        }
        if (cur != root) close(cur);
        if (next < 0) return -1;
        cur = next;
        p += len;
    }
    int rc = faccessat(cur, "", X_OK | R_OK, AT_EMPTY_PATH | AT_EACCESS);
    if (cur != root) close(cur);
    return rc ? -1 : 0;
}

int hv_snapraid_ensure_data_dir(int root, const char *data) {
    return data ? walk_data_dir(root, data, 1, 0) : 0;
}

int hv_snapraid_capacity(int root, const char *data, const char *parity, const char *content,
                         int allow_missing_data, struct hv_capacity *out) {
    struct statvfs stats;
    if (fstatvfs(root, &stats) || !stats.f_frsize || !stats.f_blocks ||
        stats.f_bavail > stats.f_bfree || stats.f_bfree > stats.f_blocks ||
        stats.f_blocks > UINT64_MAX / stats.f_frsize ||
        (stats.f_flag & ST_RDONLY)) return -1;
    out->total = stats.f_blocks * stats.f_frsize;
    out->available = stats.f_bavail * stats.f_frsize;
    out->used = (stats.f_blocks - stats.f_bfree) * stats.f_frsize;
    if (data && walk_data_dir(root, data, 0, allow_missing_data)) return -1;
    if (parity && metadata(root, parity, &out->parity_exists, &out->parity)) return -1;
    if (content) {
        char file[PATH_MAX];
        int exists = 0;
        if (strlen(content) + sizeof ".lock" > sizeof file ||
            metadata(root, content, &out->content_exists, NULL)) return -1;
        snprintf(file, sizeof file, "%s.tmp", content);
        if (metadata(root, file, &exists, NULL) || exists) return -1;
        snprintf(file, sizeof file, "%s.lock", content);
        if (metadata(root, file, &exists, NULL)) return -1;
    }
    return 0;
}

#define SYSTEMD "org.freedesktop.systemd1"
#define MANAGER_PATH "/org/freedesktop/systemd1"
#define MANAGER SYSTEMD ".Manager"
#define UNIT SYSTEMD ".Unit"
#define SERVICE SYSTEMD ".Service"

static int property_is(sd_bus *bus, const char *path, const char *key, const char *expected) {
    char *value = NULL;
    int rc = sd_bus_get_property_string(bus, SYSTEMD, path, UNIT, key, NULL, &value);
    int matches = rc >= 0 && !strcmp(value, expected);
    free(value);
    return matches;
}

static int guarded(sd_bus *bus, const char *path, const char *config) {
    sd_bus_message *message = NULL;
    int found = 0, trigger, negated, status, reload, transient;
    const char *type, *arg;
    /* Check the persistent unit, not an outdated or transient manager image. */
    if (sd_bus_get_property_trivial(bus, SYSTEMD, path, UNIT, "NeedDaemonReload", NULL,
                                    'b', &reload) < 0 || reload ||
        sd_bus_get_property_trivial(bus, SYSTEMD, path, UNIT, "Transient", NULL,
                                    'b', &transient) < 0 || transient) return 0;
    if (sd_bus_get_property(bus, SYSTEMD, path, UNIT, "Conditions", NULL,
                            &message, "a(sbbsi)") < 0) return 0;
    if (sd_bus_message_enter_container(message, 'a', "(sbbsi)") > 0) {
        while (sd_bus_message_read(message, "(sbbsi)", &type, &trigger, &negated, &arg, &status) > 0) {
            if (!trigger && !negated && !strcmp(type, "ConditionPathExists") && !strcmp(arg, config)) {
                found = 1;
                break;
            }
        }
    }
    sd_bus_message_unref(message);
    return found;
}

static int same_namespace(sd_bus *bus, const char *path) {
    uint32_t pid, after;
    if (sd_bus_get_property_trivial(bus, SYSTEMD, path, SERVICE, "MainPID", NULL, 'u', &pid) < 0 ||
        !pid) return 0;
    const char *checks[] = {"ns/mnt", "root"};
    for (size_t i = 0; i < 2; ++i) {
        char self[64], other[64];
        struct stat a, b;
        snprintf(self, sizeof self, "/proc/self/%s", checks[i]);
        snprintf(other, sizeof other, "/proc/%" PRIu32 "/%s", pid, checks[i]);
        if (stat(self, &a) || stat(other, &b) || a.st_dev != b.st_dev || a.st_ino != b.st_ino)
            return 0;
    }
    return sd_bus_get_property_trivial(bus, SYSTEMD, path, SERVICE, "MainPID", NULL, 'u', &after) >= 0
        && after == pid;
}

/* Wait only for our job, without subscribing to global events or superseding
 * conflicting jobs. Unit.Job becomes (0, "/") after the transition finishes. */
static int wait_job(sd_bus *bus, const char *path, const char *job) {
    struct timespec start, now;
    if (clock_gettime(CLOCK_MONOTONIC, &start)) return -1;
    for (;;) {
        sd_bus_message *msg = NULL;
        if (sd_bus_get_property(bus, SYSTEMD, path, UNIT, "Job", NULL, &msg, "(uo)") < 0) return -1;
        const char *current;
        uint32_t id;
        int ok = sd_bus_message_read(msg, "(uo)", &id, &current) > 0 &&
            (!id || (job && !strcmp(current, job)));
        sd_bus_message_unref(msg);
        if (!ok) return -1;
        if (!id) return 0;
        if (clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec - start.tv_sec >= 15) return -1;
        if (nanosleep(&(struct timespec){ .tv_nsec = 100000000 }, NULL)) return -1;
    }
}

enum hv_unit_action { START, STOP, RUNNING, INACTIVE, CONDITION };

int hv_snapraid_unit(const char *name, enum hv_unit_action action, const char *config) {
    sd_bus *bus = NULL;
    sd_bus_message *loaded = NULL, *queued = NULL;
    const char *path, *job = NULL;
    int result = -1;
    if (sd_bus_open_system(&bus) < 0 || sd_bus_set_method_call_timeout(bus, 2000000) < 0) goto done;
    /* Keep an inactive service loaded until this private connection closes. */
    if (sd_bus_call_method(bus, SYSTEMD, MANAGER_PATH, MANAGER, "RefUnit", NULL, NULL, "s", name) < 0 ||
        sd_bus_call_method(bus, SYSTEMD, MANAGER_PATH, MANAGER, "LoadUnit", NULL, &loaded, "s", name) < 0 ||
        sd_bus_message_read(loaded, "o", &path) <= 0 || !property_is(bus, path, "Id", name) ||
        !property_is(bus, path, "LoadState", "loaded")) goto done;
    if (action == CONDITION) {
        result = guarded(bus, path, config) ? 0 : -1;
        goto done;
    }
    if (action == START || action == STOP) {
        if (wait_job(bus, path, NULL)) goto done;
        if (action == STOP && !same_namespace(bus, path)) goto done;
        const char *method = action == START ? "StartUnit" : "StopUnit";
        if (sd_bus_call_method(bus, SYSTEMD, MANAGER_PATH, MANAGER, method, NULL,
                               &queued, "ss", name, "fail") < 0 ||
            sd_bus_message_read(queued, "o", &job) <= 0) goto done;
    }
    if (wait_job(bus, path, job)) goto done;
    if (action == START || action == RUNNING) {
        if (!property_is(bus, path, "ActiveState", "active") ||
            !property_is(bus, path, "SubState", "running") || !same_namespace(bus, path)) goto done;
    } else if (!property_is(bus, path, "ActiveState", "inactive") ||
               !property_is(bus, path, "SubState", "dead")) goto done;
    result = 0;
done:
    sd_bus_message_unref(queued);
    sd_bus_message_unref(loaded);
    sd_bus_flush_close_unref(bus);
    return result;
}
