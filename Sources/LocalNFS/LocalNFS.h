// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "NTFS3GVolumeEngine.h"
#include <arpa/inet.h>
#include <errno.h>
#include <string.h>

#define IO_LIMIT (128U * 1024)
#define RECORD_LIMIT (IO_LIMIT + 8192U)
#define HANDLE_SIZE 24
typedef struct {
    mb_ntfs_volume_t *vol;
    uint64_t root, verifier, nonce;
    uid_t owner;
    bool ro, failed;
} Export;

// XDR cursors never advance past their bound. Padding is always zeroed.
typedef struct {
    unsigned char *buf;
    size_t pos, cap;
    bool bad;
} XDR;
static inline void *reserve(XDR *x, size_t n) {
    if (x->bad || n > x->cap - x->pos) {
        x->bad = true;
        return NULL;
    }
    void *p = x->buf + x->pos;
    x->pos += n;
    return p;
}
static inline void put32(XDR *x, uint32_t v) {
    v = htonl(v);
    void *p = reserve(x, 4);
    if (p) {
        memcpy(p, &v, 4);
    }
}
static inline void put64(XDR *x, uint64_t v) {
    put32(x, v >> 32);
    put32(x, v);
}
static inline uint32_t get32(XDR *x) {
    uint32_t v = 0;
    void *p = reserve(x, 4);
    if (p) {
        memcpy(&v, p, 4);
    }
    return ntohl(v);
}
static inline uint64_t get64(XDR *x) {
    uint64_t high = get32(x);
    return (high << 32) | get32(x);
}
static inline void bytes(XDR *x, const void *src, uint32_t n) {
    put32(x, n);
    void *p = reserve(x, n);
    if (p && n) {
        memcpy(p, src, n);
    }
    size_t pad = (-n) & 3;
    p = reserve(x, pad);
    if (p && pad) {
        memset(p, 0, pad);
    }
}
static inline void string(XDR *x, const char *s) { bytes(x, s, (uint32_t)strlen(s)); }
static inline void handle(XDR *x, Export *e, uint64_t ref) {
    put32(x, HANDLE_SIZE);
    put64(x, e->nonce);
    put64(x, e->verifier);
    put64(x, ref);
}
void rpc_request(Export *, XDR *, XDR *);
