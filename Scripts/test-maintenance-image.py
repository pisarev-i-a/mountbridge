#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise real macOS Verify, Repair & Rescue across disposable HFS+, ExFAT, FAT32 & APFS images."""
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
sources = ['Localization', 'Core', 'Ejection', 'NTFS', 'Recovery', 'Maintenance', 'Rescue']
test_bin = root / '.build/MaintenanceImageTests'

subprocess.run(
    [
        '/usr/bin/swiftc',
        '-warnings-as-errors',
        '-parse-as-library',
        '-target', f'{platform.machine()}-apple-macosx14.0',
        *[str(root / f'Sources/{s}.swift') for s in sources],
        str(root / 'Tests/MaintenanceImageTests.swift'),
        '-framework', 'Security',
        '-framework', 'ServiceManagement',
        '-o', str(test_bin),
    ],
    check=True,
)


def attach(image: Path, *, readonly: bool = False, nomount: bool = False):
    args = ['/usr/bin/hdiutil', 'attach', '-nobrowse', '-plist']
    if readonly:
        args.append('-readonly')
    if nomount:
        args.append('-nomount')
    args.append(str(image))
    return plistlib.loads(subprocess.check_output(args))['system-entities']


def find_whole(entities) -> str:
    return next(e['dev-entry'] for e in entities if re.fullmatch(r'/dev/disk[0-9]+', e['dev-entry']))


def find_data_partition(entities, whole: str) -> str:
    for e in entities:
        dev = e['dev-entry']
        if dev == whole:
            continue
        hint = e.get('content-hint', '')
        if 'GUID' in hint or 'FDisk' in hint or 'Apple_partition_scheme' in hint or hint == 'EFI':
            continue
        return dev
    raise RuntimeError(f'No data partition in {entities}')


