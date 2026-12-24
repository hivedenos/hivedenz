#define _GNU_SOURCE
#include <blkid/blkid.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <libmount/libmount.h>
#include <linux/major.h>
#include <mntent.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>
#include "file_metadata.h"

static const char dependency_prefix[] = ",x-systemd.requires-mounts-for=";
static const char policy_prefix[] = ",category.create=";
static const char owner_prefix[] = "x-hivedenz.name=";

/* These bounds and the struct layout match fstab.zig. */
enum { MAX_BRANCHES = 16, MAX_BRANCH_PATH = 240 };
struct hv_fstab_entry {
    char name[65], source[MAX_BRANCHES * (MAX_BRANCH_PATH + 4)], target[4096], type[65];
    int read_only;
    uint64_t subvolume_id;
    char create_policy[32];
    char dependencies[MAX_BRANCHES * (sizeof dependency_prefix - 1 + MAX_BRANCH_PATH) + 1];
};

enum { OPTIONS_CAPACITY = 256 + sizeof(((struct hv_fstab_entry *)0)->dependencies) };

static int is_mergerfs(const struct hv_fstab_entry *e) {
    return strcmp(e->type, "mergerfs") == 0;
}

static int is_btrfs(const struct hv_fstab_entry *e) {
    return strcmp(e->type, "btrfs") == 0;
}

int hv_fstab_entry_equivalent(const struct hv_fstab_entry *a, const struct hv_fstab_entry *b) {
    return a->read_only == b->read_only && a->subvolume_id == b->subvolume_id &&
        strcmp(a->name, b->name) == 0 && strcmp(a->target, b->target) == 0 &&
        strcmp(a->source, b->source) == 0 && strcmp(a->type, b->type) == 0 &&
        strcmp(a->create_policy, b->create_policy) == 0 &&
        strcmp(a->dependencies, b->dependencies) == 0;
}

/* Source and dependency paths must survive both mergerfs and systemd parsing literally. */
static int literal_path(const char *path, size_t length) {
    const char alphabet[] =
        "/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-";
    if (length < 2 || length > MAX_BRANCH_PATH || *path != '/') return 0;
    if (strspn(path, alphabet) < length) return 0;
    const char *end = path + length;
    for (const char *component = path + 1;;) {
        const char *slash = memchr(component, '/', (size_t)(end - component));
        const size_t size = (size_t)((slash ? slash : end) - component);
        if (!size || (size == 1 && *component == '.') ||
            (size == 2 && component[0] == '.' && component[1] == '.')) return 0;
        if (!slash) return 1;
        component = slash + 1;
    }
}

int hv_fstab_mergerfs_entry_valid(const struct hv_fstab_entry *e) {
    if (e->subvolume_id) return 0;
    if (e->create_policy[strspn(e->create_policy, "abcdefghijklmnopqrstuvwxyz0123456789")])
        return 0;
    unsigned count = 0;
    for (const char *branch = e->source, *next = NULL;; branch = next + 1) {
        if (!*branch || ++count > MAX_BRANCHES) return 0;
        const char *mode = strchr(branch, '=');
        next = strchr(branch, ':');
        if (!mode || (next && mode > next) || !literal_path(branch, (size_t)(mode - branch)))
            return 0;
        const char *end = next ? next : branch + strlen(branch);
        if (end - mode != 3 ||
            (memcmp(mode, "=RW", 3) && memcmp(mode, "=RO", 3) && memcmp(mode, "=NC", 3)))
            return 0;
        if (!next) break;
    }
    count = 0;
    for (const char *dep = e->dependencies; *dep;) {
        if (++count > MAX_BRANCHES || strncmp(dep, dependency_prefix, sizeof dependency_prefix - 1))
            return 0;
        const char *path = dep + sizeof dependency_prefix - 1;
        const char *next = strchr(path, ',');
        dep = next ? next : path + strlen(path);
        if (!literal_path(path, (size_t)(dep - path))) return 0;
    }
    return 1;
}

