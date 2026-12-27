#define _GNU_SOURCE
#include "samba.h"
#include "../storage/file_metadata.h"

#include <ctype.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <systemd/sd-bus.h>
#include <time.h>
#include <unistd.h>

#define CAP (4 * 1024 * 1024)
#define OWNER "hivedenz:managed"
#define MOUNT "hivedenz:mount"
#define ACCOUNT_COMMENT "Hiveden Samba account"
#define ACCOUNT_HOME "/nonexistent"
#define SYSTEMD "org.freedesktop.systemd1"
#define MANAGER_PATH "/org/freedesktop/systemd1"
#define MANAGER SYSTEMD ".Manager"
#define UNIT SYSTEMD ".Unit"

static const char *tool(const char *name) {
    static const char *const paths[][4] = {
        {"testparm", "/usr/bin/testparm", "/usr/sbin/testparm", "/bin/testparm"},
        {"pdbedit", "/usr/bin/pdbedit", "/usr/sbin/pdbedit", "/bin/pdbedit"},
        {"smbpasswd", "/usr/bin/smbpasswd", "/usr/sbin/smbpasswd", "/bin/smbpasswd"},
        {"useradd", "/usr/sbin/useradd", "/usr/bin/useradd", "/sbin/useradd"},
        {"nologin", "/usr/sbin/nologin", "/usr/bin/nologin", "/sbin/nologin"},
    };
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); ++i) {
        if (strcmp(name, paths[i][0])) continue;
        for (size_t j = 1; j < 4; ++j)
            if (access(paths[i][j], X_OK) == 0) return paths[i][j];
        break;
    }
    return NULL;
}

static int64_t millis(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) return 0;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* No PATH lookup, ambient Samba/shell environment, or diagnostic output from
 * password commands. A socket avoids SIGPIPE and holds at most two short lines. */
static int command(const char *const *argv, const char *secret, bool capture_stderr, char **output) {
    if (!argv[0]) return -ENOSYS;
    int nullfd = -1, in[2] = {-1, -1}, out[2] = {-1, -1}, rc = -EIO;
    char *text = NULL;
    size_t used = 0, capacity = 0;
    pid_t pid = -1;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attrs;
    bool have_actions = false, have_attrs = false;
    char *const env[] = {"LC_ALL=C", "PATH=/usr/sbin:/usr/bin:/sbin:/bin", NULL};
    if (output) *output = NULL;
    nullfd = open("/dev/null", O_RDWR | O_CLOEXEC);
    if (nullfd < 0) goto done;
    if (secret) {
        if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, in)) goto done;
        size_t length = strlen(secret);
        struct iovec pieces[] = {{(void *)secret, length}, {"\n", 1}, {(void *)secret, length}, {"\n", 1}};
        struct msghdr message = {.msg_iov = pieces, .msg_iovlen = 4};
        if (sendmsg(in[1], &message, MSG_NOSIGNAL) != (ssize_t)(2 * length + 2) || shutdown(in[1], SHUT_WR)) goto done;
    }
    if (output && (pipe2(out, O_CLOEXEC) || fcntl(out[0], F_SETFL, O_NONBLOCK) < 0)) goto done;
    if (posix_spawn_file_actions_init(&actions)) goto done;
    have_actions = true;
    if (posix_spawnattr_init(&attrs)) goto done;
    have_attrs = true;
    int src = secret ? in[0] : nullfd, dst = output ? out[1] : nullfd;
    if (posix_spawn_file_actions_adddup2(&actions, src, STDIN_FILENO) ||
        posix_spawn_file_actions_adddup2(&actions, dst, STDOUT_FILENO) ||
        posix_spawn_file_actions_adddup2(&actions, capture_stderr ? dst : nullfd, STDERR_FILENO) ||
        posix_spawnattr_setpgroup(&attrs, 0) ||
        posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETPGROUP)) goto done;
#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 34))
    if (posix_spawn_file_actions_addclosefrom_np(&actions, 3)) goto done;
#endif
    int spawn = posix_spawn(&pid, argv[0], &actions, &attrs, (char *const *)argv, env);
    if (spawn) { rc = spawn == ENOENT ? -ENOSYS : -EIO; pid = -1; goto done; }
    if (out[1] >= 0) { close(out[1]); out[1] = -1; }
    int status = 0;
    bool exited = false;
    int64_t deadline = millis() + 10000;
    while (!exited || out[0] >= 0) {
        if (!exited) {
            pid_t waited = waitpid(pid, &status, WNOHANG);
            if (waited < 0 && errno != EINTR) goto done;
            exited = waited == pid;
        }
        if (out[0] >= 0) {
            char chunk[8192];
            ssize_t n = read(out[0], chunk, sizeof chunk);
            if (n > 0) {
                if (used + (size_t)n > CAP) goto done;
                if (used + (size_t)n + 1 > capacity) {
                    size_t next = capacity ? capacity * 2 : sizeof chunk + 1;
                    if (next < used + (size_t)n + 1) next = used + (size_t)n + 1;
                    if (next > CAP + 1) next = CAP + 1;
                    char *grown = realloc(text, next);
                    if (!grown) goto done;
                    text = grown;
                    capacity = next;
                }
                memcpy(text + used, chunk, (size_t)n);
                used += (size_t)n;
                continue;
            }
            if (n == 0) { close(out[0]); out[0] = -1; }
            else if (errno != EAGAIN && errno != EINTR) goto done;
        }
        if (exited && out[0] < 0) break;
        int64_t remaining = deadline - millis();
        if (remaining <= 0) { rc = -EUCLEAN; goto done; }
        struct pollfd ready = {.fd = out[0], .events = POLLIN};
        if (poll(&ready, 1, remaining < 25 ? (int)remaining : 25) < 0 && errno != EINTR) goto done;
    }
    pid = -1;
    if (!WIFEXITED(status)) { rc = -EUCLEAN; goto done; }
    if (WEXITSTATUS(status)) goto done;
    if (output) {
        if (!text && !(text = malloc(1))) goto done;
        if (memchr(text, '\0', used)) goto done;
        text[used] = '\0';
        *output = text;
        text = NULL;
    }
    rc = 0;
