// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * FSKitNTFS.m - Native Apple FSKit Read-Write NTFS volume & unary file system
 * adapter backed by NTFS3GVolumeEngine and FSKitBlockIO.
 */

#import "FSKitNTFS.h"
#import "FSKitBlockIO.h"
#import "NTFS3GVolumeEngine.h"

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define MB_FSKIT_SHORT_NAME @"mbntfs"
#define MB_FSKIT_MAX_READ_CHUNK (4U * 1024U * 1024U)

static NSError *MBPosixError(int code) {
    int posixCode = (code < 0) ? -code : code;
    return [NSError errorWithDomain:NSPOSIXErrorDomain
                               code:(posixCode > 0 ? posixCode : EIO)
                           userInfo:nil];
}

static int MBPosixFromNSError(NSError * _Nullable error) {
    if (!error) {
        return EIO;
    }
    if ([error.domain isEqualToString:NSPOSIXErrorDomain] && error.code > 0 && error.code <= INT_MAX) {
        return (int)error.code;
    }
    return EIO;
}

static FSItemID MBItemIDFromInode(uint64_t ino) {
    return (ino == MB_NTFS_ROOT_INO) ? FSItemIDRootDirectory : (FSItemID)ino;
}

static FSItemType MBFSItemTypeFromEngine(mb_ntfs_item_type_t type) {
    switch (type) {
        case MB_NTFS_TYPE_FILE:
            return FSItemTypeFile;
        case MB_NTFS_TYPE_DIR:
            return FSItemTypeDirectory;
        case MB_NTFS_TYPE_SYMLINK:
            return FSItemTypeSymlink;
        default:
            return FSItemTypeUnknown;
    }
}

/* ==================== FSBlockDeviceResource -> FSKitBlockIO ==================== */

static ssize_t fskitReadBlocks(void *ctx, void *buf, size_t length, uint64_t offset, int *outErrno) {
    @autoreleasepool {
        FSBlockDeviceResource *r = (__bridge FSBlockDeviceResource *)ctx;
        if (!r || r.revoked) {
            if (outErrno) *outErrno = EIO;
            return -1;
        }
        if (offset > (uint64_t)INT64_MAX) {
            if (outErrno) *outErrno = EINVAL;
            return -1;
        }
        NSError *error = nil;
        size_t got = [r readInto:buf startingAt:(off_t)offset length:length error:&error];
        if (error) {
            if (outErrno) *outErrno = MBPosixFromNSError(error);
            return -1;
        }
        return (ssize_t)got;
    }
}

static ssize_t fskitWriteBlocks(void *ctx, const void *buf, size_t length, uint64_t offset, int *outErrno) {
    @autoreleasepool {
        FSBlockDeviceResource *r = (__bridge FSBlockDeviceResource *)ctx;
        if (!r || r.revoked) {
            if (outErrno) *outErrno = EIO;
            return -1;
        }
        if (!r.writable) {
            if (outErrno) *outErrno = EROFS;
            return -1;
        }
        if (offset > (uint64_t)INT64_MAX) {
            if (outErrno) *outErrno = EINVAL;
            return -1;
        }
        NSError *error = nil;
        /* FSBlockDeviceResource's writeFrom: takes non-const void * but does not mutate buffer. */
        size_t put = [r writeFrom:(void *)(uintptr_t)buf startingAt:(off_t)offset length:length error:&error];
        if (error) {
            if (outErrno) *outErrno = MBPosixFromNSError(error);
            return -1;
        }
        return (ssize_t)put;
    }
}

static int fskitSyncDevice(void *ctx, int *outErrno) {
    @autoreleasepool {
        FSBlockDeviceResource *r = (__bridge FSBlockDeviceResource *)ctx;
        if (!r || r.revoked) {
            if (outErrno) *outErrno = EIO;
            return -1;
        }
        NSError *error = nil;
        if (![r metadataFlushWithError:&error]) {
            if (outErrno) *outErrno = error ? MBPosixFromNSError(error) : EIO;
            return -1;
        }
        return 0;
    }
}

static void fskitReleaseResource(void *ctx) {
    if (ctx) {
        CFRelease(ctx);
    }
}

static mb_fskit_io_t * _Nullable MBCreateBlockIO(FSBlockDeviceResource *resource,
                                                 BOOL readOnly,
                                                 NSError * _Nullable * _Nullable outError) {
    if (!resource || resource.revoked) {
        if (outError) *outError = MBPosixError(EIO);
        return NULL;
    }
    uint64_t blk = resource.blockSize;
    uint64_t cnt = resource.blockCount;
    uint64_t pblk = resource.physicalBlockSize ? resource.physicalBlockSize : blk;
    if (blk == 0 || cnt == 0 || blk > UINT32_MAX || pblk > UINT32_MAX || cnt > (uint64_t)INT64_MAX / blk) {
        if (outError) *outError = MBPosixError(EINVAL);
        return NULL;
    }

    BOOL effectiveRO = readOnly || !resource.writable;
    mb_block_io_desc_t desc;
    memset(&desc, 0, sizeof(desc));
    desc.ctx = (void *)CFBridgingRetain(resource);
    desc.read_blocks = fskitReadBlocks;
    desc.write_blocks = effectiveRO ? NULL : fskitWriteBlocks;
    desc.sync_device = effectiveRO ? NULL : fskitSyncDevice;
    desc.close_ctx = fskitReleaseResource;
    desc.total_size = blk * cnt;
    desc.block_size = (uint32_t)blk;
    desc.physical_block_size = (uint32_t)pblk;
    desc.read_only = effectiveRO ? true : false;
    const char *bsd = resource.BSDName.UTF8String;
    if (bsd && *bsd) {
        snprintf(desc.name, sizeof(desc.name), "%s", bsd);
    }

    mb_fskit_io_t *io = mb_fskit_io_create(&desc);
    if (!io) {
        int saved = errno ? errno : EINVAL;
        CFRelease(desc.ctx);
        if (outError) *outError = MBPosixError(saved);
        return NULL;
    }
    return io;
}