static int options(char *buf, size_t size, const struct hv_fstab_entry *e, int legacy) {
    const int btrfs = is_btrfs(e);
    const char *replay = btrfs && e->read_only && !legacy ? ",norecovery" : "";
    const char selector_prefix[] = ",subvolid=";
    char selector[sizeof selector_prefix + 20] = "";
    if (e->subvolume_id) {
        if (!btrfs) return -EINVAL;
        snprintf(selector, sizeof selector, "%s%" PRIu64, selector_prefix, e->subvolume_id);
    }
    int n = snprintf(buf, size,
        "%s,nodev,nosuid,noexec%s,nofail%s%s%s%s%s,%s%s",
        e->read_only ? "ro" : "rw", is_mergerfs(e) ? "" : ",relatime",
        replay, selector, e->create_policy[0] ? policy_prefix : "",
        e->create_policy, e->dependencies, owner_prefix, e->name);
    return n >= 0 && (size_t)n < size ? 0 : -EINVAL;
}

static int parse_subvolume_id(const char *opts, uint64_t *id) {
    const char prefix[] = ",subvolid=";
    const char *option = strstr(opts, prefix);
    if (!option) return 0;
    const char *value = option + sizeof prefix - 1;
    if (*value < '1' || *value > '9') return -EEXIST;
    char *end;
    errno = 0;
    uintmax_t parsed = strtoumax(value, &end, 10);
    if (errno || parsed > UINT64_MAX || *end != ',') return -EEXIST;
    *id = (uint64_t)parsed;
    return 0;
}

static int copy_string(char *dst, size_t size, const char *src) {
    size_t n = strlen(src);
    if (n >= size) return -ENAMETOOLONG;
    memcpy(dst, src, n + 1);
    return 0;
}

static int parse_mergerfs_options(const char *opts, struct hv_fstab_entry *e) {
    const char *policy = strstr(opts, policy_prefix);
    if (policy) {
        policy += sizeof policy_prefix - 1;
        const size_t length = strcspn(policy, ",");
        if (!length || length >= sizeof e->create_policy) return -EEXIST;
        memcpy(e->create_policy, policy, length);
    }
    const char *dependencies = strstr(opts, dependency_prefix);
    if (dependencies) {
        const char *owner = strstr(dependencies, ",x-hivedenz.name=");
        if (!owner || (size_t)(owner - dependencies) >= sizeof e->dependencies) return -EEXIST;
        memcpy(e->dependencies, dependencies, (size_t)(owner - dependencies));
    }
    return hv_fstab_mergerfs_entry_valid(e) ? 0 : -EEXIST;
}

static int is_managed(const char *opts) {
    for (const char *option = opts; option;) {
        if (strncmp(option, owner_prefix, sizeof owner_prefix - 1) == 0) return 1;
        option = strchr(option, ',');
        if (option) ++option;
    }
    return 0;
}

/* Do not interpret arbitrary fstab source strings as paths or blkid specifications. */
static int device_path(const char *path) {
    if (strncmp(path, "/dev/", 5) != 0) return 0;
    for (const char *component = path + 5;;) {
        const size_t length = strcspn(component, "/");
        if (!length || (length == 1 && *component == '.') ||
            (length == 2 && component[0] == '.' && component[1] == '.')) return 0;
        if (!component[length]) return 1;
        component += length + 1;
    }
}

static int stable_spec(const char *source) {
    return strncmp(source, "UUID=", 5) == 0 || strncmp(source, "LABEL=", 6) == 0 ||
        strncmp(source, "PARTUUID=", 9) == 0 || strncmp(source, "PARTLABEL=", 10) == 0;
}

static int block_source(const char *path, dev_t *device) {
    struct stat status;
    if (!device_path(path) || stat(path, &status) != 0 || !S_ISBLK(status.st_mode) ||
        major(status.st_rdev) == LOOP_MAJOR) return 0;
    *device = status.st_rdev;
    return 1;
}

/* Layout matches ExternalMount in fstab.zig. This path never edits fstab or mtab. */
struct hv_external_mount {
    char source[4096], type[65], data[4096];
    uint32_t flags;
};

