// SPDX-License-Identifier: GPL-3.0-or-later
import FSKit
@main struct MountBridgeNativeExtension: UnaryFileSystemExtension {
    let fileSystem = MBNativeFileSystem()
}
