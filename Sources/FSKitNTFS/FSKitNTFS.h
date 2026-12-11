// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * FSKitNTFS.h - Native Apple FSKit Read-Write NTFS extension interfaces.
 */

#import <FSKit/FSKit.h>

NS_ASSUME_NONNULL_BEGIN

API_AVAILABLE(macos(15.4))
@interface MBFSKitNTFSVolume : FSVolume <FSVolumeOperations, FSVolumeReadWriteOperations>
@end

API_AVAILABLE(macos(15.4))
@interface MBFSKitNTFSFileSystem : FSUnaryFileSystem <FSUnaryFileSystemOperations, FSManageableResourceMaintenanceOperations>
@end

NS_ASSUME_NONNULL_END