static NSString * _Nullable MBValidatedUTF8Name(FSFileName * _Nullable name) {
    if (!name) {
        return nil;
    }
    NSString *str = name.string;
    if (!str || str.length == 0) {
        return nil;
    }
    if ([str rangeOfString:@"\0"].location != NSNotFound ||
        [str rangeOfString:@"/"].location != NSNotFound) {
        return nil;
    }
    return str;
}

static void MBTranslateSetAttrRequest(FSItemSetAttributesRequest * _Nullable request,
                                      BOOL checkReadOnly,
                                      mb_ntfs_setattr_req_t *outReq,
                                      int *outError) {
    memset(outReq, 0, sizeof(*outReq));
    if (outError) *outError = 0;
    if (!request) {
        return;
    }
    if (checkReadOnly) {
        if ([request isValid:FSItemAttributeType] ||
            [request isValid:FSItemAttributeFileID] ||
            [request isValid:FSItemAttributeParentID] ||
            [request isValid:FSItemAttributeLinkCount] ||
            [request isValid:FSItemAttributeAllocSize]) {
            if (outError) *outError = EINVAL;
            return;
        }
    }
    if ([request isValid:FSItemAttributeSize]) {
        outReq->valid_mask |= MB_NTFS_SETATTR_SIZE;
        outReq->size = request.size;
    }
    if ([request isValid:FSItemAttributeModifyTime]) {
        outReq->valid_mask |= MB_NTFS_SETATTR_MTIME;
        outReq->mtime = request.modifyTime;
    }
    if ([request isValid:FSItemAttributeAccessTime]) {
        outReq->valid_mask |= MB_NTFS_SETATTR_ATIME;
        outReq->atime = request.accessTime;
    }
    if ([request isValid:FSItemAttributeBirthTime]) {
        outReq->valid_mask |= MB_NTFS_SETATTR_BIRTHTIME;
        outReq->birthtime = request.birthTime;
    }
    if ([request isValid:FSItemAttributeChangeTime]) {
        outReq->valid_mask |= MB_NTFS_SETATTR_CTIME;
        outReq->ctime = request.changeTime;
    }
    if ([request isValid:FSItemAttributeFlags]) {
        outReq->valid_mask |= MB_NTFS_SETATTR_FLAGS;
        outReq->bsd_flags = request.flags;
    }
}

static FSItemAttribute MBConsumedFSAttributesFromEngine(uint32_t mask) {
    FSItemAttribute consumed = 0;
    if (mask & MB_NTFS_SETATTR_SIZE)      consumed |= FSItemAttributeSize;
    if (mask & MB_NTFS_SETATTR_MTIME)     consumed |= FSItemAttributeModifyTime;
    if (mask & MB_NTFS_SETATTR_ATIME)     consumed |= FSItemAttributeAccessTime;
    if (mask & MB_NTFS_SETATTR_BIRTHTIME) consumed |= FSItemAttributeBirthTime;
    if (mask & MB_NTFS_SETATTR_CTIME)     consumed |= FSItemAttributeChangeTime;
    if (mask & MB_NTFS_SETATTR_FLAGS)     consumed |= FSItemAttributeFlags;
    return consumed;
}

static FSItemAttributes *MBFSAttributesFromEngine(const mb_ntfs_attr_t *a) {
    FSItemAttributes *out = [[FSItemAttributes alloc] init];
    out.fileID = MBItemIDFromInode(a->ino);
    out.parentID = (a->ino == MB_NTFS_ROOT_INO) ? FSItemIDParentOfRoot : MBItemIDFromInode(a->parent_ino);
    out.type = MBFSItemTypeFromEngine(a->type);
    out.size = a->data_size;
    out.allocSize = a->alloc_size;
    out.mode = a->mode;
    out.uid = a->uid;
    out.gid = a->gid;
    out.linkCount = a->link_count;
    out.flags = a->bsd_flags;
    out.birthTime = a->birthtime;
    out.modifyTime = a->mtime;
    out.changeTime = a->ctime;
    out.accessTime = a->atime;
    return out;
}

/* ==================== MBFSKitNTFSItem ==================== */

API_AVAILABLE(macos(15.4))
@interface MBFSKitNTFSItem : FSItem
@property (nonatomic) uint64_t mftRef;
@property (nonatomic) uint64_t inodeNumber;
@property (nonatomic) BOOL stale;
@end

@implementation MBFSKitNTFSItem
@end

API_AVAILABLE(macos(15.4))
static MBFSKitNTFSItem * _Nullable MBValidatedItem(FSItem * _Nullable item, int *outError) {
    if (![item isKindOfClass:MBFSKitNTFSItem.class]) {
        if (outError) *outError = EINVAL;
        return nil;
    }
    MBFSKitNTFSItem *dpItem = (MBFSKitNTFSItem *)item;
    if (dpItem.stale) {
        if (outError) *outError = ESTALE;
        return nil;
    }
    return dpItem;
}

/* ==================== MBFSKitNTFSVolume ==================== */

@interface MBFSKitNTFSVolume ()
@property (nonatomic, strong, nullable) FSBlockDeviceResource *resource;
@property (nonatomic) mb_ntfs_volume_t * _Nullable engine;
@property (nonatomic) BOOL readOnly;
@property (nonatomic, weak, nullable) FSUnaryFileSystem *owner;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, MBFSKitNTFSItem *> *items;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *dirVerifiers;

- (instancetype)initWithResource:(FSBlockDeviceResource *)resource
                          engine:(mb_ntfs_volume_t *)engine
                            uuid:(NSUUID *)uuid
                      volumeName:(NSString *)volumeName
                        readOnly:(BOOL)readOnly;
- (void)closeEngineWithReply:(void (^)(NSError * _Nullable error))reply;
- (BOOL)checkHealthWritableSafe;
@end

@implementation MBFSKitNTFSVolume