int hv_fstab_read_external(const char *path, const char *target, struct hv_external_mount *out) {
    struct libmnt_table *table = mnt_new_table();
    struct libmnt_iter *iterator = mnt_new_iter(MNT_ITER_FORWARD);
    struct libmnt_fs *entry = NULL, *row;
    char *data = NULL, *resolved = NULL;
    int rc = -ENOMEM;
    if (!table || !iterator) goto done;
    rc = mnt_table_parse_fstab(table, path);
    if (rc) goto done;
    while ((rc = mnt_table_next_fs(table, iterator, &row)) == 0) {
        const char *mountpoint = mnt_fs_get_target(row);
        if (!mountpoint || strcmp(mountpoint, target) != 0) continue;
        if (entry) { rc = -EEXIST; goto done; }
        entry = row;
    }
    if (rc < 0) goto done;
    if (!entry) { rc = -ENOENT; goto done; }

    const char *spec = mnt_fs_get_source(entry), *type = mnt_fs_get_fstype(entry);
    const char *opts = mnt_fs_get_options(entry);
    if (!spec || !type || !opts || !strcmp(type, "auto") || !strcmp(type, "none") ||
        !strcmp(type, "swap") || strpbrk(type, ",/") || is_managed(opts) ||
        mnt_fstype_is_netfs(type) || mnt_fstype_is_pseudofs(type)) {
        rc = -EOPNOTSUPP; goto done;
    }

    /* Only ordinary mount flags and filesystem data. Ignore userspace-only defaults
       such as nofail/noauto; reject options that would need a mount helper or alter
       other mounts. */
    const char *forbidden[] = {
        "bind", "rbind", "move", "remount", "loop", "offset", "sizelimit",
        "_netdev", "x-mount.subdir", "x-systemd.automount",
    };
    for (size_t i = 0; i < sizeof forbidden / sizeof *forbidden; ++i) {
        if (mnt_optstr_get_option(opts, forbidden[i], NULL, NULL) == 0) {
            rc = -EOPNOTSUPP; goto done;
        }
    }
    unsigned long flags = 0;
    rc = mnt_optstr_get_flags(opts, &flags, mnt_get_builtin_optmap(MNT_LINUX_MAP));
    if (rc) goto done;
    const unsigned long supported = MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC |
        MS_SYNCHRONOUS | MS_MANDLOCK | MS_DIRSYNC | MS_NOATIME | MS_NODIRATIME |
        MS_SILENT | MS_POSIXACL | MS_RELATIME | MS_I_VERSION | MS_STRICTATIME | MS_LAZYTIME;
    if (flags & ~supported) { rc = -EOPNOTSUPP; goto done; }
    rc = mnt_split_optstr(opts, NULL, NULL, &data, 0, 0);
    if (rc) goto done;
    if (stable_spec(spec)) {
        resolved = blkid_evaluate_spec(spec, NULL);
        if (!resolved) { rc = -ENODEV; goto done; }
        spec = resolved;
    }
    if (!device_path(spec)) { rc = -EOPNOTSUPP; goto done; }

    rc = copy_string(out->source, sizeof out->source, spec);
    if (!rc) rc = copy_string(out->type, sizeof out->type, type);
    if (!rc) rc = copy_string(out->data, sizeof out->data, data ? data : "");
    if (!rc) out->flags = (uint32_t)flags;
done:
    free(resolved);
    free(data);
    mnt_free_iter(iterator);
    mnt_unref_table(table);
    return rc > 0 ? -EIO : rc;
}

static int boot_mount_matches(struct mntent *mnt, const struct hv_fstab_entry *expected) {
    const char *source = expected->source;
    if (strcmp(mnt->mnt_type, expected->type) != 0 || strcmp(mnt->mnt_type, "auto") == 0 ||
        is_managed(mnt->mnt_opts) || strcmp(mnt->mnt_type, "swap") == 0 ||
        strcmp(mnt->mnt_type, "none") == 0 || strcmp(mnt->mnt_type, "mergerfs") == 0 ||
        strcmp(mnt->mnt_type, "fuse.mergerfs") == 0 || hasmntopt(mnt, "noauto") ||
        hasmntopt(mnt, "bind") || hasmntopt(mnt, "rbind") || hasmntopt(mnt, "move") ||
        hasmntopt(mnt, "loop") || hasmntopt(mnt, "offset") || hasmntopt(mnt, "sizelimit") ||
        hasmntopt(mnt, "x-mount.subdir") || hasmntopt(mnt, "x-systemd.automount")) return 0;
    dev_t live_device;
    if (!block_source(source, &live_device)) return 0;
    if (strcmp(source, mnt->mnt_fsname) == 0) return 1;
    if (device_path(mnt->mnt_fsname)) {
        dev_t boot_device;
        return block_source(mnt->mnt_fsname, &boot_device) && boot_device == live_device;
    }
    if (!stable_spec(mnt->mnt_fsname)) return 0;
    char *resolved = blkid_evaluate_spec(mnt->mnt_fsname, NULL);
    if (!resolved) return 0;
    dev_t boot_device;
    const int matches = block_source(resolved, &boot_device) && boot_device == live_device;
    free(resolved);
    return matches;
}

