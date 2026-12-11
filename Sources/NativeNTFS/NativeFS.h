// SPDX-License-Identifier: GPL-3.0-or-later
#import <FSKit/FSKit.h>
NS_ASSUME_NONNULL_BEGIN
@interface MBNativeFileSystem : FSUnaryFileSystem <FSUnaryFileSystemOperations,FSManageableResourceMaintenanceOperations>
@end
NS_ASSUME_NONNULL_END
