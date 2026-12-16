// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise the guard's decision logic with synthetic metadata and disposable images.
#include <assert.h>
#define main guard_entry
#include "../Sources/NTFSCache/mb-guard.c"
#undef main

int main(int argc, char **argv) {
    if (argc == 2) {
        // Supplied exclusively by test-cache.py for its own attached blank image.
        device = argv[1];
        DASessionRef da = DASessionCreate(kCFAllocatorDefault);
        assert(da);
        DADiskRef disk = DADiskCreateFromBSDName(kCFAllocatorDefault, da, bsd_name(device));
        assert(disk);
        io_service_t media = DADiskCopyIOMedia(disk);
        assert(media);
        assert(IORegistryEntryGetRegistryEntryID(media, &expected_media) == KERN_SUCCESS && expected_media);
        IOObjectRelease(media);
        CFRelease(disk);
        CFRelease(da);
        assert(media_state() == MEDIA_PRESENT);
        expected_media++;
        assert(media_state() == MEDIA_GONE);
        puts("PASS: live disk image matches its DA session and rejects recycled BSD names");
        return 0;
    }
    const char *path = "/tmp/MountBridge-test";
    assert(local_source("</private/tmp/mbnfs.abcd1234EFGH/nfs>:/MountBridge-test", path));
    assert(local_source("</private/tmp/mbnfs.abcd1234EFGH/nfs>:/MountBridge-test/音楽", path));
    assert(!local_source("</private/tmp/mbnfs.abcd1234EFGH/nfs>:/MountBridge-other/音楽", path));
    assert(!local_source("</private/tmp/mbnfs.abcd1234EFGH/nfs>:/MountBridge-test/../x", path));
    assert(!local_source("</private/tmp/mbnfs.abcd1234EFGH/nfs>:/MountBridge-test/", path));
    assert(!local_source("</private/tmp/mbnfs.abcd1234EFGH/nfs>:/MountBridge-test/..", path));
    struct attachment_watch w = {0};
    assert(!should_retire(&w, MEDIA_PRESENT, 0));
    assert(!should_retire(&w, MEDIA_GONE, 1));
    assert(!should_retire(&w, MEDIA_GONE, 2));
    assert(!should_retire(&w, MEDIA_UNKNOWN, 10));
    assert(!should_retire(&w, MEDIA_GONE, 20));
    assert(!should_retire(&w, MEDIA_PRESENT, 21));
    assert(!w.retired);
    // Multiple rapid notifications are not multiple seconds of absence.
    assert(!should_retire(&w, MEDIA_GONE, 22));
    assert(!should_retire(&w, MEDIA_GONE, 22.01));
    assert(!should_retire(&w, MEDIA_GONE, 22.02));
    assert(should_retire(&w, MEDIA_GONE, 25));
    assert(w.retired);
    // Busy unmount retries are rate-limited. A retired guard never restarts.
    assert(!should_retire(&w, MEDIA_PRESENT, 26));
    assert(should_retire(&w, MEDIA_PRESENT, 35));
    assert(w.retired);
    puts("PASS: IOMedia loss, wake grace, retirement and busy retry");
    return 0;
}