enum hv_fstab_operation {
    HV_FSTAB_LOOKUP,
    HV_FSTAB_ADD,
    HV_FSTAB_REMOVE,
    HV_FSTAB_HAS_SOURCE,
    HV_FSTAB_HAS_BOOT_MOUNT,
};

struct file_image {
    char *bytes;
    size_t length;
};

struct entry_match {
    int found;
    size_t begin, end;
    struct hv_fstab_entry entry;
};

static int read_table(FILE *input, const struct stat *original, struct file_image *image) {
    if (original->st_size < 0 || (uintmax_t)original->st_size > SIZE_MAX - 1)
        return -EOVERFLOW;
    image->length = (size_t)original->st_size;
    image->bytes = malloc(image->length + 1);
    if (!image->bytes) return -ENOMEM;
    if (fread(image->bytes, 1, image->length, input) != image->length)
        return ferror(input) ? -EIO : -EAGAIN;
    if (fgetc(input) != EOF) return -EAGAIN;
    if (ferror(input)) return -EIO;
    image->bytes[image->length] = 0;
    return memchr(image->bytes, 0, image->length) ? -EINVAL : 0;
}

static int scan_table(
    const struct file_image *image,
    enum hv_fstab_operation operation,
    const struct hv_fstab_entry *expected,
    struct entry_match *match
) {
    if (!image->length) return 0;
    FILE *parser = fmemopen(image->bytes, image->length, "r");
    if (!parser) return -errno;
    char *buffer = NULL;
    size_t capacity = 0;
    int rc = 0, boot_target_seen = 0;
    char owner[96];
    snprintf(owner, sizeof owner, "%s%s", owner_prefix, expected->name);
    const size_t owner_length = strlen(owner);

    for (size_t begin = 0; begin < image->length;) {
        char *newline = memchr(image->bytes + begin, '\n', image->length - begin);
        size_t end = newline ? (size_t)(newline - image->bytes) + 1 : image->length;
        size_t length = end - begin;
        if (length > 1024 * 1024) { rc = -EINVAL; break; }
        size_t first = begin;
        while (first < end && (image->bytes[first] == ' ' || image->bytes[first] == '\t'))
            ++first;
        if (first == end || image->bytes[first] == '#' ||
            image->bytes[first] == '\n' || image->bytes[first] == '\r') {
            begin = end;
            continue;
        }
        if (length + 1 > capacity) {
            char *grown = realloc(buffer, length + 1);
            if (!grown) { rc = -ENOMEM; break; }
            buffer = grown;
            capacity = length + 1;
        }
        if (fseeko(parser, (off_t)begin, SEEK_SET) < 0) { rc = -errno; break; }
        struct mntent value;
        struct mntent *mnt = getmntent_r(parser, &value, buffer, (int)length + 1);
        if (!mnt || !mnt->mnt_fsname[0] || !mnt->mnt_dir[0] || !mnt->mnt_type[0] ||
            ftello(parser) != (off_t)end) {
            rc = -EINVAL; break;
        }
        if (operation == HV_FSTAB_HAS_SOURCE) {
            if (strcmp(mnt->mnt_fsname, expected->source) == 0 &&
                strcmp(mnt->mnt_type, "mergerfs") != 0 &&
                strcmp(mnt->mnt_type, "fuse.mergerfs") != 0 && is_managed(mnt->mnt_opts)) {
                rc = copy_string(match->entry.source, sizeof match->entry.source, mnt->mnt_fsname);
                if (!rc) match->found = 1;
                break;
            }
            begin = end;
            continue;
        }
        int target = strcmp(mnt->mnt_dir, expected->target) == 0;
        if (operation == HV_FSTAB_HAS_BOOT_MOUNT) {
            if (target) {
                match->found = !boot_target_seen && boot_mount_matches(mnt, expected);
                boot_target_seen = 1;
                if (match->found)
                    rc = copy_string(match->entry.source, sizeof match->entry.source,
                                     expected->source);
                if (rc) break;
            }
            begin = end;
            continue;
        }
        char *tag = hasmntopt(mnt, owner);
        int owned = tag && (!tag[owner_length] || tag[owner_length] == ',');
        if (owned || target) {
            if (!owned || !target || match->found) { rc = -EEXIST; break; }
            struct hv_fstab_entry *actual = &match->entry;
            actual->read_only = hasmntopt(mnt, "ro") != NULL;
            rc = copy_string(actual->name, sizeof actual->name, expected->name);
            if (!rc) rc = copy_string(actual->source, sizeof actual->source, mnt->mnt_fsname);
            if (!rc) rc = copy_string(actual->target, sizeof actual->target, mnt->mnt_dir);
            if (!rc) rc = copy_string(actual->type, sizeof actual->type, mnt->mnt_type);
            if (rc) break;
            const int btrfs = is_btrfs(actual);
            if (btrfs) {
                rc = parse_subvolume_id(mnt->mnt_opts, &actual->subvolume_id);
                if (rc) break;
            }
            if (is_mergerfs(actual)) {
                if (mnt->mnt_freq || mnt->mnt_passno) { rc = -EEXIST; break; }
                rc = parse_mergerfs_options(mnt->mnt_opts, actual);
                if (rc) break;
            }
            char canonical[OPTIONS_CAPACITY];
            rc = options(canonical, sizeof canonical, actual, 0);
            if (rc) break;
            if (strcmp(mnt->mnt_opts, canonical) && btrfs &&
                actual->read_only && !actual->subvolume_id) {
                /* Recognize the old default-subvolume line without rewriting it. */
                rc = options(canonical, sizeof canonical, actual, 1);
                if (rc) break;
            }
            if (strcmp(mnt->mnt_opts, canonical) != 0 ||
                (operation != HV_FSTAB_LOOKUP && !hv_fstab_entry_equivalent(actual, expected))) {
                rc = -EEXIST; break;
            }
            match->found = 1;
            match->begin = begin;
            match->end = end;
        }
        begin = end;
    }
    free(buffer);
    fclose(parser);
    return rc;
}

