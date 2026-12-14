#ifndef CTPC_FLOW_H
#define CTPC_FLOW_H

#include <stddef.h>

// Per-instance CTP flow directory handle (designed for THOST_TERT_RESTART).
//
// Each acquire creates an isolated directory under:
//   <base>/<root>/<broker>/<user>/<pid>-<seq>/
// held alive by an exclusive flock(2) on ".lock". Normal stop cleans up its
// *.con files, ".lock" and leaf directory; directories left behind by crashed
// processes are lazily reaped on subsequent acquire() calls once the kernel
// releases their flock.
struct ctp_flow;

// Acquire an isolated flow directory for (root, broker, user).
// Writes the trailing-slash path into out (up to out_size - 1 bytes) when
// out != NULL and out_size > 0. Returns NULL on error (logged).
struct ctp_flow * ctp_flow_acquire(const char * root, const char * broker, const char * user,
    char * out, size_t out_size);

// Release a flow directory acquired by ctp_flow_acquire: removes known CTP
// flow files (*.con) and ".lock", rmdirs the leaf directory, closes the lock
// fd, and frees the handle. Safe to call with NULL.
void ctp_flow_release(struct ctp_flow * flow);

#endif
