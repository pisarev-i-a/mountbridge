// SPDX-License-Identifier: GPL-3.0-or-later
// RFC 1813, section 3.3. One serialized dispatcher per volume.
#include "LocalNFS.h"
#include <CommonCrypto/CommonDigest.h>
#include <limits.h>

enum {
    NF_NULL,
    GETATTR,
    SETATTR,
    LOOKUP,
    ACCESS,
    READLINK,
    READ,
    WRITE,
    CREATE,
    MKDIR,
    SYMLINK,
    MKNOD,
    REMOVE,
    RMDIR,
    RENAME,
    LINK,
    READDIR,
    READDIRPLUS,
    FSSTAT,
    FSINFO,
    PATHCONF,
    COMMIT
};
enum { BAD_COOKIE = 10003, NOTSUPP = 10004, TOO_SMALL = 10005, NOT_SYNC = 10002 };
static unsigned status(int rc) {
    if (rc >= 0) {
        return rc;
    }
    switch (-rc) {
    case EPERM:
        return 1;
    case ENOENT:
        return 2;
    case ENXIO:
        return 6;
    case EACCES:
        return 13;
    case EEXIST:
        return 17;
    case EXDEV:
        return 18;
    case ENODEV:
        return 19;
    case ENOTDIR:
        return 20;
    case EISDIR:
        return 21;
    case EINVAL:
        return 22;
    case EFBIG:
    case EOVERFLOW:
        return 27;
    case ENOSPC:
        return 28;
    case EROFS:
        return 30;
    case EMLINK:
        return 31;
    case ENAMETOOLONG:
        return 63;
    case ENOTEMPTY:
        return 66;
    case EDQUOT:
        return 69;
    case ESTALE:
        return 70;
    case ENOTSUP:
        return NOTSUPP;
    default:
        return 5;
    }
}
static unsigned char *opaque(XDR *r, uint32_t limit, uint32_t *length) {
    uint32_t n = get32(r);
    if (n > limit) {
        r->bad = true;
        return NULL;
    }
    *length = n;
    return reserve(r, (n + 3) & ~3U);
}
static void text_arg(XDR *r, char *s, uint32_t cap, bool component) {
    uint32_t n = 0;
    void *p = opaque(r, cap - 1, &n);
    if (!p || !n || memchr(p, 0, n) || (component && memchr(p, '/', n))) {
        r->bad = true;
        return;
    }
    memcpy(s, p, n);
    s[n] = 0;
}
static bool windows_name(const char *s) {
    size_t n = strlen(s);
    if (!n || s[n - 1] == ' ' || s[n - 1] == '.' || strpbrk(s, "\\:*?\"<>|")) {
        return false;
    }
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (*p < 32) {
            return false;
        }
    }
    // Win32 recognizes device aliases even before an extension, including
    // the ISO-8859-1 superscript digits 1, 2 and 3 in COM and LPT names.
    size_t len = strcspn(s, ".");
    while (len && s[len - 1] == ' ') {
        len--;
    }
    if (len == 3 && (!strncasecmp(s, "CON", 3) || !strncasecmp(s, "AUX", 3) || !strncasecmp(s, "PRN", 3) ||
                     !strncasecmp(s, "NUL", 3))) {
        return false;
    }
    if (len >= 4 && (!strncasecmp(s, "COM", 3) || !strncasecmp(s, "LPT", 3))) {
        const unsigned char *suffix = (const unsigned char *)s + 3;
        if (len == 4 && suffix[0] >= '1' && suffix[0] <= '9') return false;
        if (len == 5 && suffix[0] == 0xc2 &&
            (suffix[1] == 0xb9 || suffix[1] == 0xb2 || suffix[1] == 0xb3)) return false;
    }
    return true;
}
static uint64_t reference(Export *e, XDR *r) {
    if (get32(r) != HANDLE_SIZE || get64(r) != e->nonce || get64(r) != e->verifier) {
        r->bad = true;
        return 0;
    }
    return get64(r);
}
static void nfstime(XDR *w, struct timespec t) {
    put32(w, t.tv_sec < 0 ? 0 : t.tv_sec > UINT32_MAX ? UINT32_MAX : t.tv_sec);
    put32(w, t.tv_nsec);
}
static void attr(XDR *w, Export *e, const mb_ntfs_attr_t *a) {
    put32(w, a->type == MB_NTFS_TYPE_SYMLINK ? 5 : a->type);
    put32(w, a->mode & 0700);
    put32(w, a->link_count ? a->link_count : 1);
    put32(w, a->uid);
    put32(w, a->gid);
    put64(w, a->data_size);
    put64(w, a->alloc_size);
    put64(w, 0);
    put64(w, e->nonce);
    put64(w, a->mft_ref);
    nfstime(w, a->atime);
    nfstime(w, a->mtime);
    nfstime(w, a->ctime);
}
static void post(XDR *w, Export *e, uint64_t ref) {
    mb_ntfs_attr_t a;
    bool valid = mb_ntfs_getattr(e->vol, ref, &a) == 0;
    put32(w, valid);
    if (valid) {
        attr(w, e, &a);
    }
}
typedef struct {
    bool valid;
    uint64_t size;
    struct timespec mtime;
    struct timespec ctime;
} PreAttr;

