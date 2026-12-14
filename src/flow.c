#include "flow.h"
#include "log.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define FLOW_PATH_MAX 256
#define FLOW_TMP_MAX 512
#define FLOW_LOCK_NAME ".lock"
#define FLOW_STALE_TMP_AGE_SEC 60
#define FLOW_MAX_ATTEMPTS 64

struct ctp_flow {
    char dir[FLOW_PATH_MAX]; // without trailing '/'
    int lock_fd;
};

static unsigned long long g_flow_seq = 0;

/*
 * CTP flow files (*.con) go to <base>/<root>/<broker>/<user>/<pid>-<seq>/.
 *
 * Linux: /dev/shm, a tmpfs, as the SDK expects.
 * macOS: there is no /dev/shm; $TMPDIR is a per-user directory under
 * /var/folders, which is both writable and private, unlike /tmp.
 * CTPC_FLOW_DIR overrides either.
 */
static const char * flow_base(void) {
    const char * env = getenv("CTPC_FLOW_DIR");
    if (env != NULL && env[0] == '/')
        return env;
#ifdef __APPLE__
    env = getenv("TMPDIR");
    if (env != NULL && env[0] == '/')
        return env;
    return "/tmp";
#else
    return "/dev/shm";
#endif
}

// mkdir one level, then make sure it is a real directory owned by us.
static int flow_mkdir_owned(const char * path) {
    struct stat st;
    if (mkdir(path, 0700) != 0 && errno != EEXIST) {
        log_error("flow path | mkdir %s | %s", path, strerror(errno));
        return -1;
    }
    if (lstat(path, &st) != 0) {
        log_error("flow path | lstat %s | %s", path, strerror(errno));
        return -1;
    }
    if (!S_ISDIR(st.st_mode) || st.st_uid != getuid()) {
        log_error("flow path | %s is not a directory owned by uid %d", path, (int)getuid());
        return -1;
    }
    return 0;
}

// Match "<digits>-<digits>" (a live or stale per-instance leaf directory).
static bool is_digits_dash_digits(const char * s) {
    if (s == NULL || !isdigit((unsigned char)*s))
        return false;
    while (isdigit((unsigned char)*s))
        s++;
    if (*s != '-')
        return false;
    s++;
    if (!isdigit((unsigned char)*s))
        return false;
    while (isdigit((unsigned char)*s))
        s++;
    return *s == '\0';
}

static bool is_tmp_dir_name(const char * name) {
    return strncmp(name, ".tmp-", 5) == 0 && is_digits_dash_digits(name + 5);
}

static bool is_con_file(const char * name) {
    size_t len = strlen(name);
    return len > 4 && strcmp(name + len - 4, ".con") == 0;
}

// Remove only known CTP flow files (*.con) and ".lock" inside dir, then rmdir.
// Never recurses and never removes unrelated files.
static void flow_cleanup_dir(const char * dir) {
    DIR * d = opendir(dir);
    if (d == NULL)
        return;

    struct dirent * ent;
    while ((ent = readdir(d)) != NULL) {
        const char * name = ent->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0)
            continue;
        if (!is_con_file(name))
            continue;

        char file[FLOW_TMP_MAX];
        int n = snprintf(file, sizeof(file), "%s/%s", dir, name);
        if (n < 0 || (size_t)n >= sizeof(file))
            continue;

        struct stat st;
        if (lstat(file, &st) == 0 && !S_ISDIR(st.st_mode)) {
            if (unlink(file) != 0 && errno != ENOENT)
                log_debug("flow path | unlink %s | %s", file, strerror(errno));
        }
    }
    closedir(d);

    char lock_path[FLOW_TMP_MAX];
    int ln = snprintf(lock_path, sizeof(lock_path), "%s/%s", dir, FLOW_LOCK_NAME);
    if (ln > 0 && (size_t)ln < sizeof(lock_path)) {
        if (unlink(lock_path) != 0 && errno != ENOENT)
            log_debug("flow path | unlink %s | %s", lock_path, strerror(errno));
    }

    if (rmdir(dir) != 0 && errno != ENOENT)
        log_debug("flow path | rmdir %s | %s", dir, strerror(errno));
}

