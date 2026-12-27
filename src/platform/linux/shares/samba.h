#pragma once

/* Serialize calls; Samba's loadparm and registry libraries hold process globals. */
int hv_samba_unit_detect(const char *unit);
int hv_samba_status(const char *conf, const char *unit, int *running);
int hv_samba_setup(const char *conf, const char *unit);
int hv_samba_shares(const char *conf,
    int (*emit)(void *, const char *name, const char *path, const char *mount,
        const char *read_users, const char *write_users), void *ctx);
/* 0 create, 1 update, 2 delete. On update, all of path/mount/guard may be NULL
 * for an ACL-only change. read_users includes write_users. */
int hv_samba_share(const char *conf, const char *unit, int action, const char *name,
    const char *path, const char *mount, const char *read_users, const char *write_users,
    const char *guard);
int hv_samba_users(const char *conf, int (*emit)(void *, const char *name, int enabled), void *ctx);
/* 0 enroll, 1 reset, 2 disable, 3 enable, 4 remove (Samba only). */
int hv_samba_user(const char *conf, int action, const char *name, const char *password, int create_linux);
