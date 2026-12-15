// lifecycle: ctp_md_free / ctp_trader_free stop, drain queued messages,
// release flow handles, destroy msgq, and free structs without leaks.
// Built with ASan + UBSan over the full libctpc object set (offline).
#include "ctpc.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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

static void test_null_safety(void) {
    CHECK(ctp_md_stop(NULL) == 0, "ctp_md_stop(NULL) returns 0");
    CHECK(ctp_trader_stop(NULL) == 0, "ctp_trader_stop(NULL) returns 0");
    CHECK(ctp_md_drain(NULL) == 0, "ctp_md_drain(NULL) returns 0");
    CHECK(ctp_trader_drain(NULL) == 0, "ctp_trader_drain(NULL) returns 0");
    ctp_md_free(NULL);
    ctp_trader_free(NULL);
}

static void test_md_lifecycle(void) {
    ctp_md_t * md = ctp_md_new();
    CHECK(md != NULL, "ctp_md_new");
    CHECK(ctp_md_init(md, "tcp://127.0.0.1:1", "9999", "u1") == md, "ctp_md_init");

    // Pending messages must be drained and freed by ctp_md_free (checked by ASan/LSan).
    for (int i = 0; i < 4; i++) {
        ctp_rsp_t * r = ctp_rsp_new("OnRtnDepthMarketData", "", -1, true, NULL, 0, NULL, 0);
        CHECK(r != NULL, "ctp_rsp_new tick");
        r->rsp_typ = CTPC_RSP_TICK;
        ctp_md_send(md, r);
    }
    ctp_md_free(md);

    // ctp_md_init(NULL, ...) allocates; stop before free is idempotent.
    ctp_md_t * md2 = ctp_md_init(NULL, "tcp://127.0.0.1:2", "9999", "u2");
    CHECK(md2 != NULL, "ctp_md_init(NULL)");
    CHECK(ctp_md_stop(md2) == 1, "ctp_md_stop");
    ctp_md_free(md2);
}

static void test_trader_lifecycle(void) {
    char tmpl[] = "/tmp/ctpc_life_test_XXXXXX";
    char * base = mkdtemp(tmpl);
    CHECK(base != NULL, "mkdtemp");
    if (base != NULL)
        setenv("CTPC_FLOW_DIR", base, 1);

    ctp_trader_t * tr = ctp_trader_new();
    CHECK(tr != NULL, "ctp_trader_new");
    CHECK(ctp_trader_init(tr, "tcp://127.0.0.1:1", "9999", "u1", "p", "app", "auth") == tr, "ctp_trader_init");

    for (int i = 0; i < 4; i++) {
        ctp_rsp_t * r = ctp_rsp_new("OnRtnOrder", "", i + 1, true, NULL, 0, NULL, 0);
        CHECK(r != NULL, "ctp_rsp_new event");
        ctp_trader_send(tr, r);
    }
    ctp_trader_free(tr);

    // Failed start (bad SDK path) releases flow dir cleanly; free releases the rest.
    ctp_trader_t * tr2 = ctp_trader_init(NULL, "tcp://127.0.0.1:2", "9999", "u2", "p", "", "");
    CHECK(tr2 != NULL, "ctp_trader_init(NULL)");
    snprintf(tr2->trader_lib, sizeof(tr2->trader_lib), "%s", "/nonexistent/libthosttraderapi_se.so");
    CHECK(ctp_trader_start(tr2) == 0, "failed start returns 0");
    CHECK(tr2->_flow == NULL, "failed start leaves _flow NULL");
    CHECK(ctp_trader_stop(tr2) == 1, "ctp_trader_stop after failed start");
    ctp_trader_free(tr2);

    if (base != NULL) {
        unsetenv("CTPC_FLOW_DIR");
        char p[512];
        const char * rels[] = { "ctp_trader/9999/u2", "ctp_trader/9999", "ctp_trader" };
        for (size_t i = 0; i < sizeof(rels) / sizeof(rels[0]); i++) {
            snprintf(p, sizeof(p), "%s/%s", base, rels[i]);
            (void)rmdir(p);
        }
        (void)rmdir(base);
    }
}

static void test_repeated_alloc_free(void) {
    for (int i = 0; i < 32; i++) {
        ctp_md_t * md = ctp_md_init(NULL, "tcp://127.0.0.1:1", "9999", "loop");
        ctp_trader_t * tr = ctp_trader_init(NULL, "tcp://127.0.0.1:1", "9999", "loop", "p", "", "");
        CHECK(md != NULL && tr != NULL, "loop alloc %d", i);
        ctp_md_free(md);
        ctp_trader_free(tr);
    }
}

int main(void) {
    test_null_safety();
    test_md_lifecycle();
    test_trader_lifecycle();
    test_repeated_alloc_free();
    if (failures > 0) {
        fprintf(stderr, "lifecycle_test: %d failures\n", failures);
        return 1;
    }
    printf("lifecycle_test: ok\n");
    return 0;
}