- (instancetype)initWithResource:(FSBlockDeviceResource *)resource
                          engine:(mb_ntfs_volume_t *)engine
                            uuid:(NSUUID *)uuid
                      volumeName:(NSString *)volumeName
                        readOnly:(BOOL)readOnly {
    FSVolumeIdentifier *vid = [[FSVolumeIdentifier alloc] initWithUUID:uuid];
    FSFileName *vname = [[FSFileName alloc] initWithString:(volumeName ?: @"")];
    self = [super initWithVolumeID:vid volumeName:vname];
    if (self) {
        _resource = resource;
        _engine = engine;
        _readOnly = readOnly;
        _queue = dispatch_queue_create("io.github.mountbridge.fskit.ntfs.volume", DISPATCH_QUEUE_SERIAL);
        _items = [NSMutableDictionary dictionary];
        _dirVerifiers = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)dealloc {
    if (_engine) {
        (void)mb_ntfs_close(_engine);
        _engine = NULL;
    }
}

/* FSVolumePathConfOperations */
- (NSInteger)maximumLinkCount { return 65535; }
- (NSInteger)maximumNameLength { return 255; }
- (BOOL)restrictsOwnershipChanges { return YES; }
- (BOOL)truncatesLongNames { return NO; }
- (NSInteger)maximumFileSizeInBits { return 63; }
- (NSInteger)maximumXattrSize { return 0; }

/* FSVolumeOperations properties */
- (FSVolumeSupportedCapabilities *)supportedVolumeCapabilities {
    FSVolumeSupportedCapabilities *c = [[FSVolumeSupportedCapabilities alloc] init];
    c.supportsPersistentObjectIDs = YES;
    c.supports64BitObjectIDs = YES;
    c.supportsSymbolicLinks = YES;
    c.supportsHardLinks = YES;
    c.supportsSparseFiles = YES;
    c.supportsZeroRuns = YES;
    c.supports2TBFiles = YES;
    c.supportsHiddenFiles = YES;
    c.supportsFastStatFS = YES;
    c.doesNotSupportVolumeSizes = NO;
    c.doesNotSupportSettingFilePermissions = YES;
    c.doesNotSupportImmutableFiles = YES;
    c.caseFormat = FSVolumeCaseFormatInsensitiveCasePreserving;
    return c;
}

- (FSStatFSResult *)volumeStatistics {
    FSStatFSResult *result = [[FSStatFSResult alloc] initWithFileSystemTypeName:MB_FSKIT_SHORT_NAME];
    __block mb_ntfs_statfs_t st;
    memset(&st, 0, sizeof(st));
    __block int rc = -ENXIO;
    __block FSBlockDeviceResource *res = nil;

    dispatch_sync(self.queue, ^{
        res = self.resource;
        if (self.engine) {
            rc = mb_ntfs_statfs(self.engine, &st);
        }
    });

    if (rc == 0 && st.block_size > 0) {
        result.blockSize = (NSInteger)st.block_size;
        result.ioSize = (NSInteger)st.io_size;
        result.totalBlocks = st.total_blocks;
        result.freeBlocks = st.free_blocks;
        result.availableBlocks = st.avail_blocks;
        result.usedBlocks = st.used_blocks;
        result.totalBytes = st.total_bytes;
        result.freeBytes = st.free_bytes;
        result.availableBytes = st.avail_bytes;
        result.usedBytes = st.used_bytes;
        result.totalFiles = st.total_files;
        result.freeFiles = st.free_files;
    } else if (res && res.blockSize > 0) {
        result.blockSize = (NSInteger)res.blockSize;
        result.ioSize = 65536;
        result.totalBlocks = res.blockCount;
        result.totalBytes = res.blockCount * res.blockSize;
    } else {
        result.blockSize = 4096;
        result.ioSize = 65536;
    }
    return result;
}

- (FSDirectoryVerifier)currentVerifierForDirectoryMftRef:(uint64_t)dirMftRef {
    NSNumber *key = @(dirMftRef);
    NSNumber *val = self.dirVerifiers[key];
    if (!val) {
        uint64_t initial = 1ULL;
        self.dirVerifiers[key] = @(initial);
        return (FSDirectoryVerifier)initial;
    }
    uint64_t v = val.unsignedLongLongValue;
    if (v == 0ULL) {
        v = 1ULL;
        self.dirVerifiers[key] = @(v);
    }
    return (FSDirectoryVerifier)v;
}

- (void)bumpVerifierForDirectoryMftRef:(uint64_t)dirMftRef {
    uint64_t cur = (uint64_t)[self currentVerifierForDirectoryMftRef:dirMftRef];
    uint64_t next = cur + 1ULL;
    if (next == 0ULL) {
        next = 1ULL;
    }
    self.dirVerifiers[@(dirMftRef)] = @(next);
}

- (MBFSKitNTFSItem *)itemForMftRef:(uint64_t)mftRef {
    NSNumber *key = @(mftRef);
    MBFSKitNTFSItem *item = self.items[key];
    if (!item || item.stale) {
        item = [[MBFSKitNTFSItem alloc] init];
        item.mftRef = mftRef;
        item.inodeNumber = MB_NTFS_MREF_INO(mftRef);
        item.stale = NO;
        self.items[key] = item;
    }
    return item;
}

- (void)invalidateItemIfRemoved:(FSItem * _Nullable)item {
    if (![item isKindOfClass:MBFSKitNTFSItem.class]) {
        return;
    }
    MBFSKitNTFSItem *dpItem = (MBFSKitNTFSItem *)item;
    if (!self.engine) {
        dpItem.stale = YES;
        return;
    }
    /* Hard links share the same mftRef; only invalidate once the final link is removed. */
    mb_ntfs_attr_t probeAttr;
    if (mb_ntfs_getattr(self.engine, dpItem.mftRef, &probeAttr) != 0) {
        dpItem.stale = YES;
        NSNumber *key = @(dpItem.mftRef);
        if (self.items[key] == dpItem) {
            [self.items removeObjectForKey:key];
        }
        [self.dirVerifiers removeObjectForKey:key];
    }
}

- (FSItemAttributes * _Nullable)attributesForMftRef:(uint64_t)mftRef error:(NSError * _Nullable * _Nullable)error {
    if (!self.engine) {
        if (error) *error = MBPosixError(ENXIO);
        return nil;
    }
    mb_ntfs_attr_t attr;
    int rc = mb_ntfs_getattr(self.engine, mftRef, &attr);
    if (rc != 0) {
        if (error) *error = MBPosixError(rc);
        return nil;
    }
    return MBFSAttributesFromEngine(&attr);
}

- (BOOL)checkHealthWritableSafe {
    __block BOOL ok = NO;
    dispatch_sync(self.queue, ^{
        if (!self.engine) {
            ok = NO;
            return;
        }
        mb_ntfs_health_t health;
        mb_ntfs_health(self.engine, &health);
        ok = health.writable_safe ? YES : NO;
    });
    return ok;
}

- (void)closeEngineWithReply:(void (^)(NSError * _Nullable error))reply {
    dispatch_async(self.queue, ^{
        int rc = 0;
        if (self.engine) {
            rc = mb_ntfs_close(self.engine);
            self.engine = NULL;
        }
        for (MBFSKitNTFSItem *cached in self.items.allValues) {
            cached.stale = YES;
        }
        [self.items removeAllObjects];
        [self.dirVerifiers removeAllObjects];
        self.resource = nil;
        self.owner.containerStatus = [FSContainerStatus notReadyWithStatus:MBPosixError(ENXIO)];
        reply(rc == 0 ? nil : MBPosixError(rc));
    });
}

/* Lifecycle */
- (void)mountWithOptions:(FSTaskOptions *)options replyHandler:(void (^)(NSError * _Nullable))reply {
    (void)options;
    dispatch_async(self.queue, ^{
        reply(self.engine ? nil : MBPosixError(ENXIO));
    });
}

- (void)activateWithOptions:(FSTaskOptions *)options replyHandler:(void (^)(FSItem * _Nullable, NSError * _Nullable))reply {
    (void)options;
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(nil, MBPosixError(ENXIO));
            return;
        }
        self.owner.containerStatus = FSContainerStatus.active;
        reply([self itemForMftRef:mb_ntfs_root_mref(self.engine)], nil);
    });
}

