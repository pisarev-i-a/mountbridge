// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// Omit `--acl` by default so restrictive `deny delete` ACLs from foreign drives
/// never lock rescued copies on the user's Mac.
let rescueDittoFlags = ["-X", "--rsrc", "--extattr"]

struct RescueResult: Equatable {
    var completed: Int
    var failed: Int
    var cancelled: Bool
    var folder: URL?
    var message: String
}

func pathInside(_ path: String, root: String) -> Bool {
    path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
}

func deduplicateRescueSelections(_ urls: [URL]) -> [URL] {
    let indexed = urls.enumerated().map {
        (idx: $0.offset, url: $0.element, path: $0.element.standardizedFileURL.path)
    }
    let sortedByDepth = indexed.sorted {
        if $0.path.count != $1.path.count { return $0.path.count < $1.path.count }
        return $0.idx < $1.idx
    }
    var kept: [(idx: Int, url: URL, path: String)] = []
    for candidate in sortedByDepth {
        if kept.contains(where: { pathInside(candidate.path, root: $0.path) }) {
            continue
        }
        kept.append(candidate)
    }
    return kept.sorted { $0.idx < $1.idx }.map(\.url)
}

func isNoSpaceErrorText(_ text: String) -> Bool {
    let lower = text.lowercased()
    return lower.contains("no space left on device")
        || lower.contains("enospc")
        || lower.contains("disk full")
}