done:
    if (pid > 0) {
        kill(-pid, SIGKILL);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    }
    if (have_attrs) posix_spawnattr_destroy(&attrs);
    if (have_actions) posix_spawn_file_actions_destroy(&actions);
    if (nullfd >= 0) close(nullfd);
    for (size_t i = 0; i < 2; ++i) {
        if (in[i] >= 0) close(in[i]);
        if (out[i] >= 0) close(out[i]);
    }
    free(text);
    return rc;
}

/* Packaged libsmbconf.so.0 ABI (smbconf.h plus exported registry initializer).
 * Use Samba's own loadparm and parser for the same state directory and lexical
 * rules as smbd. These exports are optional: do not fall back to writing TDB. */
struct smbconf_ctx;
struct smbconf_service {
    char *name;
    uint32_t num_params;
    char **param_names, **param_values;
};
struct samba {
    void *lib, *frame;
    struct smbconf_ctx *registry;
    void *(*stackframe)(const char *);
    int (*free)(void *, const char *);
    bool (*parse)(const char *, bool (*)(const char *, void *), bool (*)(const char *, const char *, void *), void *);
    bool (*load_initial)(const char *);
    void (*clear_services)(void);
    int (*init_reg)(void *, struct smbconf_ctx **, const char *);
    void (*shutdown)(struct smbconf_ctx *);
    int (*get_config)(struct smbconf_ctx *, void *, uint32_t *, struct smbconf_service ***);
    int (*get_share)(struct smbconf_ctx *, void *, const char *, struct smbconf_service **);
    int (*create)(struct smbconf_ctx *, const char *);
    int (*remove)(struct smbconf_ctx *, const char *);
    int (*set)(struct smbconf_ctx *, const char *, const char *, const char *);
    int (*set_includes)(struct smbconf_ctx *, const char *, uint32_t, const char **);
    int (*start)(struct smbconf_ctx *);
    int (*commit)(struct smbconf_ctx *);
    int (*cancel)(struct smbconf_ctx *);
};

static int sbc(int rc) {
    switch (rc) {
    case 0: return 0;
    case 1: return -ENOSYS;
    case 2: case 5: return -EINVAL;
    case 7: return -ENOENT;
    case 11: return -EEXIST;
    default: return -EIO;
    }
}

static int samba_open(struct samba *s) {
    s->lib = dlopen("libsmbconf.so.0", RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE);
    if (!s->lib) return -ENOSYS;
#define LOAD(field, symbol) do { if (!(s->field = dlsym(s->lib, symbol))) return -ENOSYS; } while (0)
    LOAD(stackframe, "_talloc_stackframe");
    LOAD(free, "_talloc_free");
    LOAD(parse, "pm_process");
    LOAD(load_initial, "lp_load_initial_only");
    LOAD(clear_services, "lp_kill_all_services");
    LOAD(init_reg, "smbconf_init_reg");
    LOAD(shutdown, "smbconf_shutdown");
    LOAD(get_config, "smbconf_get_config");
    LOAD(get_share, "smbconf_get_share");
    LOAD(create, "smbconf_create_share");
    LOAD(remove, "smbconf_delete_share");
    LOAD(set, "smbconf_set_parameter");
    LOAD(set_includes, "smbconf_set_includes");
    LOAD(start, "smbconf_transaction_start");
    LOAD(commit, "smbconf_transaction_commit");
    LOAD(cancel, "smbconf_transaction_cancel");
#undef LOAD
    s->frame = s->stackframe(__func__);
    return s->frame ? 0 : -EIO;
}

static int open_registry(struct samba *s, const char *conf) {
    s->clear_services();
    if (!s->load_initial(conf)) return -EIO;
    return sbc(s->init_reg(s->frame, &s->registry, NULL));
}

static void samba_close(struct samba *s) {
    if (s->registry) s->shutdown(s->registry);
    if (s->frame) s->free(s->frame, __func__);
    if (s->lib) dlclose(s->lib);
}

static bool ascii_alpha(unsigned char c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
}

static bool username(const char *name, size_t n) {
    if (!n || n > 32 || !(ascii_alpha((unsigned char)*name) || *name == '_')) return false;
    for (size_t i = 1; i < n; ++i) {
        unsigned char c = (unsigned char)name[i];
        if (!ascii_alpha(c) && !(c >= '0' && c <= '9') && c != '_' && c != '-' && c != '.') return false;
    }
    return true;
}

/* Samba's parameter/section comparisons ignore whitespace. */
static int key_cmp(const char *a, const char *b) {
    for (;;) {
        while (isspace((unsigned char)*a)) ++a;
        while (isspace((unsigned char)*b)) ++b;
        int diff = tolower((unsigned char)*a) - tolower((unsigned char)*b);
        if (diff || !*a) return diff;
        ++a; ++b;
    }
}

static bool key_is(const char *a, const char *b) { return key_cmp(a, b) == 0; }

static bool global(const char *name) { return !name || key_is(name, "global") || key_is(name, "globals"); }

static bool share_name(const char *name) {
    if (!name || !*name || strlen(name) > 80 || global(name) || key_is(name, "homes") || key_is(name, "printers"))
        return false;
    for (const unsigned char *p = (const unsigned char *)name; *p; ++p)
        if (!ascii_alpha(*p) && !(*p >= '0' && *p <= '9') && *p != '_' && *p != '-' && *p != '.')
            return false;
    return strcmp(name, ".") && strcmp(name, "..");
}

static bool literal(const char *value, size_t limit) {
    if (!value || !*value || strlen(value) >= limit) return false;
    for (const unsigned char *p = (const unsigned char *)value; *p; ++p)
        if (*p < 32 || *p == 127 || *p == '%') return false;
    return true;
}

static bool absolute(const char *path) { return literal(path, PATH_MAX) && path[0] == '/'; }

static char *trim(char *value) {
    while (isspace((unsigned char)*value)) ++value;
    size_t n = strlen(value);
    while (n && isspace((unsigned char)value[n - 1])) value[--n] = '\0';
    return value;
}