with tempfile.TemporaryDirectory(prefix='mountbridge-maintenance-test-') as directory:
    folder = Path(directory)
    payload = b'MountBridge maintenance fixture\n' * 4096

    # 1. HFS+: verify, approved repair, post-repair verify, read-only payload check
    hfs_img = folder / 'hfs.dmg'
    dev = None
    try:
        subprocess.run(
            ['/usr/bin/hdiutil', 'create', '-size', '32m', '-fs', 'HFS+', '-volname', 'DP-Maint-HFS', str(hfs_img)],
            check=True, capture_output=True,
        )
        ents = attach(hfs_img)
        dev = find_whole(ents)
        vol = next(e for e in ents if 'mount-point' in e)
        (Path(vol['mount-point']) / 'payload.bin').write_bytes(payload)
        subprocess.run([str(test_bin), 'hfs-verify-repair', dev[5:], vol['dev-entry'][5:], str(hfs_img), str(folder)], check=True)
        subprocess.run(['/usr/bin/hdiutil', 'detach', dev], check=True, capture_output=True)
        dev = None
        ents = attach(hfs_img, readonly=True)
        dev = find_whole(ents)
        mount = next(e['mount-point'] for e in ents if 'mount-point' in e)
        assert (Path(mount) / 'payload.bin').read_bytes() == payload
        print('PASS: HFS+ payload unchanged after repair and read-only reattach')
    finally:
        if dev is not None:
            subprocess.run(['/usr/bin/hdiutil', 'detach', dev], check=True, capture_output=True)

    # 2. ExFAT: clean verify -> ditto rescue -> busy verify (.blocked) -> real boot corruption ->
    #           verify (.needsRepair) -> approved repair -> post-repair verify (.repaired) -> payload intact!
    exfat_img = folder / 'exfat.dmg'
    dev = None
    try:
        subprocess.run(
            ['/usr/bin/hdiutil', 'create', '-size', '40m', '-fs', 'ExFAT', '-volname', 'DP-EXFAT', str(exfat_img)],
            check=True, capture_output=True,
        )
        ents = attach(exfat_img)
        dev = find_whole(ents)
        vol = next(e for e in ents if 'mount-point' in e)
        payload_path = Path(vol['mount-point']) / 'payload.bin'
        payload_path.write_bytes(payload)
        subprocess.run([str(test_bin), 'clean-verify', dev[5:], vol['dev-entry'][5:], str(exfat_img), str(folder)], check=True)
        subprocess.run([str(test_bin), 'rescue-file', dev[5:], vol['dev-entry'][5:], str(exfat_img), str(folder)], check=True)
        # Hold open file handle so diskutil verifyVolume gets -69673 / unable to unmount -> must be .blocked!
        with payload_path.open('rb'):
            subprocess.run([str(test_bin), 'busy-verify', dev[5:], vol['dev-entry'][5:], str(exfat_img), str(folder)], check=True)
        subprocess.run(['/usr/bin/hdiutil', 'detach', dev], check=True, capture_output=True)
        dev = None

        # Flip main boot-region checksum sector byte (backup boot region remains valid for fsck_exfat repair)
        raw = bytearray(exfat_img.read_bytes())
        idx = raw.find(b'\xeb\x76\x90EXFAT   ')
        assert idx >= 0, 'ExFAT boot signature not found'
        raw[idx + 11 * 512] ^= 0xFF
        exfat_img.write_bytes(bytes(raw))

        ents2 = attach(exfat_img, nomount=True)
        dev = find_whole(ents2)
        part = find_data_partition(ents2, dev)
        subprocess.run([str(test_bin), 'corrupt-verify-repair', dev[5:], part[5:], str(exfat_img), str(folder)], check=True)
        subprocess.run(['/usr/bin/hdiutil', 'detach', dev], check=True, capture_output=True)
        dev = None

        ents3 = attach(exfat_img, readonly=True)
        dev = find_whole(ents3)
        mount3 = next(e['mount-point'] for e in ents3 if 'mount-point' in e)
        assert (Path(mount3) / 'payload.bin').read_bytes() == payload
        print('PASS: ExFAT payload 100% intact after real corruption repair & read-only reattach')
    finally:
        if dev is not None:
            subprocess.run(['/usr/bin/hdiutil', 'detach', dev], check=True, capture_output=True)

    # 3. FAT32 (MS-DOS): clean verify
    fat_img = folder / 'fat32.dmg'
    dev = None
    try:
        subprocess.run(
            ['/usr/bin/hdiutil', 'create', '-size', '40m', '-fs', 'MS-DOS FAT32', '-volname', 'MBFAT32', str(fat_img)],
            check=True, capture_output=True,
        )
        ents = attach(fat_img)
        dev = find_whole(ents)
        vol = next(e for e in ents if 'mount-point' in e)
        subprocess.run([str(test_bin), 'clean-verify', dev[5:], vol['dev-entry'][5:], str(fat_img), str(folder)], check=True)
    finally:
        if dev is not None:
            subprocess.run(['/usr/bin/hdiutil', 'detach', dev], check=True, capture_output=True)

    # 4. APFS: clean verify (synthesized APFS volume on physical disk image whole)
    apfs_img = folder / 'apfs.dmg'
    dev = None
    try:
        subprocess.run(
            ['/usr/bin/hdiutil', 'create', '-size', '40m', '-fs', 'APFS', '-volname', 'MBAPFS', str(apfs_img)],
            check=True, capture_output=True,
        )
        ents = attach(apfs_img)
        dev = find_whole(ents)
        vol = next(e for e in ents if 'mount-point' in e)
        subprocess.run([str(test_bin), 'clean-verify', dev[5:], vol['dev-entry'][5:], str(apfs_img), str(folder)], check=True)
        time.sleep(0.3)
    finally:
        if dev is not None:
            subprocess.run(['/usr/bin/hdiutil', 'detach', dev], check=True, capture_output=True)

print('ALL REAL-IMAGE MAINTENANCE TESTS PASSED (HFS+, ExFAT corrupt+busy+rescue, FAT32, APFS)')