private func estimatedMinimumBytesNeeded(for source: URL) -> Int64? {
    var st = stat()
    guard lstat(source.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0 else {
        return nil
    }
    let size = Int64(st.st_size)
    if st.st_blocks > 0 {
        let (allocated, overflow) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
        if !overflow && allocated > 0 {
            return min(size, allocated)
        }
    }
    return size
}

func filesystemContaining(_ path: String) -> MountedFilesystem? {
    var record = statfs()
    guard statfs(path, &record) == 0 else { return nil }
    func decode<T>(_ value: inout T) -> String {
        withUnsafeBytes(of: &value) {
            String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }
    return MountedFilesystem(
        path: decode(&record.f_mntonname),
        source: decode(&record.f_mntfromname),
        kind: decode(&record.f_fstypename),
        writable: (record.f_flags & UInt32(MNT_RDONLY)) == 0,
        totalBytes: safeByteCount(record.f_blocks, record.f_bsize),
        availableBytes: safeByteCount(record.f_bavail, record.f_bsize)
    )
}

func rescueDestinationAllowed(
    _ destination: URL,
    source: Volume,
    inventory: Inventory,
    records: [MountedFilesystem],
    resolvedMount: MountedFilesystem? = nil,
    internalDevice: (String) -> Bool
) -> Bool {
    guard inventory.error == nil else { return false }
    let path = destination.resolvingSymlinksInPath().standardizedFileURL.path
    guard let record = resolvedMount ?? records.filter({ pathInside(path, root: $0.path) }).max(by: { $0.path.count < $1.path.count }),
          record.writable else {
        return false
    }
    if let id = bsdDeviceFromMountSource(record.source) {
        if id == source.whole
            || id.hasPrefix(source.whole + "s")
            || (inventory.mountsByWhole[source.whole] ?? []).contains(record.path)
            || inventory.volumes.contains(where: { $0.whole == source.whole && $0.mounted && $0.mount == record.path }) {
            return false
        }
        return internalDevice(id)
            || inventory.mountsByWhole.contains {
                $0.key != source.whole && $0.value.contains(record.path)
            }
            || inventory.volumes.contains {
                $0.mounted && $0.mount == record.path && $0.whole != source.whole && !$0.internalDisk
            }
    }
    if record.kind == "lifs",
       !(inventory.mountsByWhole[source.whole] ?? []).contains(record.path),
       inventory.volumes.contains(where: {
           $0.mounted && $0.mount == record.path && $0.whole != source.whole && !$0.internalDisk
       }) {
        return true
    }
    if localNTFSRecord(record, path: record.path),
       let owner = inventory.volumes.first(where: { $0.mounted && $0.mount == record.path }) {
        return owner.whole != source.whole && !owner.internalDisk && !owner.readOnly && owner.accessKnown
    }
    return false
}

func selectedRescueSource(_ url: URL, mount: String) -> Bool {
    let path = url.standardizedFileURL.path
    // Top-level symlinks and special files are rejected. ditto -X preserves nested
    // symlinks instead of following them and skips nested mounted filesystems.
    var info = stat()
    var root = stat()
    guard pathInside(path, root: mount),
          lstat(path, &info) == 0,
          stat(mount, &root) == 0,
          info.st_dev == root.st_dev,
          (info.st_mode & S_IFMT) == S_IFREG || (info.st_mode & S_IFMT) == S_IFDIR else {
        return false
    }
    return pathInside(
        url.resolvingSymlinksInPath().path,
        root: URL(fileURLWithPath: mount).resolvingSymlinksInPath().path
    )
}

struct RescueEnvironment {
    var validate: (Volume) -> Volume? = validatedVolume
    var destinationAllowed: (URL, Volume) -> Bool = { destination, source in
        guard let mount = filesystemContaining(destination.path) else { return false }
        let mounted = mountedFilesystems()
        return rescueDestinationAllowed(
            destination,
            source: source,
            inventory: Inventory.read(),
            records: mounted,
            resolvedMount: mount,
            internalDevice: { diskDescription($0, mounted: mounted)?["Internal"] as? Bool == true }
        )
    }
    var copy: (URL, URL, URL, EjectCancellation, (String) -> Void) -> CommandResult = { source, destination, log, cancel, progress in
        maintenanceCommand(
            "/usr/bin/ditto",
            rescueDittoFlags + [source.path, destination.path],
            log: log,
            cancel: cancel,
            progress: progress
        )
    }
}

func rescueFiles(
    _ selected: [URL],
    from volume: Volume,
    to destination: URL,
    cancellation: EjectCancellation,
    environment env: RescueEnvironment = .init(),
    progress: (String) -> Void
) -> RescueResult {
    func rejected(_ text: String) -> RescueResult {
        RescueResult(completed: 0, failed: selected.count, cancelled: cancellation.cancelled, folder: nil, message: text)
    }

    guard !selected.isEmpty,
          let current = env.validate(volume),
          current.mounted,
          env.destinationAllowed(destination, current) else {
        return rejected(L("rescue.rejected.selection", "Select readable files from this volume and a destination folder on another physical drive or on your Mac. Copying did not start."))
    }

    var validCandidates: [URL] = []
    var skippedItems: [URL] = []
    for url in selected {
        if selectedRescueSource(url, mount: current.mount) {
            validCandidates.append(url)
        } else {
            skippedItems.append(url)
        }
    }
    guard !validCandidates.isEmpty else {
        return rejected(L("rescue.rejected.selection", "Select readable files from this volume and a destination folder on another physical drive or on your Mac. Copying did not start."))
    }

    if cancellation.cancelled {
        return rejected(L("rescue.rejected.cancelled", "Copy canceled before starting."))
    }

    let workItems = deduplicateRescueSelections(validCandidates)
    let totalCount = workItems.count + skippedItems.count

    let folder = destination.resolvingSymlinksInPath().appendingPathComponent("MountBridge-Saved-" + UUID().uuidString)
    guard mkdir(folder.path, 0o700) == 0 else {
        let err = errno
        let detail = (err == ENOSPC || err == EDQUOT)
            ? L("rescue.error.no_space", "Not enough free space on the destination drive.")
            : NSError(domain: NSPOSIXErrorDomain, code: Int(err)).localizedDescription
        return rejected(L("rescue.rejected.mkdir", "Could not create destination folder: %@", detail))
    }

    guard let destinationMount = filesystemContaining(folder.path) else {
        _ = rmdir(folder.path)
        return rejected(L("rescue.stopped.changed", "Device or path changed. Remaining copy operations stopped."))
    }

    var completed = 0
    var failed = skippedItems.count
    var details: [String] = []
    var outOfSpace = false

    for (skippedIndex, skipped) in skippedItems.enumerated() {
        let skippedDetail = L(
            "rescue.error.symlink_special",
            "%@ (symbolic link or special file)",
            skipped.lastPathComponent
        )
        details.append(L(
            "rescue.error.item_unconfirmed",
            "Item %d not confirmed: %@",
            workItems.count + skippedIndex + 1,
            skippedDetail
        ))
    }

    for (index, source) in workItems.enumerated() {
        if cancellation.cancelled { break }
        let currentDestMount = filesystemContaining(folder.path)
        let stillSameMount = currentDestMount?.path == destinationMount.path
            && currentDestMount?.source == destinationMount.source
        guard let now = env.validate(volume),
              now.mount == current.mount,
              stillSameMount,
              env.destinationAllowed(folder, now),
              selectedRescueSource(source, mount: now.mount) else {
            failed += workItems.count - index
            details.append(L("rescue.stopped.changed", "Device or path changed. Remaining copy operations stopped."))
            break
        }

        if let destMount = currentDestMount, destMount.totalBytes > 0 {
            let insufficientSpace = destMount.availableBytes == 0
                || (estimatedMinimumBytesNeeded(for: source).map { $0 > destMount.availableBytes } == true)
            if insufficientSpace {
                outOfSpace = true
                failed += workItems.count - index
                details.append(L(
                    "rescue.error.item_unconfirmed",
                    "Item %d not confirmed: %@",
                    index + 1,
                    L("rescue.error.no_space", "Not enough free space on the destination drive.")
                ))
                break
            }
        }

        let itemFolder = folder.appendingPathComponent(String(format: "%03d", index + 1))
        guard mkdir(itemFolder.path, 0o700) == 0 else {
            let err = errno
            if err == ENOSPC || err == EDQUOT {
                outOfSpace = true
                failed += workItems.count - index
                details.append(L(
                    "rescue.error.item_unconfirmed",
                    "Item %d not confirmed: %@",
                    index + 1,
                    L("rescue.error.no_space", "Not enough free space on the destination drive.")
                ))
                break
            }
            failed += 1
            details.append(L("rescue.error.item_mkdir", "Could not create folder for item %d.", index + 1))
            continue
        }

        let log = folder.appendingPathComponent("copy-\(index + 1).log")
        progress(L(
            "rescue.progress.item",
            "Saving item %d of %d: %@. Source drive is never modified.",
            index + 1,
            workItems.count,
            source.lastPathComponent
        ))
        let result = env.copy(source, itemFolder.appendingPathComponent(source.lastPathComponent), log, cancellation, progress)
        if cancellation.cancelled {
            details.append(L("rescue.stopped.partial", "Current item may have been copied partially."))
            break
        }
        if result.code != 0 && isNoSpaceErrorText(result.text) {
            outOfSpace = true
            failed += workItems.count - index
            details.append(L("rescue.error.item_unconfirmed", "Item %d not confirmed: %@", index + 1, String(result.text.suffix(1000))))
            break
        }
        let finalDestMount = filesystemContaining(folder.path)
        let stillSameMountAfter = finalDestMount?.path == destinationMount.path
            && finalDestMount?.source == destinationMount.source
        if result.code == 0 && !result.timedOut,
           stillSameMountAfter,
           let final = env.validate(volume),
           final.mount == current.mount,
           env.destinationAllowed(folder, final) {
            completed += 1
        } else if !stillSameMountAfter {
            failed += workItems.count - index
            details.append(L("rescue.stopped.changed", "Device or path changed. Remaining copy operations stopped."))
            break
        } else {
            failed += 1
            details.append(L("rescue.error.item_unconfirmed", "Item %d not confirmed: %@", index + 1, String(result.text.suffix(1000))))
        }
    }

    let summary = L("rescue.summary.base", "Completed copying %d of %d selected items. Failed: %d.", completed, totalCount, failed)
        + (cancellation.cancelled ? L("rescue.summary.cancelled_suffix", " Copying stopped; partial files were kept.") : "")
        + L("rescue.summary.disclaimer", "\nThis is a copy of readable files. Deleted files and unreadable sectors were not recovered; byte-for-byte verification was not performed.")

    do {
        try (summary + "\n\n" + details.joined(separator: "\n"))
            .write(to: folder.appendingPathComponent("REPORT.txt"), atomically: true, encoding: .utf8)
    } catch {
        if !outOfSpace {
            details.append(L("rescue.error.write_report", "Could not write summary report: %@", error.localizedDescription))
        }
    }

    return RescueResult(
        completed: completed,
        failed: failed,
        cancelled: cancellation.cancelled,
        folder: folder,
        message: summary + (details.isEmpty ? "" : "\n" + details.joined(separator: "\n"))
    )
}