struct text_share { char *name, *path; size_t order; };
struct config {
    struct samba *s;
    struct text_share *shares;
    size_t count, capacity, bytes;
    unsigned depth, files;
    bool in_global, included, registry_enabled;
    char *state, *state_at_include;
    char guest[256];
    bool collect;
    int error;
};

static void config_close(struct config *c) {
    for (size_t i = 0; i < c->count; ++i) { free(c->shares[i].name); free(c->shares[i].path); }
    free(c->shares);
    free(c->state);
    free(c->state_at_include);
}

static int share_cmp(const void *av, const void *bv) {
    const struct text_share *a = av, *b = bv;
    int diff = key_cmp(a->name, b->name);
    return diff ? diff : (a->order > b->order) - (a->order < b->order);
}

static bool text_share(const struct config *c, const char *name) {
    size_t min = 0, max = c->count;
    while (min < max) {
        size_t mid = min + (max - min) / 2;
        int diff = key_cmp(c->shares[mid].name, name);
        if (!diff) return true;
        if (diff < 0) min = mid + 1;
        else max = mid;
    }
    return false;
}

static bool section(const char *name, void *ctx) {
    struct config *c = ctx;
    c->in_global = global(name);
    if (c->in_global || !c->collect) return true;
    if (c->count == c->capacity) {
        size_t next = c->capacity ? c->capacity * 2 : 16;
        if (next > 16384) { c->error = -EINVAL; return false; }
        struct text_share *shares = realloc(c->shares, next * sizeof *shares);
        if (!shares) { c->error = -EIO; return false; }
        c->shares = shares;
        c->capacity = next;
    }
    char *copy = strdup(name);
    if (!copy) { c->error = -EIO; return false; }
    c->shares[c->count] = (struct text_share){.name = copy, .order = c->count};
    ++c->count;
    return true;
}

static int scan_file(struct config *c, const char *path, bool optional);

static bool parameter(const char *name, const char *value, void *ctx) {
    struct config *c = ctx;
    if (key_is(name, "include")) {
        if (!strcasecmp(value, "registry")) {
            if (!c->in_global) goto unsupported;
            if (!c->included && c->state && !(c->state_at_include = strdup(c->state))) goto nomem;
            c->included = true;
        } else {
            /* Dynamic/relative include expansion can differ for smbd and the
             * manager or per client; we cannot prove those names collision-free. */
            if (!absolute(value)) goto unsupported;
            c->error = scan_file(c, value, true);
            if (c->error) return false;
        }
    } else if (c->in_global) {
        if (key_is(name, "config file") || (key_is(name, "config backend") && strcasecmp(value, "file")))
            goto unsupported;
        if (key_is(name, "clustering") && strcasecmp(value, "no") && strcasecmp(value, "false") &&
            strcasecmp(value, "off") && strcmp(value, "0")) goto unsupported;
        if (key_is(name, "state directory")) {
            if (!absolute(value)) goto unsupported;
            char *copy = strdup(value);
            if (!copy) goto nomem;
            free(c->state);
            c->state = copy;
        }
    } else if (c->collect && key_is(name, "path")) {
        char *copy = strdup(value);
        if (!copy) goto nomem;
        struct text_share *share = &c->shares[c->count - 1];
        free(share->path);
        share->path = copy;
    }
    return true;
unsupported:
    c->error = -EINVAL;
    return false;
nomem:
    c->error = -EIO;
    return false;
}

static int scan_file(struct config *c, const char *path, bool optional) {
    struct stat st;
    if (stat(path, &st)) return errno == ENOENT ? (optional ? 0 : -ENODATA) : -EIO;
    if (!S_ISREG(st.st_mode) || st.st_size < 0 || (uintmax_t)st.st_size > CAP - c->bytes ||
        c->depth == 16 || c->files == 256) return -EINVAL;
    ++c->depth;
    ++c->files;
    c->bytes += (size_t)st.st_size;
    bool ok = c->s->parse(path, section, parameter, c);
    --c->depth;
    return ok ? 0 : (c->error ? c->error : -EINVAL);
}

static int scan_config(struct config *c, const char *conf) {
    if (!absolute(conf)) return -EINVAL;
    c->in_global = true;
    int rc = scan_file(c, conf, false);
    if (rc) return rc;
    if (c->included && ((c->state == NULL) != (c->state_at_include == NULL) ||
        (c->state && strcmp(c->state, c->state_at_include)))) return -EINVAL;
    if (c->count > 1) qsort(c->shares, c->count, sizeof *c->shares, share_cmp);
    return 0;
}

static int check_config(struct config *c, const char *conf, bool need_registry, int account_action) {
    int rc = scan_config(c, conf);
    if (rc) return rc;
    char *output;
    const char *argv[] = {tool("testparm"), "-s", "-v", "-d", "0", conf, NULL};
    rc = command(argv, NULL, true, &output);
    if (rc) return rc == -EIO ? -EINVAL : rc;
    bool standalone = false, tdbsam = false, sync = false, script = false, clustered = false;
    bool add_script = false, delete_script = false;
    bool in_global = false;
    char *cursor = output, *line;
    while ((line = strsep(&cursor, "\n"))) {
        if (!strcmp(line, "Server role: ROLE_STANDALONE")) standalone = true;
        line = trim(line);
        if (line[0] == '[') { in_global = !strcasecmp(line, "[global]"); continue; }
        if (!in_global) continue;
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq++ = '\0';
        char *key = trim(line), *value = trim(eq);
        if (!strcasecmp(key, "passdb backend")) tdbsam = !strcasecmp(value, "tdbsam");
        else if (!strcasecmp(key, "registry shares")) c->registry_enabled = !strcasecmp(value, "yes");
        else if (!strcasecmp(key, "clustering")) clustered = strcasecmp(value, "no") != 0;
        else if (!strcasecmp(key, "unix password sync")) sync = strcasecmp(value, "no") != 0;
        else if (!strcasecmp(key, "check password script")) script = *value != '\0';
        else if (!strcasecmp(key, "add user script")) add_script = *value != '\0';
        else if (!strcasecmp(key, "delete user script")) delete_script = *value != '\0';
        else if (!strcasecmp(key, "guest account")) {
            size_t len = strlen(value);
            if (len >= sizeof c->guest) { free(output); return -EINVAL; }
            memcpy(c->guest, value, len + 1);
        }
    }
    free(output);
    if (!standalone || !tdbsam || clustered ||
        (account_action >= 0 && account_action <= 1 && (sync || script)) ||
        (account_action == 0 && add_script) || (account_action == 4 && delete_script)) return -EINVAL;
    if (need_registry && (!c->included || !c->registry_enabled)) return -ENODATA;
    return 0;
}