- (void)deactivateWithOptions:(FSDeactivateOptions)options replyHandler:(void (^)(NSError * _Nullable))reply {
    (void)options;
    dispatch_async(self.queue, ^{
        int rc = 0;
        if (self.engine && !self.readOnly) {
            rc = mb_ntfs_sync(self.engine);
        }
        if (self.engine) {
            self.owner.containerStatus = FSContainerStatus.ready;
        }
        reply(rc == 0 ? nil : MBPosixError(rc));
    });
}

- (void)unmountWithReplyHandler:(void (^)(void))reply {
    [self closeEngineWithReply:^(NSError * _Nullable error) {
        (void)error;
        reply();
    }];
}

- (void)synchronizeWithFlags:(FSSyncFlags)flags replyHandler:(void (^)(NSError * _Nullable))reply {
    (void)flags;
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(MBPosixError(ENXIO));
            return;
        }
        if (self.readOnly) {
            reply(nil);
            return;
        }
        int rc = mb_ntfs_sync(self.engine);
        reply(rc == 0 ? nil : MBPosixError(rc));
    });
}

/* Attributes & lookup */
- (void)getAttributes:(FSItemGetAttributesRequest *)desiredAttributes
               ofItem:(FSItem *)item
         replyHandler:(void (^)(FSItemAttributes * _Nullable, NSError * _Nullable))reply {
    (void)desiredAttributes;
    dispatch_async(self.queue, ^{
        int itemErr = 0;
        MBFSKitNTFSItem *dpItem = MBValidatedItem(item, &itemErr);
        if (!dpItem) {
            reply(nil, MBPosixError(itemErr));
            return;
        }
        NSError *error = nil;
        FSItemAttributes *attrs = [self attributesForMftRef:dpItem.mftRef error:&error];
        reply(attrs, error);
    });
}

- (void)setAttributes:(FSItemSetAttributesRequest *)newAttributes
               onItem:(FSItem *)item
         replyHandler:(void (^)(FSItemAttributes * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(nil, MBPosixError(ENXIO));
            return;
        }
        if (self.readOnly) {
            reply(nil, MBPosixError(EROFS));
            return;
        }
        int itemErr = 0;
        MBFSKitNTFSItem *dpItem = MBValidatedItem(item, &itemErr);
        if (!dpItem) {
            reply(nil, MBPosixError(itemErr));
            return;
        }

        mb_ntfs_setattr_req_t req;
        int parseErr = 0;
        MBTranslateSetAttrRequest(newAttributes, YES, &req, &parseErr);
        if (parseErr != 0) {
            reply(nil, MBPosixError(parseErr));
            return;
        }

        uint32_t consumed = 0;
        mb_ntfs_attr_t updated;
        int rc = mb_ntfs_setattr(self.engine, dpItem.mftRef, &req, &consumed, &updated);
        if (rc != 0) {
            reply(nil, MBPosixError(rc));
            return;
        }
        newAttributes.consumedAttributes = MBConsumedFSAttributesFromEngine(consumed);
        reply(MBFSAttributesFromEngine(&updated), nil);
    });
}