// Try to reap one stale "<pid>-<seq>" (or ancient ".tmp-<pid>-<seq>") directory.
// Only removes it after acquiring an exclusive non-blocking flock on ".lock"
// (which proves the owning process has exited/crashed) and verifying the lock
// path still points to the same inode.
static void flow_try_reap_child(const char * child, bool is_tmp, const struct stat * dir_st) {
    char lock_path[FLOW_TMP_MAX];
    int n = snprintf(lock_path, sizeof(lock_path), "%s/%s", child, FLOW_LOCK_NAME);
    if (n < 0 || (size_t)n >= sizeof(lock_path))
        return;

    int fd = open(lock_path, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        // An ancient ".tmp-*" directory without ".lock" could come from a crash
        // right after mkdir(); remove it only when empty and old enough.
        if (is_tmp && errno == ENOENT) {
            time_t now = time(NULL);
            if (now != (time_t)-1 && dir_st->st_mtime <= now - FLOW_STALE_TMP_AGE_SEC) {
                (void)rmdir(child);
            }
        }
        return;
    }

    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return;
    }

    struct stat fst, lst;
    uid_t uid = getuid();
    bool same_file = fstat(fd, &fst) == 0 &&
        lstat(lock_path, &lst) == 0 &&
        S_ISREG(fst.st_mode) &&
        fst.st_uid == uid &&
        fst.st_dev == lst.st_dev &&
        fst.st_ino == lst.st_ino;

    if (same_file) {
        flow_cleanup_dir(child);
    }

    // Release the flock only after unlinking .lock and rmdir(child).
    close(fd);
}

