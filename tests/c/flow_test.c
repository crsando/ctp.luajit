// flow: per-instance flow directory isolation, normal cleanup, live-lock
// preservation across threads/processes, crash reaping (SIGKILL), and
// path/component validation. Built with ASan + UBSan.
#include "flow.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int failures;

#define CHECK(cond, ...) do { \
        if (!(cond)) { \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            fprintf(stderr, __VA_ARGS__); \
            fputc('\n', stderr); \
            failures++; \
        } \
    } while (0)

static bool path_exists(const char * path) {
    struct stat st;
    return lstat(path, &st) == 0;
}

static bool is_dir(const char * path) {
    struct stat st;
    return lstat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

static bool create_file(const char * dir_with_slash, const char * name) {
    char p[512];
    int n = snprintf(p, sizeof(p), "%s%s", dir_with_slash, name);
    if (n < 0 || (size_t)n >= sizeof(p))
        return false;
    int fd = open(p, O_CREAT | O_WRONLY | O_TRUNC, 0600);
    if (fd < 0)
        return false;
    close(fd);
    return true;
}

static void strip_trailing_slash(char * dst, size_t dst_size, const char * src) {
    snprintf(dst, dst_size, "%s", src);
    size_t len = strlen(dst);
    while (len > 1 && dst[len - 1] == '/')
        dst[--len] = '\0';
}

static void test_same_process_isolation(const char * base) {
    setenv("CTPC_FLOW_DIR", base, 1);

    char p1[256] = {0}, p2[256] = {0};
    struct ctp_flow * f1 = ctp_flow_acquire("ctp_trader", "9999", "u1", p1, sizeof(p1));
    struct ctp_flow * f2 = ctp_flow_acquire("ctp_trader", "9999", "u1", p2, sizeof(p2));

    CHECK(f1 != NULL, "first acquire succeeded");
    CHECK(f2 != NULL, "second acquire for same account succeeded");
    CHECK(strcmp(p1, p2) != 0, "distinct dirs: %s vs %s", p1, p2);
    CHECK(strlen(p1) > 1 && p1[strlen(p1) - 1] == '/', "p1 ends with '/': %s", p1);
    CHECK(strlen(p2) > 1 && p2[strlen(p2) - 1] == '/', "p2 ends with '/': %s", p2);
    CHECK(strstr(p1, "//") == NULL, "p1 has no double slash: %s", p1);

    char d1[256], d2[256];
    strip_trailing_slash(d1, sizeof(d1), p1);
    strip_trailing_slash(d2, sizeof(d2), p2);
    CHECK(is_dir(d1), "d1 exists while held (not reaped by f2)");
    CHECK(is_dir(d2), "d2 exists while held");

    CHECK(create_file(p1, "Private.con"), "create Private.con in p1");
    CHECK(create_file(p1, "DialogRsp.con"), "create DialogRsp.con in p1");
    CHECK(create_file(p2, "Private.con"), "create Private.con in p2");

    ctp_flow_release(f1);
    CHECK(!path_exists(d1), "d1 cleaned up on release");
    CHECK(is_dir(d2), "d2 unaffected when f1 released");

    ctp_flow_release(f2);
    CHECK(!path_exists(d2), "d2 cleaned up on release");
    ctp_flow_release(NULL);
}

static void test_preserve_unrelated_files(const char * base) {
    setenv("CTPC_FLOW_DIR", base, 1);

    char p[256] = {0};
    struct ctp_flow * f = ctp_flow_acquire("ctp_md", "9999", "keep", p, sizeof(p));
    CHECK(f != NULL, "acquire for unrelated file test");
    CHECK(create_file(p, "DialogRsp.con"), "create DialogRsp.con");
    CHECK(create_file(p, "notes.txt"), "create unrelated notes.txt");

    ctp_flow_release(f);

    char con[512], lockf[512], keepf[512], dir[256];
    strip_trailing_slash(dir, sizeof(dir), p);
    snprintf(con, sizeof(con), "%sDialogRsp.con", p);
    snprintf(lockf, sizeof(lockf), "%s.lock", p);
    snprintf(keepf, sizeof(keepf), "%snotes.txt", p);

    CHECK(!path_exists(con), "*.con removed on release");
    CHECK(!path_exists(lockf), ".lock removed on release");
    CHECK(path_exists(keepf), "unrelated file preserved");

    // tidy up test artifact
    unlink(keepf);
    rmdir(dir);
}

static void test_multiprocess_live_and_crash_reap(const char * base) {
    setenv("CTPC_FLOW_DIR", base, 1);

    int pipefd[2];
    CHECK(pipe(pipefd) == 0, "pipe");

    pid_t pid = fork();
    CHECK(pid >= 0, "fork");
    if (pid == 0) {
        close(pipefd[0]);
        char cp[256] = {0};
        struct ctp_flow * cf = ctp_flow_acquire("ctp_trader", "9999", "shared", cp, sizeof(cp));
        if (cf != NULL) {
            (void)create_file(cp, "Private.con");
            (void)create_file(cp, "Public.con");
            size_t len = strlen(cp) + 1;
            ssize_t w = write(pipefd[1], cp, len);
            (void)w;
        }
        close(pipefd[1]);
        // Stay alive holding flock until parent kills us with SIGKILL.
        for (;;)
            pause();
        _exit(0);
    }

    close(pipefd[1]);
    char child_path[256] = {0};
    ssize_t got = 0;
    while (got < (ssize_t)sizeof(child_path) - 1) {
        ssize_t r = read(pipefd[0], child_path + got, sizeof(child_path) - 1 - (size_t)got);
        if (r <= 0)
            break;
        got += r;
    }
    close(pipefd[0]);

    CHECK(got > 0 && child_path[0] == '/', "received child flow path: %s", child_path);
    char child_dir[256];
    strip_trailing_slash(child_dir, sizeof(child_dir), child_path);
    CHECK(is_dir(child_dir), "child flow dir exists");

    // While child is alive, parent acquires for the exact same account:
    // must get a distinct dir and must NOT reap child's live dir.
    char p1[256] = {0};
    struct ctp_flow * f1 = ctp_flow_acquire("ctp_trader", "9999", "shared", p1, sizeof(p1));
    CHECK(f1 != NULL, "parent acquire while child alive");
    CHECK(strcmp(p1, child_path) != 0, "parent got distinct dir from live child");
    CHECK(is_dir(child_dir), "live child dir NOT reaped");
    char child_con[512];
    snprintf(child_con, sizeof(child_con), "%sPrivate.con", child_path);
    CHECK(path_exists(child_con), "live child Private.con untouched");
    ctp_flow_release(f1);

    // Simulate abrupt crash (SIGKILL): child never runs ctp_flow_release().
    CHECK(kill(pid, SIGKILL) == 0, "kill child with SIGKILL");
    int status = 0;
    CHECK(waitpid(pid, &status, 0) == pid, "waitpid child");
    CHECK(is_dir(child_dir), "crashed child dir remains until next acquire");

    // Next acquire lazily reaps the crashed child's directory.
    char p2[256] = {0};
    struct ctp_flow * f2 = ctp_flow_acquire("ctp_trader", "9999", "shared", p2, sizeof(p2));
    CHECK(f2 != NULL, "acquire after child crash");
    CHECK(!path_exists(child_dir), "crashed child dir lazily reaped");
    ctp_flow_release(f2);
}

static void test_validation_and_bounds(const char * base) {
    // Trailing slashes in CTPC_FLOW_DIR must not produce "//".
    char base_slash[256];
    snprintf(base_slash, sizeof(base_slash), "%s///", base);
    setenv("CTPC_FLOW_DIR", base_slash, 1);

    char p[256] = {0};
    struct ctp_flow * f = ctp_flow_acquire("ctp_md", "", NULL, p, sizeof(p));
    CHECK(f != NULL, "empty broker/user falls back to '_'");
    CHECK(strstr(p, "//") == NULL, "trailing slashes collapsed: %s", p);
    CHECK(strstr(p, "/ctp_md/_/_/") != NULL, "fallback path contains /ctp_md/_/_/: %s", p);
    ctp_flow_release(f);

    // Invalid path components must be rejected.
    setenv("CTPC_FLOW_DIR", base, 1);
    CHECK(ctp_flow_acquire("ctp_trader", "../bad", "u", p, sizeof(p)) == NULL, "reject '../bad'");
    CHECK(ctp_flow_acquire("ctp_trader", "9999", "..", p, sizeof(p)) == NULL, "reject '..'");
    CHECK(ctp_flow_acquire("ctp_trader", "9999", ".", p, sizeof(p)) == NULL, "reject '.'");
    CHECK(ctp_flow_acquire("ctp_trader", "9999", "a/b", p, sizeof(p)) == NULL, "reject 'a/b'");

    // Oversized base must be rejected cleanly.
    char huge[320];
    huge[0] = '/';
    memset(huge + 1, 'd', sizeof(huge) - 2);
    huge[sizeof(huge) - 1] = '\0';
    setenv("CTPC_FLOW_DIR", huge, 1);
    CHECK(ctp_flow_acquire("ctp_trader", "9999", "u", p, sizeof(p)) == NULL, "reject oversized base");
}

static void remove_empty_tree(const char * base) {
    char p[512];
    const char * rels[] = {
        "ctp_trader/9999/u1",
        "ctp_trader/9999/shared",
        "ctp_trader/9999",
        "ctp_trader",
        "ctp_md/9999/keep",
        "ctp_md/9999",
        "ctp_md/_/_",
        "ctp_md/_",
        "ctp_md",
    };
    for (size_t i = 0; i < sizeof(rels) / sizeof(rels[0]); i++) {
        snprintf(p, sizeof(p), "%s/%s", base, rels[i]);
        (void)rmdir(p);
    }
    (void)rmdir(base);
}

int main(void) {
    char tmpl[] = "/tmp/ctpc_flow_test_XXXXXX";
    char * base = mkdtemp(tmpl);
    CHECK(base != NULL, "mkdtemp");
    if (base != NULL) {
        test_same_process_isolation(base);
        test_preserve_unrelated_files(base);
        test_multiprocess_live_and_crash_reap(base);
        test_validation_and_bounds(base);
        unsetenv("CTPC_FLOW_DIR");
        remove_empty_tree(base);
    }
    if (failures > 0) {
        fprintf(stderr, "flow_test: %d failures\n", failures);
        return 1;
    }
    printf("flow_test: ok\n");
    return 0;
}