struct unit { sd_bus *bus; sd_bus_message *loaded; const char *name, *path; };

static void unit_close(struct unit *u) {
    sd_bus_message_unref(u->loaded);
    sd_bus_flush_close_unref(u->bus);
}

static int unit_state(struct unit *u, int *running) {
    char *state = NULL;
    if (sd_bus_get_property_string(u->bus, SYSTEMD, u->path, UNIT, "ActiveState", NULL, &state) < 0) return -EIO;
    int rc = 0;
    if (!strcmp(state, "active")) *running = 1;
    else if (!strcmp(state, "inactive") || !strcmp(state, "failed")) *running = 0;
    else rc = -EIO;
    free(state);
    return rc;
}

static int unit_open(struct unit *u, const char *name, int *running) {
    if (!name || !*name) return -EINVAL;
    u->name = name;
    int rc = sd_bus_open_system(&u->bus);
    if (rc < 0) return rc == -ENOENT || rc == -ECONNREFUSED ? -ENOSYS : -EIO;
    if (sd_bus_set_method_call_timeout(u->bus, 2000000) < 0 ||
        sd_bus_call_method(u->bus, SYSTEMD, MANAGER_PATH, MANAGER, "RefUnit", NULL, NULL, "s", name) < 0 ||
        sd_bus_call_method(u->bus, SYSTEMD, MANAGER_PATH, MANAGER, "LoadUnit", NULL, &u->loaded, "s", name) < 0 ||
        sd_bus_message_read(u->loaded, "o", &u->path) <= 0) return -ENOSYS;
    char *load = NULL;
    if (sd_bus_get_property_string(u->bus, SYSTEMD, u->path, UNIT, "LoadState", NULL, &load) < 0) return -EIO;
    bool found = !strcmp(load, "loaded");
    free(load);
    return found ? unit_state(u, running) : -ENOSYS;
}

struct reload_job { const char *path; int result; bool finished; };

static int job_removed(sd_bus_message *message, void *userdata, sd_bus_error *error) {
    (void)error;
    struct reload_job *job = userdata;
    uint32_t id;
    const char *path, *unit, *result;
    if (sd_bus_message_read(message, "uoss", &id, &path, &unit, &result) <= 0 ||
        !job->path || strcmp(path, job->path)) return 0;
    job->finished = true;
    job->result = !strcmp(result, "done") ? 0 : -EIO;
    return 0;
}

static int reload(struct unit *u) {
    int running, rc = unit_state(u, &running);
    if (rc || !running) return rc;
    sd_bus_message *queued = NULL;
    sd_bus_slot *slot = NULL;
    struct reload_job job = {0};
    rc = -EIO;
    if (sd_bus_match_signal(u->bus, &slot, SYSTEMD, MANAGER_PATH, MANAGER, "JobRemoved", job_removed, &job) < 0 ||
        sd_bus_call_method(u->bus, SYSTEMD, MANAGER_PATH, MANAGER, "Subscribe", NULL, NULL, "") < 0) goto done;
    if (sd_bus_call_method(u->bus, SYSTEMD, MANAGER_PATH, MANAGER, "ReloadUnit", NULL, &queued, "ss", u->name, "fail") < 0 ||
        sd_bus_message_read(queued, "o", &job.path) <= 0) goto unsubscribe;
    rc = -EUCLEAN;
    int64_t deadline = millis() + 10000;
    while (!job.finished) {
        int64_t remaining = deadline - millis();
        if (remaining <= 0) break;
        int processed = sd_bus_process(u->bus, NULL);
        if (processed < 0 || (!processed && sd_bus_wait(u->bus, (uint64_t)remaining * 1000) < 0)) break;
    }
    if (job.finished) rc = job.result;
unsubscribe:
    sd_bus_call_method(u->bus, SYSTEMD, MANAGER_PATH, MANAGER, "Unsubscribe", NULL, NULL, "");
done:
    sd_bus_slot_unref(slot);
    sd_bus_message_unref(queued);
    return rc;
}

static const char *param(const struct smbconf_service *s, const char *name) {
    for (uint32_t n = s->num_params; n; --n)
        if (key_is(s->param_names[n - 1], name)) return s->param_values[n - 1];
    return NULL;
}

static const char *str_or_empty(const char *s) { return s ? s : ""; }

static bool owned(const struct smbconf_service *s) {
    return !strcmp(str_or_empty(param(s, OWNER)), "1") && absolute(param(s, MOUNT));
}

/* Registry globals may be administrator-owned. Refuse configurations that
 * can hide text definitions from our collision scan or redirect the database. */
static int registry_globals(struct samba *s) {
    struct smbconf_service *global_settings = NULL;
    int rc = sbc(s->get_share(s->registry, s->frame, "global", &global_settings));
    if (rc == -ENOENT) return 0;
    if (rc) return rc;
    if (param(global_settings, "include") || param(global_settings, "state directory") ||
        param(global_settings, "clustering") || param(global_settings, "config file")) return -EINVAL;
    return 0;
}

int hv_samba_unit_detect(const char *name) {
    struct unit unit = {0};
    int running;
    int rc = unit_open(&unit, name, &running);
    unit_close(&unit);
    return rc == 0;
}