// Best-effort lazy cleanup of stale per-instance directories under parent.
static void flow_reap_stale(const char * parent) {
    DIR * d = opendir(parent);
    if (d == NULL)
        return;

    uid_t uid = getuid();
    time_t now = time(NULL);
    struct dirent * ent;
    while ((ent = readdir(d)) != NULL) {
        const char * name = ent->d_name;
        bool is_inst = is_digits_dash_digits(name);
        bool is_tmp = !is_inst && is_tmp_dir_name(name);
        if (!is_inst && !is_tmp)
            continue;

        char child[FLOW_TMP_MAX];
        int n = snprintf(child, sizeof(child), "%s/%s", parent, name);
        if (n < 0 || (size_t)n >= sizeof(child))
            continue;

        struct stat st;
        if (lstat(child, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != uid)
            continue;

        if (is_tmp && now != (time_t)-1 && st.st_mtime > now - FLOW_STALE_TMP_AGE_SEC)
            continue;

        flow_try_reap_child(child, is_tmp, &st);
    }

    closedir(d);
}

// Build and create <base>/<root>/<broker>/<user> into parent (no trailing '/').
static int flow_build_parent(char * parent, size_t n,
    const char * root, const char * broker, const char * user) {
    const char * parts[3] = { root, broker, user };
    const char * base = flow_base();
    int base_len = snprintf(parent, n, "%s", base);
    if (base_len < 0 || (size_t)base_len >= n) {
        log_error("flow path | base too long: %s", base);
        return -1;
    }
    size_t len = (size_t)base_len;

    // A base from the environment may end with '/'; do not double it.
    while (len > 0 && parent[len - 1] == '/')
        parent[--len] = '\0';

    for (int i = 0; i < 3; i++) {
        const char * p = (parts[i] && parts[i][0]) ? parts[i] : "_";
        if (strchr(p, '/') || strcmp(p, ".") == 0 || strcmp(p, "..") == 0) {
            log_error("flow path | invalid component: %s", p);
            return -1;
        }
        int r = snprintf(parent + len, n - len, "/%s", p);
        if (r < 0 || (size_t)r >= n - len) {
            parent[len] = '\0';
            log_error("flow path | too long: %s/%s", parent, p);
            return -1;
        }
        len += (size_t)r;
        if (flow_mkdir_owned(parent) != 0)
            return -1;
    }
    return 0;
}

struct ctp_flow * ctp_flow_acquire(const char * root, const char * broker, const char * user,
    char * out, size_t out_size) {
    size_t max_final = FLOW_PATH_MAX;
    if (out != NULL && out_size > 0 && out_size < max_final)
        max_final = out_size;
    if (out != NULL && out_size == 0) {
        log_error("flow path | output buffer too small");
        return NULL;
    }

    char parent[FLOW_PATH_MAX];
    if (flow_build_parent(parent, max_final, root, broker, user) != 0)
        return NULL;

    // Reap stale directories left by crashed processes before creating ours
    // (also avoids colliding with a reused PID in container environments).
    flow_reap_stale(parent);

    unsigned long pid = (unsigned long)getpid();
    for (int attempt = 0; attempt < FLOW_MAX_ATTEMPTS; attempt++) {
        unsigned long long seq = __atomic_add_fetch(&g_flow_seq, 1, __ATOMIC_RELAXED);

        char final_dir[FLOW_PATH_MAX];
        int fn = snprintf(final_dir, max_final, "%s/%lu-%llu", parent, pid, seq);
        // Reserve 1 byte for trailing '/' required by CTP SDK plus NUL terminator.
        if (fn < 0 || (size_t)fn + 1 >= max_final) {
            log_error("flow path | too long: %s/%lu-%llu/", parent, pid, seq);
            return NULL;
        }

        char tmp_dir[FLOW_TMP_MAX];
        int tn = snprintf(tmp_dir, sizeof(tmp_dir), "%s/.tmp-%lu-%llu", parent, pid, seq);
        if (tn < 0 || (size_t)tn >= sizeof(tmp_dir)) {
            log_error("flow path | staging path too long under %s", parent);
            return NULL;
        }

        if (mkdir(tmp_dir, 0700) != 0) {
            if (errno == EEXIST)
                continue;
            log_error("flow path | mkdir %s | %s", tmp_dir, strerror(errno));
            return NULL;
        }

        char lock_path[FLOW_TMP_MAX];
        int ln = snprintf(lock_path, sizeof(lock_path), "%s/%s", tmp_dir, FLOW_LOCK_NAME);
        if (ln < 0 || (size_t)ln >= sizeof(lock_path)) {
            (void)rmdir(tmp_dir);
            log_error("flow path | lock path too long under %s", tmp_dir);
            return NULL;
        }

        int fd = open(lock_path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
        if (fd < 0) {
            int err = errno;
            (void)rmdir(tmp_dir);
            log_error("flow path | open %s | %s", lock_path, strerror(err));
            return NULL;
        }

        if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
            int err = errno;
            (void)unlink(lock_path);
            (void)rmdir(tmp_dir);
            close(fd);
            log_error("flow path | flock %s | %s", lock_path, strerror(err));
            return NULL;
        }

        // Publish only after .lock is created and exclusively locked, so no
        // concurrent reaper can ever observe an unlocked "<pid>-<seq>" dir.
        if (rename(tmp_dir, final_dir) != 0) {
            int err = errno;
            (void)unlink(lock_path);
            (void)rmdir(tmp_dir);
            close(fd);
            if (err == EEXIST || err == ENOTEMPTY)
                continue;
            log_error("flow path | rename %s -> %s | %s", tmp_dir, final_dir, strerror(err));
            return NULL;
        }

        struct ctp_flow * flow = (struct ctp_flow *)calloc(1, sizeof(*flow));
        if (flow == NULL) {
            flow_cleanup_dir(final_dir);
            close(fd);
            log_error("flow path | out of memory");
            return NULL;
        }
        snprintf(flow->dir, sizeof(flow->dir), "%s", final_dir);
        flow->lock_fd = fd;

        if (out != NULL) {
            snprintf(out, out_size, "%s/", final_dir);
        }
        return flow;
    }

    log_error("flow path | failed to allocate unique directory under %s", parent);
    return NULL;
}

void ctp_flow_release(struct ctp_flow * flow) {
    if (flow == NULL)
        return;
    if (flow->dir[0] != '\0')
        flow_cleanup_dir(flow->dir);
    if (flow->lock_fd >= 0) {
        close(flow->lock_fd);
        flow->lock_fd = -1;
    }
    free(flow);
}