- (void)lookupItemNamed:(FSFileName *)name
            inDirectory:(FSItem *)directory
           replyHandler:(void (^)(FSItem * _Nullable, FSFileName * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(nil, nil, MBPosixError(ENXIO));
            return;
        }
        int dirErr = 0;
        MBFSKitNTFSItem *dpDir = MBValidatedItem(directory, &dirErr);
        if (!dpDir) {
            reply(nil, nil, MBPosixError(dirErr));
            return;
        }
        NSString *nameStr = MBValidatedUTF8Name(name);
        if (!nameStr) {
            reply(nil, nil, MBPosixError(EINVAL));
            return;
        }

        mb_ntfs_lookup_result_t res;
        int rc = mb_ntfs_lookup(self.engine, dpDir.mftRef, nameStr.UTF8String, &res);
        if (rc != 0) {
            reply(nil, nil, MBPosixError(rc));
            return;
        }
        MBFSKitNTFSItem *foundItem = [self itemForMftRef:res.mft_ref];
        FSFileName *realName = [[FSFileName alloc] initWithCString:res.real_name];
        reply(foundItem, realName, nil);
    });
}

- (void)reclaimItem:(FSItem *)item replyHandler:(void (^)(NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if ([item isKindOfClass:MBFSKitNTFSItem.class]) {
            MBFSKitNTFSItem *dpItem = (MBFSKitNTFSItem *)item;
            NSNumber *key = @(dpItem.mftRef);
            if (self.items[key] == dpItem) {
                [self.items removeObjectForKey:key];
            }
        }
        reply(nil);
    });
}

/* Directory enumeration */
typedef struct mb_enum_bridge_ctx {
    __unsafe_unretained FSDirectoryEntryPacker *packer;
    BOOL wantAttributes;
} mb_enum_bridge_ctx_t;

static int dpEnumerateBridgeCallback(void *ctx, const mb_ntfs_dirent_t *entry) {
    @autoreleasepool {
        mb_enum_bridge_ctx_t *b = (mb_enum_bridge_ctx_t *)ctx;
        FSItemAttributes *attrs = nil;
        if (b->wantAttributes) {
            if (!entry->has_attr) {
                /* Do not fail the entire directory listing because one item has unsupported metadata. */
                return 0;
            }
            attrs = MBFSAttributesFromEngine(&entry->attr);
        }
        FSFileName *fsName = [[FSFileName alloc] initWithCString:entry->name];
        FSItemType itemType = MBFSItemTypeFromEngine(entry->type);
        FSItemID itemID = MBItemIDFromInode(entry->ino);
        BOOL packed = [b->packer packEntryWithName:fsName
                                          itemType:itemType
                                            itemID:itemID
                                        nextCookie:(FSDirectoryCookie)entry->next_cookie
                                        attributes:attrs];
        return packed ? 0 : 1;
    }
}

- (void)enumerateDirectory:(FSItem *)directory
          startingAtCookie:(FSDirectoryCookie)cookie
                  verifier:(FSDirectoryVerifier)verifier
       providingAttributes:(FSItemGetAttributesRequest * _Nullable)attributes
               usingPacker:(FSDirectoryEntryPacker *)packer
              replyHandler:(void (^)(FSDirectoryVerifier, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(1, MBPosixError(ENXIO));
            return;
        }
        int dirErr = 0;
        MBFSKitNTFSItem *dpDir = MBValidatedItem(directory, &dirErr);
        if (!dpDir) {
            reply(1, MBPosixError(dirErr));
            return;
        }
        FSDirectoryVerifier currentVerifier = [self currentVerifierForDirectoryMftRef:dpDir.mftRef];
        if (cookie != FSDirectoryCookieInitial) {
            if (verifier != currentVerifier) {
                reply(currentVerifier, [NSError errorWithDomain:FSKitErrorDomain
                                                           code:FSErrorInvalidDirectoryCookie
                                                       userInfo:nil]);
                return;
            }
        } else if (verifier != FSDirectoryVerifierInitial && verifier != currentVerifier) {
            reply(currentVerifier, [NSError errorWithDomain:FSKitErrorDomain
                                                       code:FSErrorInvalidDirectoryCookie
                                                   userInfo:nil]);
            return;
        }

        uint64_t startCookie = (cookie == FSDirectoryCookieInitial) ? 0ULL : (uint64_t)cookie;
        BOOL includeDots = (attributes == nil);
        BOOL wantAttrs = (attributes != nil);
        mb_enum_bridge_ctx_t bctx = {
            .packer = packer,
            .wantAttributes = wantAttrs,
        };
        int rc = mb_ntfs_readdir(self.engine,
                                 dpDir.mftRef,
                                 startCookie,
                                 includeDots ? true : false,
                                 wantAttrs ? true : false,
                                 dpEnumerateBridgeCallback,
                                 &bctx);
        reply(currentVerifier, rc == 0 ? nil : MBPosixError(rc));
    });
}

/* Read & Write */
- (void)readFromFile:(FSItem *)item
              offset:(off_t)offset
              length:(size_t)length
          intoBuffer:(FSMutableFileDataBuffer *)buffer
        replyHandler:(void (^)(size_t, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(0, MBPosixError(ENXIO));
            return;
        }
        int itemErr = 0;
        MBFSKitNTFSItem *dpItem = MBValidatedItem(item, &itemErr);
        if (!dpItem) {
            reply(0, MBPosixError(itemErr));
            return;
        }
        if (offset < 0) {
            reply(0, MBPosixError(EINVAL));
            return;
        }
        size_t maxLen = MIN(length, buffer.length);
        if (maxLen > MB_FSKIT_MAX_READ_CHUNK) {
            maxLen = MB_FSKIT_MAX_READ_CHUNK;
        }
        if (maxLen == 0) {
            reply(0, nil);
            return;
        }

        size_t got = 0;
        int rc = mb_ntfs_read(self.engine,
                              dpItem.mftRef,
                              (uint64_t)offset,
                              buffer.mutableBytes,
                              maxLen,
                              &got);
        reply(got, rc == 0 ? nil : MBPosixError(rc));
    });
}