int hv_samba_status(const char *conf, const char *name, int *running) {
    if (!running) return -EINVAL;
    *running = 0;
    if (!tool("testparm") || !tool("pdbedit") || !tool("smbpasswd")) return -ENOSYS;
    struct unit unit = {0};
    struct samba s = {0};
    struct config c = {.s = &s};
    int rc = unit_open(&unit, name, running);
    if (!rc) rc = samba_open(&s);
    if (!rc) rc = check_config(&c, conf, true, -1);
    if (!rc) rc = open_registry(&s, conf);
    if (!rc) rc = registry_globals(&s);
    config_close(&c);
    samba_close(&s);
    unit_close(&unit);
    return rc;
}

static int write_all(int fd, const void *buf, size_t count) {
    const char *p = buf;
    while (count) {
        ssize_t n = write(fd, p, count);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -EIO;
        p += n;
        count -= (size_t)n;
    }
    return 0;
}

static int copy_file(int from, int to, const struct stat *original) {
    if (lseek(from, 0, SEEK_SET) < 0) return -EIO;
    char buf[16384];
    size_t remaining = (size_t)original->st_size;
    while (remaining) {
        ssize_t n = read(from, buf, remaining < sizeof buf ? remaining : sizeof buf);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || write_all(to, buf, (size_t)n)) return -EIO;
        remaining -= (size_t)n;
    }
    if (fchown(to, original->st_uid, original->st_gid) || fchmod(to, original->st_mode & 07777) || copy_attrs(from, to))
        return -EIO;
    return 0;
}

static bool unchanged(const char *path, const struct stat *old, bool renamed) {
    struct stat current, ref = *old;
    if (lstat(path, &current)) return false;
    if (renamed) ref.st_ctim = current.st_ctim;
    return same_file(&current, &ref);
}

static int setup_registry(struct samba *s, const char *conf, const struct config *c, bool already_enabled) {
    int rc = open_registry(s, conf);
    uint32_t count;
    struct smbconf_service **services;
    if (!rc) rc = sbc(s->get_config(s->registry, s->frame, &count, &services));
    if (rc) return rc;
    for (uint32_t i = 0; i < count; ++i) {
        struct smbconf_service *service = services[i];
        /* Setup must not activate pre-existing registry globals (which may
         * override the administrator's text settings) or shadow text shares. */
        if (global(service->name)) {
            if (service->num_params) return -EEXIST;
        } else if (!already_enabled || text_share(c, service->name)) return -EEXIST;
    }
    return 0;
}

