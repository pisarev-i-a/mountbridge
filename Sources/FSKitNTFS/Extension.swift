// SPDX-License-Identifier: GPL-3.0-or-later
import FSKit

@main
struct MountBridgeNTFSExtension: UnaryFileSystemExtension {
    let fileSystem = MBFSKitNTFSFileSystem()
}