- (void)writeContents:(NSData *)contents
               toFile:(FSItem *)item
             atOffset:(off_t)offset
         replyHandler:(void (^)(size_t, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(0, MBPosixError(ENXIO));
            return;
        }
        if (self.readOnly) {
            reply(0, MBPosixError(EROFS));
            return;
        }
        int itemErr = 0;
        MBFSKitNTFSItem *dpItem = MBValidatedItem(item, &itemErr);
        if (!dpItem) {
            reply(0, MBPosixError(itemErr));
            return;
        }
        if (offset < 0) {
            reply(0, MBPosixError(EINVAL));
            return;
        }
        if (contents.length == 0) {
            reply(0, nil);
            return;
        }

        size_t written = 0;
        int rc = mb_ntfs_write(self.engine,
                               dpItem.mftRef,
                               (uint64_t)offset,
                               contents.bytes,
                               contents.length,
                               &written);
        reply(written, rc == 0 ? nil : MBPosixError(rc));
    });
}

/* Creation, links, removal, rename */
- (void)createItemNamed:(FSFileName *)name
                   type:(FSItemType)type
            inDirectory:(FSItem *)directory
             attributes:(FSItemSetAttributesRequest *)newAttributes
           replyHandler:(void (^)(FSItem * _Nullable, FSFileName * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(nil, nil, MBPosixError(ENXIO));
            return;
        }
        if (self.readOnly) {
            reply(nil, nil, MBPosixError(EROFS));
            return;
        }
        int dirErr = 0;
        MBFSKitNTFSItem *dpDir = MBValidatedItem(directory, &dirErr);
        if (!dpDir) {
            reply(nil, nil, MBPosixError(dirErr));
            return;
        }
        NSString *nameStr = MBValidatedUTF8Name(name);
        if (!nameStr) {
            reply(nil, nil, MBPosixError(EINVAL));
            return;
        }

        mb_ntfs_item_type_t engineType;
        if (type == FSItemTypeFile) {
            engineType = MB_NTFS_TYPE_FILE;
        } else if (type == FSItemTypeDirectory) {
            engineType = MB_NTFS_TYPE_DIR;
        } else {
            reply(nil, nil, MBPosixError(ENOTSUP));
            return;
        }

        mb_ntfs_setattr_req_t initReq;
        MBTranslateSetAttrRequest(newAttributes, NO, &initReq, NULL);
        uint32_t consumed = 0;
        uint64_t newMref = 0;
        int rc = mb_ntfs_create(self.engine,
                                dpDir.mftRef,
                                nameStr.UTF8String,
                                engineType,
                                &initReq,
                                &consumed,
                                &newMref,
                                NULL);
        if (rc != 0) {
            reply(nil, nil, MBPosixError(rc));
            return;
        }
        [self bumpVerifierForDirectoryMftRef:dpDir.mftRef];
        newAttributes.consumedAttributes = MBConsumedFSAttributesFromEngine(consumed);
        MBFSKitNTFSItem *created = [self itemForMftRef:newMref];
        FSFileName *finalName = [[FSFileName alloc] initWithString:nameStr];
        reply(created, finalName, nil);
    });
}

- (void)createSymbolicLinkNamed:(FSFileName *)name
                    inDirectory:(FSItem *)directory
                     attributes:(FSItemSetAttributesRequest *)newAttributes
                   linkContents:(FSFileName *)contents
                   replyHandler:(void (^)(FSItem * _Nullable, FSFileName * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(nil, nil, MBPosixError(ENXIO));
            return;
        }
        if (self.readOnly) {
            reply(nil, nil, MBPosixError(EROFS));
            return;
        }
        int dirErr = 0;
        MBFSKitNTFSItem *dpDir = MBValidatedItem(directory, &dirErr);
        if (!dpDir) {
            reply(nil, nil, MBPosixError(dirErr));
            return;
        }
        NSString *nameStr = MBValidatedUTF8Name(name);
        NSString *targetStr = contents.string;
        if (!nameStr || !targetStr || targetStr.length == 0 ||
            [targetStr rangeOfString:@"\0"].location != NSNotFound) {
            reply(nil, nil, MBPosixError(EINVAL));
            return;
        }

        mb_ntfs_setattr_req_t initReq;
        MBTranslateSetAttrRequest(newAttributes, NO, &initReq, NULL);
        uint32_t consumed = 0;
        uint64_t newMref = 0;
        int rc = mb_ntfs_create_symlink(self.engine,
                                        dpDir.mftRef,
                                        nameStr.UTF8String,
                                        targetStr.UTF8String,
                                        &initReq,
                                        &consumed,
                                        &newMref,
                                        NULL);
        if (rc != 0) {
            reply(nil, nil, MBPosixError(rc));
            return;
        }
        [self bumpVerifierForDirectoryMftRef:dpDir.mftRef];
        newAttributes.consumedAttributes = MBConsumedFSAttributesFromEngine(consumed);
        MBFSKitNTFSItem *created = [self itemForMftRef:newMref];
        FSFileName *finalName = [[FSFileName alloc] initWithString:nameStr];
        reply(created, finalName, nil);
    });
}

- (void)readSymbolicLink:(FSItem *)item
            replyHandler:(void (^)(FSFileName * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(nil, MBPosixError(ENXIO));
            return;
        }
        int itemErr = 0;
        MBFSKitNTFSItem *dpItem = MBValidatedItem(item, &itemErr);
        if (!dpItem) {
            reply(nil, MBPosixError(itemErr));
            return;
        }
        char buf[MB_NTFS_MAX_SYMLINK_UTF8];
        size_t len = 0;
        int rc = mb_ntfs_readlink(self.engine, dpItem.mftRef, buf, sizeof(buf), &len);
        if (rc != 0) {
            reply(nil, MBPosixError(rc));
            return;
        }
        reply([[FSFileName alloc] initWithBytes:buf length:(NSUInteger)len], nil);
    });
}