int hv_samba_setup(const char *conf, const char *name) {
    if (!absolute(conf)) return -EINVAL;
    if (!tool("testparm") || !tool("pdbedit") || !tool("smbpasswd")) return -ENOSYS;
    struct unit unit = {0};
    struct samba s = {0};
    struct config old = {.s = &s}, candidate = {.s = &s, .collect = true};
    int running, original_fd = -1, stage_fd = -1, backup_fd = -1, dir = -1;
    struct stat original, installed;
    char *parent = NULL, *stage = NULL, *backup = NULL;
    bool exists = false, stage_exists = false, backup_complete = false;
    int rc = unit_open(&unit, name, &running);
    if (!rc) rc = samba_open(&s);
    if (rc) goto done;
    original_fd = open(conf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (original_fd >= 0) {
        exists = true;
        if (fstat(original_fd, &original)) { rc = -EIO; goto done; }
        if (!S_ISREG(original.st_mode) || original.st_size < 0 || original.st_size > CAP || original.st_nlink != 1) {
            rc = -EINVAL;
            goto done;
        }
        rc = check_config(&old, conf, false, -1);
        if (rc) goto done;
        if (old.included && old.registry_enabled) {
            rc = open_registry(&s, conf);
            if (!rc) rc = registry_globals(&s);
            goto done;
        }
    } else if (errno != ENOENT) {
        rc = errno == ELOOP ? -EINVAL : -EIO;
        goto done;
    }
    rc = -EIO;
    parent = strdup(conf);
    if (!parent || asprintf(&stage, "%s.hivedenz-stage.XXXXXX", conf) < 0) goto done;
    char *slash = strrchr(parent, '/');
    if (slash == parent) slash[1] = '\0';
    else *slash = '\0';
    dir = open(parent, O_RDONLY | O_CLOEXEC | O_DIRECTORY);
    if (dir < 0) goto done;
    stage_fd = mkostemp(stage, O_CLOEXEC);
    if (stage_fd < 0) goto done;
    stage_exists = true;
    /* Preserve every original byte. Two newlines end a final continued line. */
    static const char addition[] = "\n\n[global]\n\tinclude = registry\n";
    if ((exists && copy_file(original_fd, stage_fd, &original)) ||
        write_all(stage_fd, addition, sizeof addition - 1) || fsync(stage_fd) || fstat(stage_fd, &installed)) goto done;
    /* Validate before renaming. Registry init uses the candidate's state dir
     * but not its registry globals; the validator must check the final view. */
    rc = scan_config(&candidate, stage);
    if (!rc) rc = setup_registry(&s, stage, &candidate, old.registry_enabled);
    if (rc) goto done;
    config_close(&candidate);
    candidate = (struct config){.s = &s};
    rc = check_config(&candidate, stage, true, -1);
    if (rc) goto done;
    rc = -EIO;
    if (exists) {
        if (!unchanged(conf, &original, false)) { rc = -EEXIST; goto done; }
        if (asprintf(&backup, "%s.hivedenz-backup.XXXXXX", conf) < 0) goto done;
        backup_fd = mkostemp(backup, O_CLOEXEC);
        if (backup_fd < 0 || copy_file(original_fd, backup_fd, &original) || fsync(backup_fd) || fsync(dir)) goto done;
        if (!unchanged(conf, &original, false)) { rc = -EEXIST; goto done; }
        backup_complete = true;
        if (renameat2(AT_FDCWD, stage, AT_FDCWD, conf, RENAME_EXCHANGE)) goto done;
        if (!unchanged(stage, &original, true)) {
            rc = unchanged(conf, &installed, true) && !renameat2(AT_FDCWD, stage, AT_FDCWD, conf, RENAME_EXCHANGE) &&
                !fsync(dir) ? -EEXIST : -EUCLEAN;
            if (rc == -EUCLEAN) stage_exists = false; /* preserve the displaced file */
            goto done;
        }
    } else {
        if (renameat2(AT_FDCWD, stage, AT_FDCWD, conf, RENAME_NOREPLACE)) {
            if (errno == EEXIST) rc = -EEXIST;
            goto done;
        }
        stage_exists = false;
    }
    rc = fsync(dir) ? -EIO : reload(&unit);
    if (rc) {
        int restored = -1;
        if (unchanged(conf, &installed, true)) {
            restored = exists ? renameat2(AT_FDCWD, stage, AT_FDCWD, conf, RENAME_EXCHANGE)
                              : renameat2(AT_FDCWD, conf, AT_FDCWD, stage, RENAME_NOREPLACE);
        }
        stage_exists = restored == 0;
        if (restored || !unchanged(stage, &installed, true) || fsync(dir) || reload(&unit)) {
            stage_exists = false; /* do not delete recovery material on uncertainty */
            rc = -EUCLEAN;
        } else rc = -EIO;
    }
done:
    if (stage_exists) unlink(stage);
    if (backup_fd >= 0 && !backup_complete) unlink(backup);
    if (dir >= 0) close(dir);
    if (backup_fd >= 0) close(backup_fd);
    if (stage_fd >= 0) close(stage_fd);
    if (original_fd >= 0) close(original_fd);
    free(parent); free(stage); free(backup);
    config_close(&candidate);
    config_close(&old);
    samba_close(&s);
    unit_close(&unit);
    return rc;
}

int hv_samba_shares(const char *conf,
    int (*emit)(void *, const char *, const char *, const char *, const char *, const char *), void *ctx) {
    if (!emit) return -EINVAL;
    struct samba s = {0};
    struct config c = {.s = &s, .collect = true};
    int rc = samba_open(&s);
    if (!rc) rc = check_config(&c, conf, true, -1);
    if (!rc) rc = open_registry(&s, conf);
    if (!rc) rc = registry_globals(&s);
    uint32_t count = 0;
    struct smbconf_service **services;
    if (!rc) rc = sbc(s.get_config(s.registry, s.frame, &count, &services));
    for (uint32_t i = 0; !rc && i < count; ++i) {
        struct smbconf_service *share = services[i];
        if (global(share->name) || text_share(&c, share->name)) continue;
        const char *mount = owned(share) ? param(share, MOUNT) : NULL;
        const char *valid = mount && !strcmp(str_or_empty(param(share, "available")), "no") ? "" : param(share, "valid users");
        rc = emit(ctx, share->name, str_or_empty(param(share, "path")), mount,
            str_or_empty(valid), str_or_empty(param(share, "write list")));
    }
    for (size_t i = 0; !rc && i < c.count;) {
        const struct text_share *share = &c.shares[i++];
        const char *path = share->path;
        while (i < c.count && key_is(share->name, c.shares[i].name)) {
            share = &c.shares[i++];
            if (share->path) path = share->path;
        }
        rc = emit(ctx, share->name, str_or_empty(path), NULL, "", "");
    }
    config_close(&c);
    samba_close(&s);
    return rc;
}

static bool has_user(const char *list, const char *name, size_t n) {
    for (const char *p = list; *p;) {
        size_t k = strcspn(p, " ");
        if (k == n && !strncasecmp(p, name, n)) return true;
        p += k;
        if (*p) ++p;
    }
    return false;
}

static bool grants(const char *list, const char *all) {
    if (!list || strlen(list) > 16384) return false;
    for (const char *p = list; *p;) {
        size_t n = strcspn(p, " ");
        if (!username(p, n) || (all && !has_user(all, p, n))) return false;
        p += n;
        if (*p && !*++p) return false;
    }
    return true;
}

struct setting { const char *name, *value; };

static int restore(struct samba *s, const struct smbconf_service *before, const char *name) {
    if (!before) return sbc(s->remove(s->registry, name));
    int rc = sbc(s->create(s->registry, before->name));
    const char **includes = NULL;
    uint32_t count = 0;
    for (uint32_t i = 0; i < before->num_params && !rc; ++i) {
        if (key_is(before->param_names[i], "include")) {
            if (!includes) includes = calloc(before->num_params, sizeof *includes);
            if (!includes) rc = -EIO;
            else includes[count++] = before->param_values[i];
        } else rc = sbc(s->set(s->registry, before->name, before->param_names[i], before->param_values[i]));
    }
    if (!rc && count) rc = sbc(s->set_includes(s->registry, before->name, count, includes));
    free(includes);
    return rc;
}

static bool same_share(const struct smbconf_service *a, const struct smbconf_service *b) {
    if (!a || !b) return a == b;
    if (strcmp(a->name, b->name) || a->num_params != b->num_params) return false;
    for (uint32_t i = 0; i < a->num_params; ++i)
        if (strcmp(a->param_names[i], b->param_names[i]) || strcmp(a->param_values[i], b->param_values[i])) return false;
    return true;
}

static int read_share(struct samba *s, const char *name, struct smbconf_service **share) {
    *share = NULL;
    int rc = sbc(s->get_share(s->registry, s->frame, name, share));
    if (rc == -ENOENT) { *share = NULL; return 0; }
    return rc;
}

static int finish_transaction(struct samba *s, int rc) {
    if (rc) return s->cancel(s->registry) ? -EUCLEAN : rc;
    return s->commit(s->registry) ? -EUCLEAN : 0;
}

int hv_samba_share(const char *conf, const char *unit_name, int action, const char *name, const char *path,
    const char *mount, const char *read_users, const char *write_users, const char *guard) {
    if (!share_name(name) || action < 0 || action > 2) return -EINVAL;
    bool acl_only = action == 1 && !path && !mount && !guard;
    if (action != 2 && ((!acl_only && (!absolute(path) || !absolute(mount) || !literal(guard, 4 * PATH_MAX))) ||
        !grants(read_users, NULL) || !grants(write_users, read_users))) return -EINVAL;
    int running;
    struct unit unit = {0};
    struct samba s = {0};
    struct config c = {.s = &s, .collect = true};
    int rc = unit_open(&unit, unit_name, &running);
    if (!rc) rc = samba_open(&s);
    if (!rc) rc = check_config(&c, conf, true, -1);
    if (!rc && text_share(&c, name)) rc = -EEXIST;
    if (!rc) rc = open_registry(&s, conf);
    if (!rc) rc = sbc(s.start(s.registry));
    if (rc) goto done;
    struct smbconf_service *before, *after = NULL;
    rc = registry_globals(&s);
    if (!rc) rc = read_share(&s, name, &before);
    if (!rc) {
        if (action == 0) rc = before ? -EEXIST : sbc(s.create(s.registry, name));
        else if (!before) rc = -ENOENT;
        else if (!owned(before)) rc = -EEXIST;
        else if (action == 2) rc = sbc(s.remove(s.registry, name));
    }
    if (!rc && action != 2) {
        const struct setting access[] = {
            {"available", *read_users ? "yes" : "no"}, {"valid users", read_users}, {"write list", write_users},
        };
        const struct setting location[] = {
            {OWNER, "1"}, {MOUNT, mount}, {"path", path}, {"read only", "yes"},
            {"guest ok", "no"}, {"guest only", "no"}, {"force user", ""}, {"force group", ""},
            {"admin users", ""}, {"read list", ""}, {"printable", "no"}, {"follow symlinks", "no"}, {"wide links", "no"},
            {"msdfs root", "no"}, {"msdfs proxy", ""},
            {"preexec", ""}, {"postexec", ""}, {"root postexec", ""}, {"root preexec", guard}, {"root preexec close", "yes"},
        };
        for (size_t i = 0; i < sizeof access / sizeof access[0] && !rc; ++i)
            rc = sbc(s.set(s.registry, name, access[i].name, access[i].value));
        for (size_t i = 0; !acl_only && i < sizeof location / sizeof location[0] && !rc; ++i)
            rc = sbc(s.set(s.registry, name, location[i].name, location[i].value));
    }
    if (!rc) rc = read_share(&s, name, &after);
    rc = finish_transaction(&s, rc);
    if (rc || !reload(&unit)) goto done;

    /* Reload failed after the commit. Undo only if another registry writer
     * hasn't touched this share since our transaction. */
    rc = sbc(s.start(s.registry));
    if (!rc) {
        struct smbconf_service *current;
        rc = read_share(&s, name, &current);
        if (!rc && !same_share(after, current)) rc = -EUCLEAN;
        if (!rc && current && before) rc = sbc(s.remove(s.registry, name));
        if (!rc) rc = restore(&s, before, name);
        rc = finish_transaction(&s, rc);
    }
    rc = rc || reload(&unit) ? -EUCLEAN : -EIO;
done:
    config_close(&c);
    samba_close(&s);
    unit_close(&unit);
    return rc;
}

/* Verbose listing yields account flags without exposing password hashes. */
static int inventory(const char *conf, int (*emit)(void *, const char *, int), void *ctx, bool all) {
    const char *argv[] = {tool("pdbedit"), "-d", "0", "-s", conf, "-L", "-v", NULL};
    char *output;
    int rc = command(argv, NULL, false, &output);
    if (rc) return rc;
    char *cursor = output, *line;
    while (!rc && (line = strsep(&cursor, "\n"))) {
        static const char unix_key[] = "Unix username:";
        if (strcmp(line, "---------------")) continue;
        line = strsep(&cursor, "\n");
        if (!line || strncmp(line, unix_key, sizeof unix_key - 1)) { rc = -EIO; break; }
        char *name = trim(line + sizeof unix_key - 1);
        char *nt = strsep(&cursor, "\n"), *flags = strsep(&cursor, "\n"), *sid = strsep(&cursor, "\n");
        static const char flag_key[] = "Account Flags:";
        if (!nt || strncmp(nt, "NT username:", 12) || !flags || strncmp(flags, flag_key, sizeof flag_key - 1) ||
            !sid || strncmp(sid, "User SID:", 9)) { rc = -EIO; break; }
        flags = trim(flags + sizeof flag_key - 1);
        size_t n = strlen(flags);
        if (n < 2 || flags[0] != '[' || flags[n - 1] != ']') { rc = -EIO; break; }
        bool normal = strchr(flags, 'U') && !strpbrk(flags, "IWS");
        if ((normal || all) && username(name, strlen(name)))
            rc = emit(ctx, name, normal ? (strchr(flags, 'D') == NULL) : -1);
    }
    free(output);
    return rc;
}

static uid_t min_uid(void) {
    FILE *f = fopen("/etc/login.defs", "re");
    if (!f) return 1000;
    unsigned int uid = 1000;
    char line[256];
    while (fgets(line, sizeof line, f)) {
        char key[64];
        unsigned int value;
        if (sscanf(line, "%63s %u", key, &value) == 2 && !strcmp(key, "UID_MIN") && value > uid) uid = value;
    }
    fclose(f);
    return (uid_t)uid;
}

static int safe_groups(const struct passwd *pw) {
    static const char *const privileged[] = {
        "root", "wheel", "sudo", "admin", "adm", "operator", "disk", "shadow", "docker", "lxd", "incus", "libvirt",
    };
    int count = 16;
    gid_t initial[16], *ids = initial;
    if (getgrouplist(pw->pw_name, pw->pw_gid, ids, &count) < 0) {
        if (count < 16 || count > 65536) return -EIO;
        ids = malloc((size_t)count * sizeof *ids);
        if (!ids) return -EIO;
        if (getgrouplist(pw->pw_name, pw->pw_gid, ids, &count) < 0) { free(ids); return -EIO; }
    }
    int rc = 0;
    char buf[16384];
    for (int i = 0; i < count && !rc; ++i) {
        if (ids[i] == 0) { rc = -EINVAL; break; }
        struct group gr, *result;
        if (getgrgid_r(ids[i], &gr, buf, sizeof buf, &result)) { rc = -EIO; break; }
        if (!result) continue;
        for (size_t j = 0; j < sizeof privileged / sizeof privileged[0]; ++j)
            if (!strcmp(gr.gr_name, privileged[j])) { rc = -EINVAL; break; }
    }
    if (ids != initial) free(ids);
    return rc;
}

static int eligible(const char *name, uid_t minimum) {
    struct passwd entry, *pw = NULL;
    char local[4096], *buf = local;
    size_t size = sizeof local;
    int err;
    while ((err = getpwnam_r(name, &entry, buf, size, &pw)) == ERANGE && size < 1024 * 1024) {
        if (buf != local) free(buf);
        size *= 2;
        if (!(buf = malloc(size))) return -EIO;
    }
    int rc = err && err != ENOENT && err != ESRCH ? -EIO : -ENOENT;
    if (!err && pw) {
        if (pw->pw_uid < minimum || (pw->pw_uid >= 61184 && pw->pw_uid <= 65535) ||
            pw->pw_uid == (uid_t)-1 || strcmp(pw->pw_name, name) ||
            !strcasecmp(name, "nobody") || !strcasecmp(name, "root"))
            rc = -EINVAL;
        else rc = safe_groups(pw);
    }
    if (buf != local) free(buf);
    return rc;
}

struct users_output {
    const char *guest;
    uid_t minimum;
    int (*emit)(void *, const char *, int);
    void *ctx;
};

static int emit_eligible(void *ctx, const char *name, int enabled) {
    struct users_output *output = ctx;
    if (!strcasecmp(name, output->guest)) return 0;
    int rc = eligible(name, output->minimum);
    if (rc == -EINVAL || rc == -ENOENT) return 0;
    return rc ? rc : output->emit(output->ctx, name, enabled);
}

int hv_samba_users(const char *conf, int (*emit)(void *, const char *, int), void *ctx) {
    if (!emit) return -EINVAL;
    struct samba s = {0};
    struct config c = {.s = &s};
    int rc = samba_open(&s);
    if (!rc) rc = check_config(&c, conf, true, -1);
    if (!rc) {
        struct users_output output = {.guest = c.guest, .minimum = min_uid(), .emit = emit, .ctx = ctx};
        rc = inventory(conf, emit_eligible, &output, false);
    }
    config_close(&c);
    samba_close(&s);
    return rc;
}

struct found_user { const char *name; bool found, exact; int enabled; };

static int find_user(void *ctx, const char *name, int enabled) {
    struct found_user *user = ctx;
    if (strcasecmp(name, user->name)) return 0;
    if (user->found) return -EIO;
    user->found = true;
    user->exact = !strcmp(name, user->name);
    user->enabled = enabled;
    return 0;
}

int hv_samba_user(const char *conf, int action, const char *name, const char *password, int create_linux) {
    if (!name || !username(name, strlen(name)) || !strcasecmp(name, "root") || !strcasecmp(name, "nobody") ||
        action < 0 || action > 4 || (create_linux && action != 0)) return -EINVAL;
    bool with_password = action <= 1;
    /* Samba reads each password using fgets() with a 256-byte buffer. The
     * newline must fit along with the password and terminating NUL. */
    if (with_password && (!password || !*password || strlen(password) > 254 || strpbrk(password, "\r\n"))) return -EINVAL;
    struct samba s = {0};
    struct config c = {.s = &s};
    int rc = samba_open(&s);
    if (!rc) rc = check_config(&c, conf, true, action);
    if (!rc && !strcasecmp(name, c.guest)) rc = -EINVAL;
    struct found_user user = {.name = name};
    if (!rc) rc = inventory(conf, find_user, &user, true);
    if (!rc && !tool("smbpasswd")) rc = -ENOSYS;
    if (rc) goto done;
    if (action == 0 && user.found) { rc = -EEXIST; goto done; }
    if (action != 0 && !user.found) { rc = -ENOENT; goto done; }
    /* Local smbpasswd reset can otherwise enable a disabled account. */
    if (user.found && (!user.exact || user.enabled < 0 || (action == 1 && !user.enabled))) {
        rc = -EINVAL;
        goto done;
    }
    uid_t minimum = min_uid();
    rc = eligible(name, minimum);
    bool created = false;
    if (create_linux) {
        if (rc != -ENOENT) { if (!rc) rc = -EEXIST; goto done; }
        const char *nologin = tool("nologin");
        if (!nologin) { rc = -ENOSYS; goto done; }
        char uid_min[32];
        snprintf(uid_min, sizeof uid_min, "UID_MIN=%ju", (uintmax_t)minimum);
        const char *argv[] = {tool("useradd"), "--no-create-home", "--home-dir", ACCOUNT_HOME, "--shell", nologin,
            "--password", "!", "--comment", ACCOUNT_COMMENT, "--user-group",
            "--key", uid_min, "--key", "SUB_UID_COUNT=0", "--key", "SUB_GID_COUNT=0", "--", name, NULL};
        rc = command(argv, NULL, false, NULL);
        if (rc) {
            if (rc == -EIO && eligible(name, minimum) != -ENOENT) rc = -EUCLEAN;
            goto done;
        }
        created = true;
        rc = eligible(name, minimum);
        if (rc) { rc = -EUCLEAN; goto done; }
    } else if (rc) goto done;
    if ((action == 2 && !user.enabled) || (action == 3 && user.enabled)) goto done;
    const char *options[] = {"-a", NULL, "-d", "-e", "-x"};
    const char *argv[12] = {tool("smbpasswd"), "-L", "-c", conf, "-D", "0", "-s"};
    size_t i = 7;
    if (options[action]) argv[i++] = options[action];
    argv[i++] = "--";
    argv[i] = name;
    rc = command(argv, with_password ? password : NULL, false, NULL);
    if (rc && created) rc = -EUCLEAN; /* never delete the now-existing Linux account */
    else if (rc == -EIO && action == 0) {
        struct found_user after = {.name = name};
        if (inventory(conf, find_user, &after, true) || after.found) rc = -EUCLEAN;
    }
done:
    config_close(&c);
    samba_close(&s);
    return rc;
}