static PreAttr capture_pre(Export *e, uint64_t ref) {
    mb_ntfs_attr_t a;
    if (mb_ntfs_getattr(e->vol, ref, &a) == 0) {
        return (PreAttr){true, a.data_size, a.mtime, a.ctime};
    }
    return (PreAttr){false, 0, {0, 0}, {0, 0}};
}

static void wcc_with_pre(XDR *w, Export *e, uint64_t ref, const PreAttr *pre) {
    if (pre && pre->valid) {
        put32(w, 1);
        put64(w, pre->size);
        nfstime(w, pre->mtime);
        nfstime(w, pre->ctime);
    } else {
        put32(w, 0);
    }
    post(w, e, ref);
}
static bool boolean(XDR *r) {
    unsigned b = get32(r);
    if (b > 1) {
        r->bad = true;
    }
    return b == 1;
}
static struct timespec read_time(XDR *r) {
    struct timespec t = {0};
    t.tv_sec = get32(r);
    t.tv_nsec = get32(r);
    if (t.tv_nsec >= 1000000000) {
        r->bad = true;
    }
    return t;
}
static void set_time(XDR *r, mb_ntfs_setattr_req_t *req, struct timespec *t, uint32_t mask) {
    unsigned what = get32(r);
    if (!what) {
        return;
    }
    if (what == 1) {
        clock_gettime(CLOCK_REALTIME, t);
    } else if (what == 2) {
        *t = read_time(r);
    } else {
        r->bad = true;
    }
    req->valid_mask |= mask;
}
static void sattr(XDR *r, mb_ntfs_setattr_req_t *req) {
    // Ownership and permissions are synthesized for the mounting user.
    for (int i = 0; i < 3; i++) {
        if (boolean(r)) {
            get32(r);
        }
    }
    if (boolean(r)) {
        req->valid_mask |= MB_NTFS_SETATTR_SIZE;
        req->size = get64(r);
        if (req->size > INT64_MAX) {
            r->bad = true;
        }
    }
    set_time(r, req, &req->atime, MB_NTFS_SETATTR_ATIME);
    set_time(r, req, &req->mtime, MB_NTFS_SETATTR_MTIME);
}

