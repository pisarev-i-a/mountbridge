// SPDX-License-Identifier: GPL-3.0-or-later
// Direct wire tests complement the native Darwin client integration test.
#include "LocalNFS.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/stat.h>

static unsigned char input[RECORD_LIMIT], output[RECORD_LIMIT];

static XDR call(unsigned id, unsigned op, uid_t uid) {
    XDR x = {input, 0, sizeof input, false};
    put32(&x, id);
    put32(&x, 0);
    put32(&x, 2);
    put32(&x, 100003);
    put32(&x, 3);
    put32(&x, op);
    put32(&x, 1);
    put32(&x, 20);
    put32(&x, 0);
    put32(&x, 0);
    put32(&x, uid);
    put32(&x, 20);
    put32(&x, 0);
    put32(&x, 0);
    put32(&x, 0);
    return x;
}
static XDR execute(Export *e, XDR args) {
    assert(!args.bad);
    XDR r = {input, 0, args.pos, false}, w = {output, 0, sizeof output, false};
    rpc_request(e, &r, &w);
    assert(!w.bad && w.pos <= sizeof output);
    return (XDR){output, 0, w.pos, false};
}
static unsigned nfs_result(Export *e, XDR args) {
    XDR reply = execute(e, args);
    assert(reply.cap >= 28);
    reply.pos = 20;
    assert(get32(&reply) == 0);
    return get32(&reply);
}
int main(int argc, char **argv) {
    assert(argc == 2);
    // Only a disposable regular image, never a device.
    struct stat st;
    assert(!lstat(argv[1], &st) && S_ISREG(st.st_mode) && st.st_uid == getuid());
    mb_fskit_io_t *io = mb_fskit_io_open_path(argv[1], false, 0);
    mb_ntfs_open_options_t opts = {.uid = getuid(), .gid = getgid()};
    Export e = {.owner = getuid(), .nonce = 10, .verifier = 20};
    assert(io && !mb_ntfs_open(io, &opts, &e.vol, NULL));
    e.root = mb_ntfs_root_mref(e.vol);
    XDR args = call(1, 1, e.owner + 1);
    handle(&args, &e, e.root);
    XDR denied = execute(&e, args);
    denied.pos = 8;
    assert(get32(&denied) == 1 && get32(&denied) == 1 && !denied.bad);

    args = call(2, 1, e.owner);
    handle(&args, &e, e.root);
    e.nonce++;
    assert(nfs_result(&e, args) == 70);

    args = call(3, 9, e.owner);
    handle(&args, &e, e.root);
    string(&args, "wire-test");
    for (unsigned i = 0; i < 6; i++) {
        put32(&args, 0);
    }
    // No prefix of a truncated mutation may create a directory.
    mb_ntfs_lookup_result_t item;
    for (size_t i = 0; i < args.pos; i++) {
        XDR short_request = args;
        short_request.pos = i;
        execute(&e, short_request);
        assert(mb_ntfs_lookup(e.vol, e.root, "wire-test", &item) == -ENOENT);
    }
    assert(nfs_result(&e, args) == 0);
    assert(nfs_result(&e, args) == 0); // exact retransmission
    assert(!mb_ntfs_lookup(e.vol, e.root, "wire-test", &item));
    unsigned char changed = 4;
    input[3] = changed;
    assert(nfs_result(&e, args) == 17); // same name, fresh XID
    args = call(5, 13, e.owner);
    handle(&args, &e, e.root);
    string(&args, "wire-test");
    e.ro = true;
    assert(nfs_result(&e, args) == 30);
    e.ro = false;
    input[3] = 6;
    e.failed = true;
    assert(nfs_result(&e, args) == 5);
    e.failed = false;
    assert(!mb_ntfs_lookup(e.vol, e.root, "wire-test", &item));
    input[3] = 7;
    assert(nfs_result(&e, args) == 0);
    // COMMIT and zero-length WRITE still refer to a specific live file.
    uint64_t file;
    assert(!mb_ntfs_create(e.vol, e.root, "commit", MB_NTFS_TYPE_FILE, NULL, NULL, &file, NULL));
    args = call(8, 21, e.owner);
    handle(&args, &e, file);
    put64(&args, 0);
    put32(&args, 0);
    assert(nfs_result(&e, args) == 0);
    assert(!mb_ntfs_remove(e.vol, e.root, "commit", MB_NTFS_REMOVE_FILE_ONLY));
    input[3] = 9;
    assert(nfs_result(&e, args) == 70);
    args = call(10, 7, e.owner);
    handle(&args, &e, file);
    put64(&args, 0);
    put32(&args, 0);
    put32(&args, 2);
    put32(&args, 0);
    assert(nfs_result(&e, args) == 70);

    // CREATE(EXCLUSIVE) honors 8-byte createverf3 across fresh XIDs (RFC 1813 §3.3.8)
    // and emits real WCC pre_op_attr on directory mutations.
    args = call(11, 8, e.owner);
    handle(&args, &e, e.root);
    string(&args, "excl-verf.txt");
    put32(&args, 2); // EXCLUSIVE
    put64(&args, 0x6500112265003344ULL);
    assert(nfs_result(&e, args) == 0);
    input[3] = 12; // fresh XID, same verifier -> idempotent success
    assert(nfs_result(&e, args) == 0);
    args = call(13, 8, e.owner);
    handle(&args, &e, e.root);
    string(&args, "excl-verf.txt");
    put32(&args, 2);
    put64(&args, 0x6500999965008888ULL); // fresh XID, different verifier -> NFS3ERR_EXIST
    assert(nfs_result(&e, args) == 17);

    // REMOVE emits pre_op_attr (bool == 1) in WCC directory data.
    args = call(14, 12, e.owner);
    handle(&args, &e, e.root);
    string(&args, "excl-verf.txt");
    XDR rm_reply = execute(&e, args);
    rm_reply.pos = 20;
    assert(get32(&rm_reply) == 0); // RPC accept status SUCCESS
    assert(get32(&rm_reply) == 0); // NFS3_OK
    assert(get32(&rm_reply) == 1); // WCC pre_op_attr follows == TRUE
    assert(!rm_reply.bad);

    assert(!mb_ntfs_close(e.vol));
    mb_fskit_io_destroy(io);
    puts("PASS: local NFS credentials, session handles, stale commits, exclusive create verifier, WCC attrs, truncated mutations, replay, read-only and sticky "
         "I/O errors");
}
