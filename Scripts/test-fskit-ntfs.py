#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end verification suite for MountBridge's native Apple FSKit Read-Write NTFS module.

Creates disposable NTFS images (512-byte and 4096-byte sectors) with mkntfs,
runs fskit-ntfs-tests (probe, RW mount, statfs, multi-MB writes + random unaligned
overwrites, truncate grow/shrink, timestamps, 240-file paginated readdir, rename,
hardlinks, symlinks, unlink/rmdir, sync, umount, fresh remount verification, and
negative safety-gate checks on dirty/hibernated/pending-log/fast-startup fixtures),
then runs ntfs-preflight --check-only on the resulting NTFS volumes to prove
100% NTFS structural cleanliness.

Never attaches a disk, never touches /Volumes or /Applications.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import platform
import plistlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
FSKIT_OUT = ROOT / '.build/fskit'
NTFS_BIN = ROOT / '.build/ntfs-tools/bin'
NTFS_LIB = ROOT / '.build/ntfs-tools/lib/libntfs-3g.a'
FSKIT_SRC = ROOT / 'Sources/FSKitNTFS'

OBJC_REGRESSION_SRC = r'''
#import <Foundation/Foundation.h>
#import <FSKit/FSKit.h>
#import "FSKitNTFS.h"
#import "FSKitBlockIO.h"
#import "NTFS3GVolumeEngine.h"

@interface MBFSKitNTFSVolume (TestAccess)
- (instancetype)initWithResource:(FSBlockDeviceResource * _Nullable)resource
                          engine:(mb_ntfs_volume_t *)engine
                            uuid:(NSUUID *)uuid
                      volumeName:(NSString *)volumeName
                        readOnly:(BOOL)readOnly;
- (void)closeEngineWithReply:(void (^)(NSError * _Nullable error))reply;
@end

@interface MBMockPacker : NSObject
@property (nonatomic) NSUInteger limit;
@property (nonatomic, strong) NSMutableArray<NSString *> *names;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *cookies;
@property (nonatomic, strong) NSMutableArray<FSItemAttributes *> *attrs;
@end

@implementation MBMockPacker
- (instancetype)initWithLimit:(NSUInteger)limit {
    self = [super init];
    if (self) {
        _limit = limit;
        _names = [NSMutableArray array];
        _cookies = [NSMutableArray array];
        _attrs = [NSMutableArray array];
    }
    return self;
}
- (BOOL)packEntryWithName:(FSFileName *)name
                 itemType:(FSItemType)itemType
                   itemID:(FSItemID)itemID
               nextCookie:(FSDirectoryCookie)nextCookie
               attributes:(FSItemAttributes * _Nullable)attributes {
    (void)itemType;
    (void)itemID;
    if (self.limit > 0 && self.names.count >= self.limit) {
        return NO;
    }
    [self.names addObject:(name.string ?: @"")];
    [self.cookies addObject:@((uint64_t)nextCookie)];
    if (attributes) {
        [self.attrs addObject:attributes];
    }
    return YES;
}
@end

#define FAIL(fmt, ...) do { fprintf(stderr, "OBJC FAIL (%s:%d): " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); exit(1); } while (0)
#define CHECK(cond, fmt, ...) do { if (!(cond)) { FAIL(fmt, ##__VA_ARGS__); } } while (0)

int main(int argc, const char **argv) {
    @autoreleasepool {
        CHECK(argc == 2, "usage: fskit-objc-tests IMAGE");
        mb_fskit_io_t *io = mb_fskit_io_open_path(argv[1], false, 512U);
        CHECK(io != NULL, "mb_fskit_io_open_path failed");
        mb_ntfs_open_options_t opts;
        memset(&opts, 0, sizeof(opts));
        opts.read_only = false;
        opts.case_sensitive = false;
        opts.take_io_ownership = true;
        opts.uid = (uint32_t)getuid();
        opts.gid = (uint32_t)getgid();

        mb_ntfs_volume_t *engine = NULL;
        CHECK(mb_ntfs_open(io, &opts, &engine, NULL) == 0 && engine != NULL, "mb_ntfs_open failed");
        uint8_t ubytes[16];
        mb_ntfs_uuid(engine, ubytes);
        NSUUID *uuid = [[NSUUID alloc] initWithUUIDBytes:ubytes];

        MBFSKitNTFSVolume *vol = [[MBFSKitNTFSVolume alloc] initWithResource:nil
                                                                      engine:engine
                                                                        uuid:uuid
                                                                  volumeName:@"ObjCTest"
                                                                    readOnly:NO];
        CHECK(vol != nil, "MBFSKitNTFSVolume init failed");

        /* Activate to get root FSItem. */
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block FSItem *rootItem = nil;
        __block NSError *actErr = nil;
        [vol activateWithOptions:(FSTaskOptions *)[NSObject new] replyHandler:^(FSItem * _Nullable item, NSError * _Nullable err) {
            rootItem = item;
            actErr = err;
            dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0, "activate timed out");
        CHECK(rootItem != nil && actErr == nil, "activate failed: %s", actErr.description.UTF8String);

        /* Create 3 files in root. */
        __block FSItem *firstFile = nil;
        for (int i = 0; i < 3; i++) {
            NSString *nm = [NSString stringWithFormat:@"objc_file_%d.txt", i];
            FSItemSetAttributesRequest *sreq = [[FSItemSetAttributesRequest alloc] init];
            __block FSItem *created = nil;
            __block NSError *cerr = nil;
            [vol createItemNamed:[[FSFileName alloc] initWithString:nm]
                            type:FSItemTypeFile
                     inDirectory:rootItem
                      attributes:sreq
                    replyHandler:^(FSItem * _Nullable it, FSFileName * _Nullable fn, NSError * _Nullable err) {
                (void)fn;
                created = it;
                cerr = err;
                dispatch_semaphore_signal(sem);
            }];
            CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0, "create timed out");
            CHECK(created != nil && cerr == nil, "create %s failed: %s", nm.UTF8String, cerr.description.UTF8String);
            if (i == 0) firstFile = created;
        }

        /* 1. CRIT-1 regression: enumerateDirectory with attributes != nil MUST NOT deadlock and must pack attributes! */
        FSItemGetAttributesRequest *attrReq = [[FSItemGetAttributesRequest alloc] init];
        attrReq.wantedAttributes = FSItemAttributeType | FSItemAttributeSize | FSItemAttributeFileID;
        MBMockPacker *pAll = [[MBMockPacker alloc] initWithLimit:0];
        __block FSDirectoryVerifier ver1 = 0;
        __block NSError *enumErr = nil;
        [vol enumerateDirectory:rootItem
               startingAtCookie:FSDirectoryCookieInitial
                       verifier:FSDirectoryVerifierInitial
            providingAttributes:attrReq
                    usingPacker:(FSDirectoryEntryPacker *)pAll
                   replyHandler:^(FSDirectoryVerifier v, NSError * _Nullable err) {
            ver1 = v;
            enumErr = err;
            dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0,
              "DEADLOCK in enumerateDirectory with attributes != nil!");
        CHECK(enumErr == nil && ver1 >= 1 && pAll.names.count == 3 && pAll.attrs.count == 3,
              "enumerateDirectory(attributes!=nil) failed: err=%s ver=%llu names=%lu attrs=%lu",
              enumErr ? enumErr.description.UTF8String : "nil", (unsigned long long)ver1,
              (unsigned long)pAll.names.count, (unsigned long)pAll.attrs.count);
        printf("PASS: ObjC MBFSKitNTFSVolume enumerateDirectory(providingAttributes != nil) returns 3 entries with attributes and zero deadlock\n");

        /* 2. HIGH-10 regression: paginated enumerateDirectory + dirVerifier invalidation on create/link/rename/remove! */
        MBMockPacker *pPage1 = [[MBMockPacker alloc] initWithLimit:1];
        __block FSDirectoryVerifier vPage1 = 0;
        [vol enumerateDirectory:rootItem
               startingAtCookie:FSDirectoryCookieInitial
                       verifier:FSDirectoryVerifierInitial
            providingAttributes:attrReq
                    usingPacker:(FSDirectoryEntryPacker *)pPage1
                   replyHandler:^(FSDirectoryVerifier v, NSError * _Nullable err) {
            vPage1 = v;
            enumErr = err;
            dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0, "page1 timeout");
        CHECK(enumErr == nil && pPage1.names.count == 1 && vPage1 == ver1, "page1 failed");
        FSDirectoryCookie nextCookie = (FSDirectoryCookie)pPage1.cookies[0].unsignedLongLongValue;

        /* Resuming with matching verifier succeeds. */
        MBMockPacker *pPage2 = [[MBMockPacker alloc] initWithLimit:1];
        __block FSDirectoryVerifier vPage2 = 0;
        [vol enumerateDirectory:rootItem
               startingAtCookie:nextCookie
                       verifier:vPage1
            providingAttributes:attrReq
                    usingPacker:(FSDirectoryEntryPacker *)pPage2
                   replyHandler:^(FSDirectoryVerifier v, NSError * _Nullable err) {
            vPage2 = v;
            enumErr = err;
            dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0, "page2 timeout");
        CHECK(enumErr == nil && pPage2.names.count == 1 && vPage2 == vPage1, "page2 with matching verifier failed");

        /* Mutate directory (createItemNamed) -> MUST bump verifier and reject stale verifier with FSErrorInvalidDirectoryCookie! */
        FSItemSetAttributesRequest *sreq2 = [[FSItemSetAttributesRequest alloc] init];
        __block NSError *mutErr = nil;
        [vol createItemNamed:[[FSFileName alloc] initWithString:@"objc_file_3.txt"]
                        type:FSItemTypeFile
                 inDirectory:rootItem
                  attributes:sreq2
                replyHandler:^(FSItem * _Nullable it, FSFileName * _Nullable fn, NSError * _Nullable err) {
            (void)it; (void)fn;
            mutErr = err;
            dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0 && mutErr == nil, "create4 failed");

        MBMockPacker *pStale = [[MBMockPacker alloc] initWithLimit:1];
        __block FSDirectoryVerifier vAfterCreate = 0;
        [vol enumerateDirectory:rootItem
               startingAtCookie:nextCookie
                       verifier:vPage1
            providingAttributes:attrReq
                    usingPacker:(FSDirectoryEntryPacker *)pStale
                   replyHandler:^(FSDirectoryVerifier v, NSError * _Nullable err) {
            vAfterCreate = v;
            enumErr = err;
            dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0, "stale enum timeout");
        CHECK(enumErr != nil && [enumErr.domain isEqualToString:FSKitErrorDomain] &&
              enumErr.code == FSErrorInvalidDirectoryCookie && vAfterCreate != vPage1 && vAfterCreate != 0,
              "stale verifier after create must fail with FSErrorInvalidDirectoryCookie (got err=%s v=%llu vs old=%llu)",
              enumErr ? enumErr.description.UTF8String : "nil", (unsigned long long)vAfterCreate, (unsigned long long)vPage1);

        /* Link, rename, and remove must also bump dirVerifier! */
        [vol createLinkToItem:firstFile
                        named:[[FSFileName alloc] initWithString:@"objc_link.txt"]
                  inDirectory:rootItem
                 replyHandler:^(FSFileName * _Nullable fn, NSError * _Nullable err) {
            (void)fn; mutErr = err; dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0 && mutErr == nil, "link failed");

        __block FSDirectoryVerifier vAfterLink = 0;
        [vol enumerateDirectory:rootItem startingAtCookie:nextCookie verifier:vAfterCreate providingAttributes:nil usingPacker:(FSDirectoryEntryPacker *)pStale
                   replyHandler:^(FSDirectoryVerifier v, NSError * _Nullable err) {
            vAfterLink = v; enumErr = err; dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0, "stale after link timeout");
        CHECK(enumErr != nil && enumErr.code == FSErrorInvalidDirectoryCookie && vAfterLink != vAfterCreate, "link did not bump verifier");

        [vol renameItem:firstFile inDirectory:rootItem named:[[FSFileName alloc] initWithString:@"objc_link.txt"]
              toNewName:[[FSFileName alloc] initWithString:@"objc_link_ren.txt"] inDirectory:rootItem overItem:nil
           replyHandler:^(FSFileName * _Nullable fn, NSError * _Nullable err) {
            (void)fn; mutErr = err; dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0 && mutErr == nil, "rename failed");

        __block FSDirectoryVerifier vAfterRename = 0;
        [vol enumerateDirectory:rootItem startingAtCookie:nextCookie verifier:vAfterLink providingAttributes:nil usingPacker:(FSDirectoryEntryPacker *)pStale
                   replyHandler:^(FSDirectoryVerifier v, NSError * _Nullable err) {
            vAfterRename = v; enumErr = err; dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0, "stale after rename timeout");
        CHECK(enumErr != nil && enumErr.code == FSErrorInvalidDirectoryCookie && vAfterRename != vAfterLink, "rename did not bump verifier");

        [vol removeItem:firstFile named:[[FSFileName alloc] initWithString:@"objc_link_ren.txt"] fromDirectory:rootItem
           replyHandler:^(NSError * _Nullable err) {
            mutErr = err; dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0 && mutErr == nil, "remove failed");

        __block FSDirectoryVerifier vAfterRemove = 0;
        [vol enumerateDirectory:rootItem startingAtCookie:nextCookie verifier:vAfterRename providingAttributes:nil usingPacker:(FSDirectoryEntryPacker *)pStale
                   replyHandler:^(FSDirectoryVerifier v, NSError * _Nullable err) {
            vAfterRemove = v; enumErr = err; dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0, "stale after remove timeout");
        CHECK(enumErr != nil && enumErr.code == FSErrorInvalidDirectoryCookie && vAfterRemove != vAfterRename, "remove did not bump verifier");
        printf("PASS: ObjC MBFSKitNTFSVolume dirVerifier invalidation rejects stale cookie/verifier across create/link/rename/remove\n");

        /* MED-20: volumeStatistics snapshot safely works before and after close. */
        FSStatFSResult *stBefore = [vol volumeStatistics];
        CHECK(stBefore.blockSize >= 512 && stBefore.totalBytes > 0, "volumeStatistics before close invalid");

        [vol closeEngineWithReply:^(NSError * _Nullable err) {
            mutErr = err; dispatch_semaphore_signal(sem);
        }];
        CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) == 0 && mutErr == nil, "close failed");
        FSStatFSResult *stAfter = [vol volumeStatistics];
        CHECK(stAfter.blockSize == 4096, "volumeStatistics after close fallback invalid");
        printf("PASS: ObjC MBFSKitNTFSVolume volumeStatistics safe before and after close\n");
    }
    return 0;
}
'''


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--arch', choices=('host', 'universal'), default='host')
    parser.add_argument('--min-macos', default='15.4')
    parser.add_argument('--rebuild', action='store_true', help='Force rebuild before running tests.')
    return parser.parse_args()


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open('rb') as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def run_cmd(*args, check: bool = True, timeout: int = 120) -> subprocess.CompletedProcess[str]:
    cmd = [str(a) for a in args]
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    if check and proc.returncode != 0:
        raise RuntimeError(f'command failed ({proc.returncode}): {" ".join(cmd)}\n{proc.stdout}{proc.stderr}')
    return proc