typedef struct {
    Export *e;
    XDR *w;
    size_t remaining, total;
    bool plus, full, any;
} Listing;
static int entry(void *ctx, const mb_ntfs_dirent_t *d) {
    Listing *l = ctx;
    size_t base = 24 + ((strlen(d->name) + 3) & ~(size_t)3);
    size_t n = base + (l->plus ? (8 + 4 + HANDLE_SIZE + (d->has_attr ? 84 : 0)) : 0);
    if (base > l->remaining || n > l->total) {
        l->full = true;
        return 1;
    }
    l->remaining -= base;
    l->total -= n;
    l->any = true;
    XDR *w = l->w;
    put32(w, 1);
    put64(w, d->mft_ref);
    string(w, d->name);
    put64(w, d->next_cookie);
    if (l->plus) {
        put32(w, d->has_attr);
        if (d->has_attr) {
            attr(w, l->e, &d->attr);
        }
        put32(w, 1);
        handle(w, l->e, d->mft_ref);
    }
    return 0;
}
static int listing(Export *e, XDR *r, XDR *w, uint64_t dir, bool plus) {
    uint64_t cookie = get64(r);
    uint64_t verifier = get64(r);
    unsigned count = get32(r);
    unsigned max = plus ? get32(r) : count;
    if (r->bad) {
        return -EINVAL;
    }
    mb_ntfs_attr_t a;
    int rc = mb_ntfs_getattr(e->vol, dir, &a);
    if (rc) {
        return rc;
    }
    uint64_t current = e->nonce ^ dir ^ ((uint64_t)a.mtime.tv_sec << 32) ^ a.mtime.tv_nsec;
    if (cookie && verifier != current) {
        return BAD_COOKIE;
    }
    if (max > IO_LIMIT) {
        max = IO_LIMIT;
    }
    if (max < 112) {
        return TOO_SMALL;
    }
    put32(w, 0);
    put32(w, 1);
    attr(w, e, &a);
    put64(w, current);
    Listing l = {e, w, count, max - 112, plus, false, false};
    rc = mb_ntfs_readdir(e->vol, dir, cookie, true, plus, entry, &l);
    if (rc < 0) {
        return rc;
    }
    if (!l.any && l.full) {
        return TOO_SMALL;
    }
    put32(w, 0);
    put32(w, !l.full);
    return 0;
}
static bool mutation(unsigned op) { return op == SETATTR || (op >= WRITE && op <= LINK); }
static int sync_export(Export *e) {
    if (e->failed || mb_ntfs_sync(e->vol) != 0) {
        e->failed = true;
        return -EIO;
    }
    return 0;
}
static int dispatch(Export *e, unsigned op, XDR *r, XDR *w) {
    if (!op) {
        return 0;
    }
    uint64_t ref = reference(e, r), other = 0, off = 0;
    mb_ntfs_attr_t a;
    mb_ntfs_lookup_result_t hit;
    mb_ntfs_setattr_req_t req = {0};
    char name[MB_NTFS_MAX_NAME_UTF8] = {0}, dest[sizeof name] = {0}, target[MB_NTFS_MAX_SYMLINK_UTF8] = {0};
    unsigned count = 0, stable = 0, mode = 0, mask = 0;
    uint64_t create_verf = 0;
    size_t done = 0;
    int rc = 0;
    PreAttr pre_ref = {false, 0, {0, 0}, {0, 0}};
    PreAttr pre_other = {false, 0, {0, 0}, {0, 0}};
    if (r->bad) {
        r->bad = false;
        return -ESTALE;
    }
    if (mutation(op) && (e->ro || e->failed)) {
        return e->ro ? -EROFS : -EIO;
    }
    if (op == READDIR || op == READDIRPLUS) {
        return listing(e, r, w, ref, op == READDIRPLUS);
    }
    if (op == LOOKUP || (op >= CREATE && op <= RENAME)) {
        text_arg(r, name, sizeof name, true);
    }
    if (op == LINK || op == RENAME) {
        other = reference(e, r);
        text_arg(r, dest, sizeof dest, true);
    }
    if (r->bad) {
        return -EINVAL;
    }
    if (((op >= CREATE && op <= SYMLINK) && !windows_name(name)) ||
        ((op == LINK || op == RENAME) && !windows_name(dest))) {
        return -EINVAL;
    }
    if (op == READ || op == WRITE || op == COMMIT) {
        off = get64(r);
        count = get32(r);
        if (off > INT64_MAX - count) {
            return -EFBIG;
        }
    }
    // Every operation below parses its entire argument list before touching data.
    switch (op) {
    case GETATTR:
        rc = mb_ntfs_getattr(e->vol, ref, &a);
        if (!rc) {
            put32(w, 0);
            attr(w, e, &a);
        }
        return rc;
    case LOOKUP:
        rc = mb_ntfs_lookup(e->vol, ref, name, &hit);
        if (rc) {
            return rc;
        }
        put32(w, 0);
        handle(w, e, hit.mft_ref);
        post(w, e, hit.mft_ref);
        post(w, e, ref);
        return 0;
    case ACCESS:
        mask = get32(r);
        rc = mb_ntfs_getattr(e->vol, ref, &a);
        if (rc) {
            return rc;
        }
        put32(w, 0);
        put32(w, 1);
        attr(w, e, &a);
        put32(w, mask & ((a.type == MB_NTFS_TYPE_DIR ? 3 : 1) | (e->ro ? 0 : 28)));
        return 0;
    case READLINK:
        rc = mb_ntfs_readlink(e->vol, ref, target, sizeof target, &done);
        if (rc) {
            return rc;
        }
        put32(w, 0);
        post(w, e, ref);
        bytes(w, target, (uint32_t)done);
        return 0;
    case READ: {
        if (r->bad) {
            return -EINVAL;
        }
        rc = mb_ntfs_getattr(e->vol, ref, &a);
        if (rc) {
            return rc;
        }
        if (count > IO_LIMIT) {
            count = IO_LIMIT;
        }
        put32(w, 0);
        put32(w, 1);
        attr(w, e, &a);
        if (w->cap - w->pos < count + 16) {
            return -EIO;
        }
        if (count) {
            rc = mb_ntfs_read(e->vol, ref, off, w->buf + w->pos + 12, count, &done);
        }
        if (rc) {
            return rc;
        }
        put32(w, done);
        put32(w, off + done >= a.data_size);
        put32(w, done);
        w->pos += done;
        while (w->pos & 3) {
            w->buf[w->pos++] = 0;
        }
        return 0;
    }
    case FSSTAT: {
        mb_ntfs_statfs_t s;
        rc = mb_ntfs_statfs(e->vol, &s);
        if (rc) {
            return rc;
        }
        put32(w, 0);
        post(w, e, ref);
        put64(w, s.total_bytes);
        put64(w, s.free_bytes);
        put64(w, s.avail_bytes);
        put64(w, s.total_files);
        put64(w, s.free_files);
        put64(w, s.free_files);
        put32(w, 0);
        return 0;
    }
    case FSINFO:
        put32(w, 0);
        post(w, e, ref);
        for (int i = 0; i < 2; i++) {
            put32(w, IO_LIMIT);
            put32(w, IO_LIMIT);
            put32(w, 4096);
        }
        put32(w, 32768);
        put64(w, INT64_MAX);
        put32(w, 0);
        put32(w, 100);
        put32(w, 1 | 2 | 8 | 16);
        return 0;
    case PATHCONF:
        put32(w, 0);
        post(w, e, ref);
        put32(w, 65535);
        put32(w, 255);
        for (int i = 0; i < 4; i++) {
            put32(w, 1);
        }
        return 0;
    case WRITE: {
        stable = get32(r);
        uint32_t n = 0;
        void *data = opaque(r, IO_LIMIT, &n);
        if (r->bad || count != n || stable > 2 || r->pos != r->cap) {
            return -EINVAL;
        }
        pre_ref = capture_pre(e, ref);
        if (count) {
            rc = mb_ntfs_write(e->vol, ref, off, data, count, &done);
        } else {
            rc = mb_ntfs_getattr(e->vol, ref, &a);
            if (!rc && a.type != MB_NTFS_TYPE_FILE) rc = -EINVAL;
        }
        if (!rc && count && !done) {
            rc = -EIO;
        }
        break;
    }
    case COMMIT:
        if (r->bad || r->pos != r->cap) {
            return -EINVAL;
        }
        // A successful volume-wide flush cannot confirm writes to a deleted
        // file or a reused MFT slot. Validate the complete handle first.
        rc = mb_ntfs_getattr(e->vol, ref, &a);
        if (!rc && a.type != MB_NTFS_TYPE_FILE) rc = -EINVAL;
        if (!rc) {
            pre_ref = (PreAttr){true, a.data_size, a.mtime, a.ctime};
        }
        break;
    case SETATTR: {
        sattr(r, &req);
        bool guard = boolean(r);
        struct timespec check = {0};
        if (guard) {
            check = read_time(r);
        }
        if (r->bad || r->pos != r->cap) {
            return -EINVAL;
        }
        rc = mb_ntfs_getattr(e->vol, ref, &a);
        if (rc) {
            return rc;
        }
        pre_ref = (PreAttr){true, a.data_size, a.mtime, a.ctime};
        if (guard && (a.ctime.tv_sec != check.tv_sec || a.ctime.tv_nsec != check.tv_nsec)) {
            return NOT_SYNC;
        }
        if (req.valid_mask) {
            rc = mb_ntfs_setattr(e->vol, ref, &req, &mask, &a);
        }
        break;
    }
    case CREATE:
    case MKDIR:
    case SYMLINK:
        if (op == CREATE) {
            mode = get32(r);
        }
        if (mode > 2) {
            return -EINVAL;
        }
        if (mode == 2) {
            create_verf = get64(r);
            /* RFC 1813 §3.3.8: encode 8-byte createverf3 in atime/mtime seconds for idempotent retry checks. */
            req.valid_mask |= MB_NTFS_SETATTR_ATIME | MB_NTFS_SETATTR_MTIME;
            req.atime.tv_sec = (time_t)(uint32_t)(create_verf >> 32);
            req.atime.tv_nsec = 0;
            req.mtime.tv_sec = (time_t)(uint32_t)(create_verf & 0xffffffffU);
            req.mtime.tv_nsec = 0;
        } else {
            sattr(r, &req);
        }
        if (op == SYMLINK) {
            text_arg(r, target, sizeof target, false);
        }
        if (r->bad || r->pos != r->cap) {
            return -EINVAL;
        }
        pre_ref = capture_pre(e, ref);
        if (op == SYMLINK) {
            rc = mb_ntfs_create_symlink(e->vol, ref, name, target, &req, &mask, &other, &a);
        } else {
            rc = mb_ntfs_create(e->vol, ref, name, op == MKDIR ? MB_NTFS_TYPE_DIR : MB_NTFS_TYPE_FILE, &req,
                                &mask, &other, &a);
        }
        if (rc == -EEXIST && op == CREATE && mode == 2) {
            rc = mb_ntfs_lookup(e->vol, ref, name, &hit);
            if (!rc) {
                other = hit.mft_ref;
                rc = mb_ntfs_getattr(e->vol, other, &a);
                if (!rc && a.type == MB_NTFS_TYPE_FILE &&
                    (uint32_t)a.atime.tv_sec == (uint32_t)(create_verf >> 32) &&
                    (uint32_t)a.mtime.tv_sec == (uint32_t)(create_verf & 0xffffffffU)) {
                    rc = 0;
                } else {
                    return -EEXIST;
                }
            }
        } else if (rc == -EEXIST && op == CREATE && !mode) {
            rc = mb_ntfs_lookup(e->vol, ref, name, &hit);
            if (!rc) {
                other = hit.mft_ref;
                rc = mb_ntfs_getattr(e->vol, other, &a);
                if (!rc && a.type != MB_NTFS_TYPE_FILE) {
                    return -EEXIST;
                }
                if (!rc && (req.valid_mask & MB_NTFS_SETATTR_SIZE)) {
                    rc = mb_ntfs_setattr(e->vol, other, &req, &mask, &a);
                }
            }
        }
        break;
    case REMOVE:
    case RMDIR:
        if (r->pos != r->cap) {
            return -EINVAL;
        }
        pre_ref = capture_pre(e, ref);
        rc = mb_ntfs_remove(e->vol, ref, name,
                            op == RMDIR ? MB_NTFS_REMOVE_DIR_ONLY : MB_NTFS_REMOVE_FILE_ONLY);
        break;
    case RENAME:
        if (r->pos != r->cap) {
            return -EINVAL;
        }
        pre_ref = capture_pre(e, ref);
        pre_other = (other == ref) ? pre_ref : capture_pre(e, other);
        rc = mb_ntfs_rename(e->vol, ref, name, other, dest, NULL, 0);
        break;
    case LINK:
        if (r->pos != r->cap) {
            return -EINVAL;
        }
        pre_other = capture_pre(e, other);
        rc = mb_ntfs_link(e->vol, ref, other, dest);
        break;
    default:
        return NOTSUPP;
    }
    if (rc) {
        if (rc == -EIO) {
            e->failed = true;
        }
        return rc;
    }
    // An unstable write is acknowledged as such. COMMIT and all stable writes
    // must reach the device before a successful reply can enter the replay cache.
    if (op != WRITE || stable) {
        rc = sync_export(e);
        if (rc) {
            return rc;
        }
    }
    put32(w, 0);
    if (op == CREATE || op == MKDIR || op == SYMLINK) {
        put32(w, 1);
        handle(w, e, other);
        post(w, e, other);
    }
    if (op == LINK) {
        post(w, e, ref);
    } else {
        wcc_with_pre(w, e, ref, &pre_ref);
    }
    if (op == LINK || op == RENAME) {
        wcc_with_pre(w, e, other, &pre_other);
    }
    if (op == WRITE) {
        put32(w, done);
        put32(w, stable ? 2 : 0);
    }
    if (op == WRITE || op == COMMIT) {
        put64(w, e->verifier);
    }
    return 0;
}