- (void)createLinkToItem:(FSItem *)item
                   named:(FSFileName *)name
             inDirectory:(FSItem *)directory
            replyHandler:(void (^)(FSFileName * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(nil, MBPosixError(ENXIO));
            return;
        }
        if (self.readOnly) {
            reply(nil, MBPosixError(EROFS));
            return;
        }
        int itemErr = 0, dirErr = 0;
        MBFSKitNTFSItem *dpItem = MBValidatedItem(item, &itemErr);
        MBFSKitNTFSItem *dpDir = MBValidatedItem(directory, &dirErr);
        if (!dpItem || !dpDir) {
            reply(nil, MBPosixError(!dpItem ? itemErr : dirErr));
            return;
        }
        NSString *nameStr = MBValidatedUTF8Name(name);
        if (!nameStr) {
            reply(nil, MBPosixError(EINVAL));
            return;
        }

        int rc = mb_ntfs_link(self.engine,
                              dpItem.mftRef,
                              dpDir.mftRef,
                              nameStr.UTF8String);
        if (rc != 0) {
            reply(nil, MBPosixError(rc));
            return;
        }
        [self bumpVerifierForDirectoryMftRef:dpDir.mftRef];
        reply([[FSFileName alloc] initWithString:nameStr], nil);
    });
}

- (void)removeItem:(FSItem *)item
             named:(FSFileName *)name
     fromDirectory:(FSItem *)directory
      replyHandler:(void (^)(NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(MBPosixError(ENXIO));
            return;
        }
        if (self.readOnly) {
            reply(MBPosixError(EROFS));
            return;
        }
        int dirErr = 0;
        MBFSKitNTFSItem *dpDir = MBValidatedItem(directory, &dirErr);
        if (!dpDir) {
            reply(MBPosixError(dirErr));
            return;
        }
        NSString *nameStr = MBValidatedUTF8Name(name);
        if (!nameStr) {
            reply(MBPosixError(EINVAL));
            return;
        }
        int rc = mb_ntfs_remove(self.engine,
                                dpDir.mftRef,
                                nameStr.UTF8String,
                                MB_NTFS_REMOVE_ANY);
        if (rc == 0) {
            [self bumpVerifierForDirectoryMftRef:dpDir.mftRef];
            [self invalidateItemIfRemoved:item];
        }
        reply(rc == 0 ? nil : MBPosixError(rc));
    });
}

- (void)renameItem:(FSItem *)item
       inDirectory:(FSItem *)sourceDirectory
             named:(FSFileName *)sourceName
         toNewName:(FSFileName *)destinationName
       inDirectory:(FSItem *)destinationDirectory
          overItem:(FSItem * _Nullable)overItem
      replyHandler:(void (^)(FSFileName * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (!self.engine) {
            reply(nil, MBPosixError(ENXIO));
            return;
        }
        if (self.readOnly) {
            reply(nil, MBPosixError(EROFS));
            return;
        }
        int srcDirErr = 0, dstDirErr = 0;
        MBFSKitNTFSItem *dpSrcDir = MBValidatedItem(sourceDirectory, &srcDirErr);
        MBFSKitNTFSItem *dpDstDir = MBValidatedItem(destinationDirectory, &dstDirErr);
        if (!dpSrcDir || !dpDstDir) {
            reply(nil, MBPosixError(!dpSrcDir ? srcDirErr : dstDirErr));
            return;
        }
        if (item) {
            int itemErr = 0;
            if (!MBValidatedItem(item, &itemErr)) {
                reply(nil, MBPosixError(itemErr));
                return;
            }
        }
        NSString *srcStr = MBValidatedUTF8Name(sourceName);
        NSString *dstStr = MBValidatedUTF8Name(destinationName);
        if (!srcStr || !dstStr) {
            reply(nil, MBPosixError(EINVAL));
            return;
        }

        char finalName[MB_NTFS_MAX_NAME_UTF8];
        int rc = mb_ntfs_rename(self.engine,
                                dpSrcDir.mftRef,
                                srcStr.UTF8String,
                                dpDstDir.mftRef,
                                dstStr.UTF8String,
                                finalName,
                                sizeof(finalName));
        if (rc != 0) {
            reply(nil, MBPosixError(rc));
            return;
        }
        [self bumpVerifierForDirectoryMftRef:dpSrcDir.mftRef];
        if (dpDstDir.mftRef != dpSrcDir.mftRef) {
            [self bumpVerifierForDirectoryMftRef:dpDstDir.mftRef];
        }
        if (overItem && overItem != item) {
            [self invalidateItemIfRemoved:overItem];
        }
        reply([[FSFileName alloc] initWithCString:finalName], nil);
    });
}

@end

/* ==================== MBFSKitNTFSFileSystem ==================== */

