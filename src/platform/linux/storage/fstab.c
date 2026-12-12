#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <mntent.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

struct hv_fstab_entry {
    char name[65], source[128], target[4096], type[65];
    int read_only;
    uint64_t subvolume_id;
};

static int is_btrfs(const struct hv_fstab_entry *e) {
    return strcmp(e->type, "btrfs") == 0;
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
        "%s,nodev,nosuid,noexec,relatime,nofail%s%s,x-hivedenz.name=%s",
        e->read_only ? "ro" : "rw", replay, selector, e->name);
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

static int copy_string(char *dst, size_t size, const char *src) {
    size_t n = strlen(src);
    if (n >= size) return -ENAMETOOLONG;
    memcpy(dst, src, n + 1);
    return 0;
}

enum hv_fstab_operation {
    HV_FSTAB_LOOKUP,
    HV_FSTAB_ADD,
    HV_FSTAB_REMOVE,
    HV_FSTAB_HAS_SOURCE,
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
    int rc = 0;
    char owner[96];
    snprintf(owner, sizeof owner, "x-hivedenz.name=%s", expected->name);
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
            if (strcmp(mnt->mnt_fsname, expected->source) == 0) {
                const char prefix[] = "x-hivedenz.name=";
                const char *opt = mnt->mnt_opts;
                while (opt) {
                    if (strncmp(opt, prefix, sizeof prefix - 1) == 0) {
                        rc = copy_string(match->entry.source, sizeof match->entry.source,
                                         mnt->mnt_fsname);
                        if (!rc) match->found = 1;
                        break;
                    }
                    opt = strchr(opt, ',');
                    if (opt) ++opt;
                }
                if (rc || match->found) break;
            }
            begin = end;
            continue;
        }
        char *tag = hasmntopt(mnt, owner);
        int owned = tag && (!tag[owner_length] || tag[owner_length] == ',');
        int target = strcmp(mnt->mnt_dir, expected->target) == 0;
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
            char canonical[256];
            rc = options(canonical, sizeof canonical, actual, 0);
            if (rc) break;
            if (strcmp(mnt->mnt_opts, canonical) && btrfs &&
                actual->read_only && !actual->subvolume_id) {
                /* Recognize the old default-subvolume line without rewriting it. */
                rc = options(canonical, sizeof canonical, actual, 1);
                if (rc) break;
            }
            if (strcmp(mnt->mnt_opts, canonical) != 0 ||
                (operation != HV_FSTAB_LOOKUP &&
                 (strcmp(actual->source, expected->source) ||
                  strcmp(actual->type, expected->type) ||
                  actual->read_only != expected->read_only ||
                  actual->subvolume_id != expected->subvolume_id))) {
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
        char mount_options[256];
        rc = options(mount_options, sizeof mount_options, entry, 0);
        if (rc) goto done;
        struct mntent mnt = {
            .mnt_fsname = (char *)entry->source, .mnt_dir = (char *)entry->target,
            .mnt_type = (char *)entry->type, .mnt_opts = mount_options,
            .mnt_freq = 0, .mnt_passno = is_btrfs(entry) || strcmp(entry->type, "xfs") == 0 ? 0 : 2,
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
    const int query = operation == HV_FSTAB_LOOKUP || operation == HV_FSTAB_HAS_SOURCE;
    if (operation < HV_FSTAB_LOOKUP || operation > HV_FSTAB_HAS_SOURCE ||
        path[0] != '/' || strlen(path) > 4000 || (query && !result)) return -EINVAL;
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