// Cache bounded replies only for mutations. Compare the entire request digest,
// including principal, XID and arguments, before replaying a result.
typedef struct {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH], reply[768];
    size_t length;
} Replay;
static Replay replay[256];
static unsigned cursor;

void rpc_request(Export *e, XDR *r, XDR *w) {
    uint32_t xid = get32(r);
    if (get32(r) != 0 || get32(r) != 2 || r->bad) {
        return;
    }
    unsigned prog = get32(r);
    unsigned version = get32(r);
    unsigned op = get32(r);
    unsigned flavor = get32(r);
    unsigned n = 0;
    unsigned char *cred = opaque(r, 400, &n);
    XDR c = {cred, 0, n, false};
    get32(r);
    opaque(r, 400, &n);
    if (r->bad) {
        return;
    }
    put32(w, xid);
    put32(w, 1);
    if (op) {
        get32(&c);
        opaque(&c, 255, &n);
        uid_t user = get32(&c);
        get32(&c);
        unsigned groups = get32(&c);
        if (flavor != 1 || c.bad || groups > 64 || (c.cap - c.pos) != 4 * groups ||
            (user && user != e->owner)) {
            put32(w, 1);
            put32(w, 1);
            put32(w, 1);
            return;
        }
    }
    put32(w, 0);
    put32(w, 0);
    put32(w, 0);
    if (prog != 100003) {
        put32(w, 1);
        return;
    }
    if (version != 3) {
        put32(w, 2);
        put32(w, 3);
        put32(w, 3);
        return;
    }
    if (op > COMMIT) {
        put32(w, 3);
        return;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    if (mutation(op)) {
        CC_SHA256(r->buf, (CC_LONG)r->cap, digest);
        for (size_t i = 0; i < 256; i++) {
            if (replay[i].length && !memcmp(replay[i].digest, digest, sizeof digest)) {
                w->pos = 0;
                void *dst = reserve(w, replay[i].length);
                if (dst) {
                    memcpy(dst, replay[i].reply, replay[i].length);
                }
                return;
            }
        }
    }
    size_t header = w->pos;
    put32(w, 0);
    int rc = dispatch(e, op, r, w);
    if (r->bad || w->bad) {
        w->pos = header;
        w->bad = false;
        put32(w, 4);
        return;
    }
    if (rc) {
        w->pos = header + 4;
        put32(w, status(rc));
        // Optional post_op_attr and wcc_data fields on error are absent.
        unsigned fields = op == GETATTR                  ? 0
                          : op == RENAME                 ? 4
                          : op == LINK                   ? 3
                          : mutation(op) || op == COMMIT ? 2
                                                         : 1;
        while (fields--) {
            put32(w, 0);
        }
    }
    if (mutation(op) && w->pos <= sizeof replay[0].reply) {
        Replay *item = &replay[cursor++ % 256];
        memcpy(item->digest, digest, sizeof digest);
        memcpy(item->reply, w->buf, w->pos);
        item->length = w->pos;
    }
}