static BOOL MBOptionListRequestsReadOnly(NSArray<NSString *> * _Nullable opts) {
    if (!opts) {
        return NO;
    }
    for (NSUInteger i = 0; i < opts.count; i++) {
        NSString *arg = opts[i];
        if ([arg isEqualToString:@"--rdonly"] ||
            [arg isEqualToString:@"-r"] ||
            [arg isEqualToString:@"rdonly"] ||
            [arg isEqualToString:@"ro"]) {
            return YES;
        }
        NSString *optValue = nil;
        if ([arg isEqualToString:@"-o"] && (i + 1) < opts.count) {
            optValue = opts[++i];
        } else if ([arg hasPrefix:@"-o"] && arg.length > 2) {
            optValue = [arg substringFromIndex:2];
        }
        if (optValue) {
            NSArray<NSString *> *parts = [optValue componentsSeparatedByString:@","];
            for (NSString *part in parts) {
                if ([part isEqualToString:@"rdonly"] || [part isEqualToString:@"ro"]) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

@interface MBFSKitNTFSFileSystem ()
@property (nonatomic, strong, nullable) MBFSKitNTFSVolume *loaded;
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@implementation MBFSKitNTFSFileSystem

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("io.github.mountbridge.fskit.ntfs.loader", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)probeResource:(FSResource *)resource
         replyHandler:(void (^)(FSProbeResult * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (![resource isKindOfClass:FSBlockDeviceResource.class]) {
            reply(FSProbeResult.notRecognizedProbeResult, nil);
            return;
        }
        FSBlockDeviceResource *block = (FSBlockDeviceResource *)resource;
        NSError *ioError = nil;
        mb_fskit_io_t *io = MBCreateBlockIO(block, YES, &ioError);
        if (!io) {
            reply(nil, ioError ?: MBPosixError(EIO));
            return;
        }

        mb_ntfs_probe_info_t info;
        int rc = mb_ntfs_probe(io, &info);
        mb_fskit_io_destroy(io);
        if (rc != 0) {
            reply(nil, MBPosixError(rc));
            return;
        }
        if (!info.recognized) {
            reply(FSProbeResult.notRecognizedProbeResult, nil);
            return;
        }

        NSUUID *uuid = [[NSUUID alloc] initWithUUIDBytes:info.uuid];
        FSContainerIdentifier *cid = [[FSContainerIdentifier alloc] initWithUUID:uuid];
        NSString *name = info.label[0] ? ([NSString stringWithUTF8String:info.label] ?: @"") : @"";

        if (!info.usable) {
            reply([FSProbeResult recognizedProbeResultWithName:name containerID:cid], nil);
        } else if (info.health.writable_safe && block.writable) {
            reply([FSProbeResult usableProbeResultWithName:name containerID:cid], nil);
        } else {
            reply([FSProbeResult usableButLimitedProbeResultWithName:name containerID:cid], nil);
        }
    });
}

- (void)loadResource:(FSResource *)resource
             options:(FSTaskOptions *)options
        replyHandler:(void (^)(FSVolume * _Nullable, NSError * _Nullable))reply {
    dispatch_async(self.queue, ^{
        if (self.loaded) {
            reply(nil, MBPosixError(EBUSY));
            return;
        }
        if (![resource isKindOfClass:FSBlockDeviceResource.class]) {
            reply(nil, MBPosixError(EINVAL));
            return;
        }
        FSBlockDeviceResource *block = (FSBlockDeviceResource *)resource;
        BOOL requestedRO = MBOptionListRequestsReadOnly(options.taskOptions);
        BOOL effectiveRO = requestedRO || !block.writable;

        NSError *ioError = nil;
        mb_fskit_io_t *io = MBCreateBlockIO(block, effectiveRO, &ioError);
        if (!io) {
            reply(nil, ioError ?: MBPosixError(EIO));
            return;
        }

        mb_ntfs_open_options_t openOpts;
        memset(&openOpts, 0, sizeof(openOpts));
        openOpts.read_only = effectiveRO ? true : false;
        openOpts.case_sensitive = false;
        openOpts.take_io_ownership = true;
        openOpts.uid = (uint32_t)getuid();
        openOpts.gid = (uint32_t)getgid();

        mb_ntfs_volume_t *engine = NULL;
        mb_ntfs_health_t health;
        int rc = mb_ntfs_open(io, &openOpts, &engine, &health);
        if (rc != 0 || !engine) {
            mb_fskit_io_destroy(io);
            NSError *err = MBPosixError(rc ? rc : EIO);
            self.containerStatus = [FSContainerStatus notReadyWithStatus:err];
            reply(nil, err);
            return;
        }

        uint8_t uuidBytes[16];
        mb_ntfs_uuid(engine, uuidBytes);
        NSUUID *uuid = [[NSUUID alloc] initWithUUIDBytes:uuidBytes];
        const char *cLabel = mb_ntfs_label(engine);
        NSString *label = (cLabel && *cLabel) ? ([NSString stringWithUTF8String:cLabel] ?: @"") : @"";

        MBFSKitNTFSVolume *vol = [[MBFSKitNTFSVolume alloc] initWithResource:block
                                                                      engine:engine
                                                                        uuid:uuid
                                                                  volumeName:label
                                                                    readOnly:mb_ntfs_is_read_only(engine) ? YES : NO];
        vol.owner = self;
        self.loaded = vol;
        self.containerStatus = FSContainerStatus.ready;
        reply(vol, nil);
    });
}

- (void)unloadResource:(FSResource *)resource
               options:(FSTaskOptions *)options
          replyHandler:(void (^)(NSError * _Nullable))reply {
    (void)resource;
    (void)options;
    dispatch_async(self.queue, ^{
        MBFSKitNTFSVolume *vol = self.loaded;
        self.loaded = nil;
        if (vol) {
            [vol closeEngineWithReply:reply];
        } else {
            self.containerStatus = [FSContainerStatus notReadyWithStatus:MBPosixError(ENXIO)];
            reply(nil);
        }
    });
}

- (NSProgress * _Nullable)startCheckWithTask:(FSTask *)task
                                     options:(FSTaskOptions *)options
                                       error:(NSError * _Nullable * _Nullable)error {
    (void)options;
    __block MBFSKitNTFSVolume *vol = nil;
    dispatch_sync(self.queue, ^{
        vol = self.loaded;
    });
    if (!vol) {
        if (error) *error = MBPosixError(ENXIO);
        return nil;
    }
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:1];
    dispatch_async(self.queue, ^{
        /* Never silently mutate or repair NTFS here; verify cleanliness read-only. */
        BOOL clean = [vol checkHealthWritableSafe];
        progress.completedUnitCount = 1;
        if (clean) {
            [task didCompleteWithError:nil];
        } else {
            [task logMessage:@"NTFS volume is dirty, hibernated, or has an unclean $LogFile; refusing automatic repair."];
            [task didCompleteWithError:[NSError errorWithDomain:FSKitErrorDomain
                                                           code:FSErrorResourceDamaged
                                                       userInfo:nil]];
        }
    });
    return progress;
}

- (NSProgress * _Nullable)startFormatWithTask:(FSTask *)task
                                      options:(FSTaskOptions *)options
                                        error:(NSError * _Nullable * _Nullable)error {
    (void)task;
    (void)options;
    if (error) *error = MBPosixError(ENOTSUP);
    return nil;
}

@end