/* Called only when the scan proves that the file needs changing. */
static int commit_table(
    const char *path,
    int source_fd,
    const struct stat *original,
    const struct file_image *image,
    const struct entry_match *match,
    enum hv_fstab_operation operation,
    const struct hv_fstab_entry *entry
) {
    char temporary[4096], directory[4096];
    snprintf(temporary, sizeof temporary, "%s.hivedenz.XXXXXX", path);
    strcpy(directory, path);
    char *slash = strrchr(directory, '/');
    if (slash == directory) slash[1] = 0; else *slash = 0;
    int rc = 0, fd = -1, dir = -1, created = 0;
    FILE *output = NULL;
    struct stat current;
#define CHECK(expr) do { if ((expr) < 0) { rc = -errno; goto done; } } while (0)
    fd = mkostemp(temporary, O_CLOEXEC);
    CHECK(fd);
    created = 1;
    output = fdopen(fd, "w");
    if (!output) { rc = -errno; goto done; }
    fd = -1;
    size_t prefix = operation == HV_FSTAB_ADD ? image->length : match->begin;
    if (fwrite(image->bytes, 1, prefix, output) != prefix) { rc = -EIO; goto done; }
    if (operation == HV_FSTAB_ADD) {
        if (image->length && image->bytes[image->length - 1] != '\n' &&
            fputc('\n', output) == EOF) { rc = -EIO; goto done; }
        char mount_options[OPTIONS_CAPACITY];
        rc = options(mount_options, sizeof mount_options, entry, 0);
        if (rc) goto done;
        struct mntent mnt = {
            .mnt_fsname = (char *)entry->source, .mnt_dir = (char *)entry->target,
            .mnt_type = (char *)entry->type, .mnt_opts = mount_options,
            .mnt_freq = 0,
            .mnt_passno = is_btrfs(entry) || is_mergerfs(entry) ||
                strcmp(entry->type, "xfs") == 0 ? 0 : 2,
        };
        if (addmntent(output, &mnt)) { rc = -EIO; goto done; }
    } else {
        size_t suffix = image->length - match->end;
        if (fwrite(image->bytes + match->end, 1, suffix, output) != suffix) {
            rc = -EIO; goto done;
        }
    }
    CHECK(fflush(output));
    CHECK(fchown(fileno(output), original->st_uid, original->st_gid));
    CHECK(fchmod(fileno(output), original->st_mode & 07777));
    rc = copy_attrs(source_fd, fileno(output));
    if (rc) goto done;
    CHECK(fsync(fileno(output)));
    int closed = fclose(output);
    output = NULL;
    CHECK(closed);
    dir = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    CHECK(dir);
    CHECK(fstatat(AT_FDCWD, path, &current, AT_SYMLINK_NOFOLLOW));
    if (!same_file(original, &current)) { rc = -EAGAIN; goto done; }
    CHECK(rename(temporary, path));
    created = 0;
    if (fsync(dir) < 0) rc = 1;
done:
    if (output) fclose(output);
    if (fd >= 0) close(fd);
    if (dir >= 0) close(dir);
    if (created) unlink(temporary);
    return rc;
#undef CHECK
}

