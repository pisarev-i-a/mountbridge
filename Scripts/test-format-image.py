#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Integration test for Resources/format-disk.sh on disposable virtual hdiutil images ONLY.
Never opens or formats any physical user disk."""
import hashlib
import pathlib
import plistlib
import re
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'Resources/format-disk.sh'
MKNTFS = ROOT / '.build/ntfs-tools/bin/mkntfs'
PREFLIGHT = ROOT / '.build/ntfs-tools/bin/ntfs-preflight'


def run_cmd(args, env=None, check=True):
    r = subprocess.run(args, env=env, capture_output=True, text=True, errors='replace')
    if check and r.returncode != 0:
        raise AssertionError(f'command failed ({r.returncode}): {args}\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}')
    return r


def attach_raw(image_path):
    out = subprocess.check_output(
        ['/usr/bin/hdiutil', 'attach', '-nomount', '-nobrowse', '-plist', str(image_path)]
    )
    entities = plistlib.loads(out)['system-entities']
    whole = next(e['dev-entry'] for e in entities if re.fullmatch(r'/dev/disk[0-9]+', e['dev-entry']))
    return whole.removeprefix('/dev/')


def get_media_session(whole):
    out = subprocess.check_output(['/usr/sbin/ioreg', '-r', '-c', 'IOMedia', '-a', '-w', '0'])
    nodes = plistlib.loads(out)
    def walk(items):
        for item in items:
            if not isinstance(item, dict):
                continue
            if item.get('BSD Name') == whole and item.get('Whole') is True:
                return str(item.get('IORegistryEntryID'))
            ch = item.get('IORegistryEntryChildren')
            if isinstance(ch, list):
                res = walk(ch)
                if res is not None:
                    return res
        return None
    return walk(nodes if isinstance(nodes, list) else [nodes]) or ''


def exercise_scheme(scheme, label):
    with tempfile.TemporaryDirectory(prefix='mountbridge-format-test-') as folder:
        img = pathlib.Path(folder) / f'fixture-{scheme}.sparseimage'
        device = None
        try:
            # 320 MB disposable sparse disk image (large enough for real GPT 200 MB EFI + data partition!)
            run_cmd(['/usr/bin/hdiutil', 'create', '-size', '320m', '-type', 'SPARSE', '-fs', 'HFS+', '-volname', 'OldVol', str(img)])
            device = attach_raw(img)
            info = plistlib.loads(subprocess.check_output(['/usr/sbin/diskutil', 'info', '-plist', f'/dev/{device}']))
            assert info.get('VirtualOrPhysical') == 'Virtual', f'expected Virtual image, got {info.get("VirtualOrPhysical")}'
            size = str(info['TotalSize'])
            media_name = info.get('IORegistryEntryName') or info.get('MediaName', '')
            session = get_media_session(device)
            assert session.isdigit(), f'expected numeric media session, got {session!r}'

            env = dict(
                PATH='/usr/bin:/bin:/usr/sbin:/sbin',
                LANG='en_US.UTF-8',
                MOUNTBRIDGE_FORMAT_ALLOW_TEST_IMAGE='1',
            )

            # Negative control 1: mismatched expected size must fail closed without formatting.
            bad = run_cmd(
                ['/bin/bash', str(SCRIPT), device, label, scheme, '12345', media_name, str(MKNTFS), str(PREFLIGHT), session],
                env=env,
                check=False,
            )
            assert bad.returncode != 0 and 'size changed' in bad.stderr, bad.stderr
            print(f'PASS: {scheme} rejects mismatched expected size')

            # Negative control 2: mismatched mediaSession (TOCTOU disk swap) must fail closed without formatting.
            bad_sess = run_cmd(
                ['/bin/bash', str(SCRIPT), device, label, scheme, size, media_name, str(MKNTFS), str(PREFLIGHT), '999999999999'],
                env=env,
                check=False,
            )
            assert bad_sess.returncode != 0 and 'session changed' in bad_sess.stderr, bad_sess.stderr
            print(f'PASS: {scheme} rejects mismatched mediaSession (TOCTOU swap guard)')

            # Positive end-to-end NTFS format on disposable image.
            res = run_cmd(
                ['/bin/bash', str(SCRIPT), device, label, scheme, size, media_name, str(MKNTFS), str(PREFLIGHT), session],
                env=env,
                check=True,
            )
            m = re.search(r'MOUNTBRIDGE_FORMAT_OK part=(disk[0-9]+s[0-9]+) scheme=(\S+)', res.stdout)
            assert m, f'missing OK marker in output:\n{res.stdout}\n{res.stderr}'
            part = m.group(1)
            assert part.startswith(device + 's'), f'unexpected partition {part} for {device}'

            # Independently verify NTFS cleanliness via ntfs-preflight --check-only.
            pf = run_cmd([str(PREFLIGHT), '--check-only', f'/dev/{part}'])
            assert 'clean NTFS' in pf.stdout.lower() or pf.returncode == 0

            # Independently verify macOS fstyp identifies the partition as NTFS (fstyp exits 1 when recognized).
            fstyp = run_cmd(['/sbin/fstyp', f'/dev/{part}'], check=False)
            assert fstyp.stdout.strip() == 'ntfs', f'expected fstyp=ntfs, got rc={fstyp.returncode} out={fstyp.stdout!r}'

            # Independently verify partition table scheme matches request.
            whole_info = plistlib.loads(subprocess.check_output(['/usr/sbin/diskutil', 'info', '-plist', f'/dev/{device}']))
            expected_content = 'GUID_partition_scheme' if scheme == 'GPT' else 'FDisk_partition_scheme'
            assert whole_info.get('Content') == expected_content, f'expected {expected_content}, got {whole_info.get("Content")}'

            # Independently verify macOS read-only mount sees the exact requested volume label!
            run_cmd(['/usr/sbin/diskutil', 'mount', 'readOnly', f'/dev/{part}'])
            part_info = plistlib.loads(subprocess.check_output(['/usr/sbin/diskutil', 'info', '-plist', f'/dev/{part}']))
            assert part_info.get('FilesystemType') == 'ntfs', f'expected ntfs, got {part_info.get("FilesystemType")}'
            assert part_info.get('VolumeName') == label, f'expected label {label!r}, got {part_info.get("VolumeName")!r}'
            print(f'PASS: {scheme} NTFS formatted, preflight clean, mounted readOnly with exact label {label!r} on {part}')
            time.sleep(0.5)
            run_cmd(['/usr/sbin/diskutil', 'unmount', f'/dev/{part}'])
        finally:
            if device is not None:
                subprocess.run(['/usr/bin/hdiutil', 'detach', f'/dev/{device}'], check=False, capture_output=True)


def exercise_apfs_to_ntfs_unset_lang(label):
    """Verifies APFS -> NTFS formatting (synthesized APFS container teardown without EBUSY)
    and Cyrillic NTFS volume labeling when LANG / LC_ALL are completely unset (osascript env)."""
    with tempfile.TemporaryDirectory(prefix='mountbridge-format-apfs-test-') as folder:
        img = pathlib.Path(folder) / 'fixture-apfs.sparseimage'
        device = None
        try:
            run_cmd(['/usr/bin/hdiutil', 'create', '-size', '320m', '-type', 'SPARSE', '-fs', 'APFS', '-volname', 'OldAPFS', str(img)])
            out = subprocess.check_output(
                ['/usr/bin/hdiutil', 'attach', '-nobrowse', '-plist', str(img)]
            )
            entities = plistlib.loads(out)['system-entities']
            physical_wholes = []
            for e in entities:
                dev = e.get('dev-entry', '')
                if re.fullmatch(r'/dev/disk[0-9]+', dev):
                    dinfo = plistlib.loads(subprocess.check_output(['/usr/sbin/diskutil', 'info', '-plist', dev]))
                    if not dinfo.get('APFSContainerReference') or dinfo.get('Content') == 'GUID_partition_scheme':
                        physical_wholes.append(dev.removeprefix('/dev/'))
            assert physical_wholes, f'failed to locate physical whole disk for APFS image: {entities}'
            device = physical_wholes[0]

            info = plistlib.loads(subprocess.check_output(['/usr/sbin/diskutil', 'info', '-plist', f'/dev/{device}']))
            assert info.get('VirtualOrPhysical') == 'Virtual', f'expected Virtual image, got {info.get("VirtualOrPhysical")}'
            size = str(info['TotalSize'])
            media_name = info.get('IORegistryEntryName') or info.get('MediaName', '')
            session = get_media_session(device)
            assert session.isdigit(), f'expected numeric media session, got {session!r}'

            # Intentionally omit LANG and LC_ALL to emulate osascript minimal environment.
            env = dict(
                PATH='/usr/bin:/bin:/usr/sbin:/sbin',
                MOUNTBRIDGE_FORMAT_ALLOW_TEST_IMAGE='1',
            )

            res = run_cmd(
                ['/bin/bash', str(SCRIPT), device, label, 'GPT', size, media_name, str(MKNTFS), str(PREFLIGHT), session],
                env=env,
                check=True,
            )
            m = re.search(r'MOUNTBRIDGE_FORMAT_OK part=(disk[0-9]+s[0-9]+) scheme=(\S+)', res.stdout)
            assert m, f'missing OK marker in output:\n{res.stdout}\n{res.stderr}'
            part = m.group(1)
            assert part.startswith(device + 's'), f'unexpected partition {part} for {device}'

            pf = run_cmd([str(PREFLIGHT), '--check-only', f'/dev/{part}'])
            assert 'clean NTFS' in pf.stdout.lower() or pf.returncode == 0

            fstyp = run_cmd(['/sbin/fstyp', f'/dev/{part}'], check=False)
            assert fstyp.stdout.strip() == 'ntfs', f'expected fstyp=ntfs, got rc={fstyp.returncode} out={fstyp.stdout!r}'

            run_cmd(['/usr/sbin/diskutil', 'mount', 'readOnly', f'/dev/{part}'])
            part_info = plistlib.loads(subprocess.check_output(['/usr/sbin/diskutil', 'info', '-plist', f'/dev/{part}']))
            assert part_info.get('FilesystemType') == 'ntfs', f'expected ntfs, got {part_info.get("FilesystemType")}'
            assert part_info.get('VolumeName') == label, f'expected label {label!r}, got {part_info.get("VolumeName")!r}'
            print(f'PASS: APFS -> NTFS with unset LANG formatted cleanly and preserved Cyrillic label {label!r} on {part}')
            time.sleep(0.5)
            run_cmd(['/usr/sbin/diskutil', 'unmount', f'/dev/{part}'])
        finally:
            if device is not None:
                subprocess.run(['/usr/bin/hdiutil', 'detach', f'/dev/{device}'], check=False, capture_output=True)


def main():
    assert SCRIPT.is_file(), f'missing {SCRIPT}'
    assert MKNTFS.is_file(), f'missing {MKNTFS}'
    assert PREFLIGHT.is_file(), f'missing {PREFLIGHT}'
    # 1. GPT + standard ASCII label
    exercise_scheme('GPT', 'MountBridgeData')
    # 2. GPT + long UTF-8 Cyrillic label (>11 chars, proves staging label works!)
    exercise_scheme('GPT', 'Диск Данные 2026 Тест')
    # 3. MBR + ASCII label
    exercise_scheme('MBRFormat', 'TVData26')
    # 4. Mounted APFS container -> NTFS with unset LANG and Cyrillic label
    exercise_apfs_to_ntfs_unset_lang('Архив АПФС 2026')
    print('All disposable-image NTFS format tests passed')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='mb-setup-check-') as staging:
        stage = pathlib.Path(staging)
        installer = stage / 'MacOS/mb-installer'
        installer.parent.mkdir()
        run_cmd(['/usr/bin/swiftc', '-parse-as-library', '-warnings-as-errors',
                 str(ROOT / 'Sources/Installer/Installer.swift'), str(ROOT / 'Sources/Installer/FormatGuard.swift'),
                 '-o', str(installer)])
        run_cmd(['/usr/bin/codesign', '--force', '--sign', '-', str(installer)])
        # Exercise the same private copy, digest pin, and strict signature checks as setup.
        source = SCRIPT.read_text()
        SCRIPT = stage / 'Resources/format-disk.sh'
        SCRIPT.parent.mkdir()
        SCRIPT.write_text(source.replace('@MB_INSTALLER_SHA256@', hashlib.sha256(installer.read_bytes()).hexdigest()))
        main()