def create_empty_image(path: pathlib.Path, size_bytes: int) -> None:
    with path.open('wb') as f:
        f.truncate(size_bytes)


def main() -> int:
    args = parse_args()
    appex = FSKIT_OUT / 'MountBridgeNTFS.appex'
    appex_bin = appex / 'Contents/MacOS/MountBridgeNTFS'
    test_bin = FSKIT_OUT / 'fskit-ntfs-tests'
    mkntfs = NTFS_BIN / 'mkntfs'
    preflight = NTFS_BIN / 'ntfs-preflight'
    fixture = NTFS_BIN / 'ntfs-fixture'

    if args.rebuild or not all(p.is_file() for p in (appex_bin, test_bin, mkntfs, preflight, fixture)):
        run_cmd(
            sys.executable,
            ROOT / 'Scripts/build-fskit-ntfs.py',
            '--arch', args.arch,
            '--min-macos', args.min_macos,
        )

    checks: list[str] = []

    def record_pass(desc: str) -> None:
        checks.append(desc)
        print(f'PASS: {desc}', flush=True)

    # 1. Verify appex bundle metadata, signature, and clean system-only linkage.
    run_cmd('/usr/bin/codesign', '--verify', '--strict', appex)
    otool_out = run_cmd('/usr/bin/otool', '-L', appex_bin).stdout.lower()
    for bad in ('macfuse', 'libfuse', 'fuse-t', 'libintl', 'libntfs'):
        if bad in otool_out:
            raise AssertionError(f'forbidden dylib {bad} found in {appex_bin}')
    info = plistlib.loads((appex / 'Contents/Info.plist').read_bytes())
    ext_attrs = info['EXAppExtensionAttributes']
    assert ext_attrs['EXExtensionPointIdentifier'] == 'com.apple.fskit.fsmodule'
    assert ext_attrs['FSSupportsBlockResources'] is True
    assert ext_attrs['FSShortName'] == 'mbntfs'
    record_pass('MountBridgeNTFS.appex codesign, Info.plist FSKit metadata, and zero FUSE/libintl linkage')

    # 2. End-to-end RW NTFS image tests on BOTH 512B and 4096B sector geometries.
    with tempfile.TemporaryDirectory(prefix='mountbridge-fskit-test-', dir=ROOT / '.build') as tmp:
        td = pathlib.Path(tmp)
        non_ntfs = td / 'non-ntfs.img'
        create_empty_image(non_ntfs, 1 * 1024 * 1024)

        for sector in (512, 4096):
            clean_img = td / f'clean-{sector}.img'
            dos_img = td / f'dos-hardlink-{sector}.img'
            dirty_img = td / f'dirty-{sector}.img'
            hiber_img = td / f'hiber-{sector}.img'
            pending_img = td / f'pending-{sector}.img'
            fast_img = td / f'fast-{sector}.img'

            create_empty_image(clean_img, 64 * 1024 * 1024)
            run_cmd(mkntfs, '-F', '-Q', '-s', str(sector), '-L', 'FSKitTest', clean_img)

            create_empty_image(dos_img, 16 * 1024 * 1024)
            run_cmd(mkntfs, '-F', '-Q', '-s', str(sector), '-L', f'DosTest{sector}', dos_img)
            run_cmd(fixture, 'dos-hardlink', dos_img, 'LongTargetName.txt', 'LONGTA~1.TXT', 'OtherAlias.txt')

            unsafe_specs = [
                ('dirty', dirty_img, ['dirty'], 21),
                ('hibernated', hiber_img, ['hiber'], 22),
                ('pending-log', pending_img, ['restart', '1', '1', 'dirty'], 23),
                ('fast-startup', fast_img, ['restart', '2', '0', 'clean'], 24),
            ]
            before_hashes: dict[str, str] = {}
            for kind, img_path, fix_args, _ in unsafe_specs:
                create_empty_image(img_path, 16 * 1024 * 1024)
                run_cmd(mkntfs, '-F', '-Q', '-s', str(sector), '-L', f'Unsafe{sector}', img_path)
                run_cmd(fixture, *fix_args[:1], img_path, *fix_args[1:])
                before_hashes[kind] = sha256_file(img_path)

            res = run_cmd(
                test_bin,
                '--image', clean_img,
                '--block-size', str(sector),
                '--label', 'FSKitTest',
                '--dirty-image', dirty_img,
                '--hiber-image', hiber_img,
                '--pending-log-image', pending_img,
                '--fast-startup-image', fast_img,
                '--non-ntfs-image', non_ntfs,
                '--dos-hardlink-image', dos_img,
                timeout=180,
            )
            for line in res.stdout.splitlines():
                if line.startswith('PASS: '):
                    record_pass(f'sector={sector}: {line[6:]}')

            pf_dos = run_cmd(preflight, '--check-only', dos_img, check=False)
            if pf_dos.returncode != 0:
                raise AssertionError(
                    f'sector={sector}: ntfs-preflight --check-only failed on dos-hardlink output '
                    f'(rc={pf_dos.returncode}):\n{pf_dos.stdout}{pf_dos.stderr}'
                )
            record_pass(f'sector={sector}: dos-hardlink output volume passes ntfs-preflight --check-only')

            # Verify zero bytes were altered on any unsafe image during refused RW attempts.
            for kind, img_path, _, expected_rc in unsafe_specs:
                after_hash = sha256_file(img_path)
                if after_hash != before_hashes[kind]:
                    raise AssertionError(f'sector={sector}: {kind} image was modified by refused RW open!')
                pf = run_cmd(preflight, '--check-only', img_path, check=False)
                if pf.returncode != expected_rc:
                    raise AssertionError(
                        f'sector={sector}: ntfs-preflight on {kind} returned {pf.returncode} (expected {expected_rc})'
                    )
            record_pass(f'sector={sector}: all 4 unsafe fixtures byte-identical after refused RW opens')

            # Verify resulting RW NTFS volume passes ntfs-preflight --check-only with exit 0!
            pf_clean = run_cmd(preflight, '--check-only', clean_img, check=False)
            if pf_clean.returncode != 0:
                raise AssertionError(
                    f'sector={sector}: ntfs-preflight --check-only failed on RW output volume '
                    f'(rc={pf_clean.returncode}):\n{pf_clean.stdout}{pf_clean.stderr}'
                )
            record_pass(f'sector={sector}: ntfs-preflight --check-only confirms RW output NTFS volume is 100% clean')

        # 3. Direct Objective-C MBFSKitNTFSVolume regression suite (CRIT-1 deadlock + HIGH-10 dirVerifier + MED-20).
        host_arch = platform.machine()
        slice_dir = FSKIT_OUT / 'slices' / host_arch
        objc_src = td / 'fskit-objc-tests.m'
        objc_bin = td / 'fskit-objc-tests'
        objc_img = td / 'objc-regression.img'
        objc_src.write_text(OBJC_REGRESSION_SRC, encoding='utf-8')
        create_empty_image(objc_img, 16 * 1024 * 1024)
        run_cmd(mkntfs, '-F', '-Q', '-s', '512', '-L', 'ObjCTest', objc_img)
        run_cmd(
            '/usr/bin/clang',
            '-arch', host_arch,
            f'-mmacosx-version-min={args.min_macos}',
            '-fobjc-arc',
            '-fmodules',
            '-O2',
            '-Wall',
            '-Wextra',
            '-Werror',
            '-I', FSKIT_SRC,
            objc_src,
            slice_dir / 'FSKitNTFS.o',
            slice_dir / 'NTFS3GVolumeEngine.o',
            slice_dir / 'FSKitBlockIO.o',
            NTFS_LIB,
            '-framework', 'FSKit',
            '-framework', 'Foundation',
            '-framework', 'CoreFoundation',
            '-o', objc_bin,
        )
        objc_res = run_cmd(objc_bin, objc_img, timeout=30)
        for line in objc_res.stdout.splitlines():
            if line.startswith('PASS: '):
                record_pass(line[6:])
        pf_objc = run_cmd(preflight, '--check-only', objc_img, check=False)
        if pf_objc.returncode != 0:
            raise AssertionError(
                f'ObjC regression output image failed ntfs-preflight --check-only (rc={pf_objc.returncode})'
            )
        record_pass('ObjC MBFSKitNTFSVolume regression image passes ntfs-preflight --check-only')

    report_path = FSKIT_OUT / 'test-report.json'
    report_path.write_text(json.dumps({'passed': True, 'total_checks': len(checks), 'checks': checks}, indent=2) + '\n')
    print(f'ALL {len(checks)} FSKIT NTFS INTEGRATION CHECKS PASSED', flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