/* Returns +1 only when replacement succeeded but durability is uncertain. */
int hv_fstab_edit(
    const char *path,
    enum hv_fstab_operation operation,
    const struct hv_fstab_entry *expected,
    struct hv_fstab_entry *result
) {
    const int query = operation == HV_FSTAB_LOOKUP || operation == HV_FSTAB_HAS_SOURCE ||
        operation == HV_FSTAB_HAS_BOOT_MOUNT;
    if (operation < HV_FSTAB_LOOKUP || operation > HV_FSTAB_HAS_BOOT_MOUNT ||
        path[0] != '/' || strlen(path) > 4000 || (query && !result)) return -EINVAL;
    if (!query) {
        if (is_mergerfs(expected)) {
            if (!hv_fstab_mergerfs_entry_valid(expected)) return -EINVAL;
        } else if (expected->create_policy[0] || expected->dependencies[0]) {
            return -EINVAL;
        }
    }
    if (result) result->source[0] = 0;
    char lock_path[4096];
    snprintf(lock_path, sizeof lock_path, "%s.hivedenz.lock", path);
    int rc = 0, lock = -1, fd = -1;
    FILE *input = NULL;
    struct stat original, lock_stat;
    struct file_image image = {0};
    struct entry_match match = {0};
#define CHECK(expr) do { if ((expr) < 0) { rc = -errno; goto done; } } while (0)
    lock = open(lock_path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    CHECK(lock);
    CHECK(fstat(lock, &lock_stat));
    if (!S_ISREG(lock_stat.st_mode) || lock_stat.st_nlink != 1) {
        rc = -EINVAL; goto done;
    }
    CHECK(flock(lock, LOCK_EX));
    fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0 && errno == ENOENT && query) goto done;
    CHECK(fd);
    CHECK(fstat(fd, &original));
    if (!S_ISREG(original.st_mode) || original.st_nlink != 1) {
        rc = -EINVAL; goto done;
    }
    input = fdopen(fd, "r");
    if (!input) { rc = -errno; goto done; }
    fd = -1;
    rc = read_table(input, &original, &image);
    if (rc) goto done;
    rc = scan_table(&image, operation, expected, &match);
    if (rc) goto done;
    if (query) {
        if (match.found) *result = match.entry;
        goto done;
    }
    if ((operation == HV_FSTAB_ADD && match.found) ||
        (operation == HV_FSTAB_REMOVE && !match.found)) goto done;
    rc = commit_table(path, fileno(input), &original, &image, &match, operation, expected);
done:
    free(image.bytes);
    if (input) fclose(input);
    if (fd >= 0) close(fd);
    if (lock >= 0) close(lock);
    return rc;
#undef CHECK
}
