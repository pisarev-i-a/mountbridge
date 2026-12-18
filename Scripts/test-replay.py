#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Windows journal replay & undo tests for ntfs-preflight / ntfs-undo:
undo journal, boot-sector SHA-256 volume matching across BSD name changes,
torn writes & out-of-order flush rollback, O(N) large-journal performance,
persistent /var/db crash recovery surviving /var/run wipes, parallel preflight
locking, live mb-guard dev-*.lock detection, and --prune-undo rotation.
Disposable image files and attached test images only, never a real disk."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import struct
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--tools', default=str(ROOT / '.build/ntfs-tools/bin'))
args = parser.parse_args()
BIN = Path(args.tools)
PREFLIGHT, FIXTURE, UNDO, UNDO_TEST, MKNTFS = (
    BIN / n for n in ['ntfs-preflight', 'ntfs-fixture', 'ntfs-undo', 'ntfs-undo-test', 'mkntfs']
)
FILES = {'a.bin': (300000, 1), 'b.bin': (2 * 1024 * 1024 + 17, 2)}
passed = 0


def check(value, description):
    global passed
    assert value, description
    passed += 1
    print('PASS: ' + description, flush=True)


def fixture(*arguments):
    r = subprocess.run([str(FIXTURE), *map(str, arguments)], capture_output=True, timeout=120)
    assert r.returncode == 0, r.stderr.decode()
    return r.stdout


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def boot_fp(path):
    with open(path, 'rb') as f:
        sec = f.read(512)
    assert len(sec) == 512 and sec[3:11] == b'NTFS    '
    return hashlib.sha256(sec).hexdigest()


def file_digests(image):
    return {name: hashlib.sha256(fixture('cat', image, name)).hexdigest() for name in FILES}


def preflight(image, tool=None, state=None, db=None, timeout=60):
    env = {'PATH': '/usr/bin:/bin'}
    if tool:
        env['MOUNTBRIDGE_TEST_REPLAY_TOOL'] = str(tool)
    if state:
        env['MOUNTBRIDGE_TEST_STATE'] = str(state)
    if db:
        env['MOUNTBRIDGE_TEST_DB'] = str(db)
    r = subprocess.run([str(PREFLIGHT), str(image)], capture_output=True, text=True, timeout=timeout, env=env)
    return r.returncode, r.stdout, r.stderr


def status(image, db=None):
    fp = boot_fp(image)
    base_dir = Path(db) if db else Path(image).parent
    return json.loads((base_dir / f'replay-{fp}.json').read_text())


def wrapper(folder, name, body):
    path = folder / name
    path.write_text('#!/bin/sh\n' + body + f'\nexec "{UNDO_TEST}" "$@"\n')
    path.chmod(0o755)
    return path


with tempfile.TemporaryDirectory(prefix='mountbridge-replay-', dir=ROOT / '.build') as directory:
    folder = Path(directory)
    base = folder / 'base.img'
    with base.open('wb') as f:
        f.truncate(64 * 1024 * 1024)
    subprocess.run([str(MKNTFS), '-F', '-Q', '-L', 'MountBridgeTest', str(base)], check=True, capture_output=True, timeout=60)
    for file, (length, seed) in FILES.items():
        fixture('put', base, file, length, seed)
    expected = file_digests(base)

    def case(name, *steps):
        sub = folder / name
        sub.mkdir()
        img = sub / 'volume.img'
        shutil.copyfile(base, img)
        for step in steps:
            fixture(*step[:1], img, *step[1:])
        return img

    # 1. Undo journal basics, boot-sector SHA-256 matching & BSD name-change tolerance.
    image = case('undo', ('garbage', 3))
    before = sha(image)
    r = subprocess.run([str(UNDO_TEST), str(image)], capture_output=True, text=True, env={'PATH': '/usr/bin:/bin'})
    check(r.returncode == 3 and 'refused without MOUNTBRIDGE_UNDO' in r.stderr and sha(image) == before,
          'writable mount is refused without an undo journal')

    journal = image.parent / 'u.dpundo'
    r = subprocess.run([str(UNDO_TEST), str(image)], capture_output=True, text=True,
                       env={'PATH': '/usr/bin:/bin', 'MOUNTBRIDGE_UNDO': str(journal)})
    changed = sha(image)
    check(r.returncode == 0 and json.loads(r.stdout) == {'ok': 1, 'records': 4} and changed != before,
          'journalled writes reach the image')

    r = subprocess.run([str(UNDO), '--check', str(journal), str(image)], capture_output=True, text=True)
    check(r.returncode == 0 and sha(image) == changed, 'undo check passes without writing')

    # Different volume (distinct boot-sector volume serial number -> different SHA-256) MUST be refused.
    other = image.parent / 'other.img'
    shutil.copyfile(image, other)
    with other.open('r+b') as f:
        f.seek(72)
        orig_vsn = f.read(8)
        f.seek(72)
        f.write(bytes(b ^ 0xFF for b in orig_vsn))
    other_before = sha(other)
    r = subprocess.run([str(UNDO), str(journal), str(other)], capture_output=True, text=True)
    check(r.returncode == 3 and sha(other) == other_before,
          'undo refuses a journal whose boot-sector SHA-256 does not match another volume')

    # Same volume under a renamed path (simulating disk6s2 -> disk9s2 after reboot) MUST succeed!
    renamed = image.parent / 'disk9s2.img'
    shutil.copyfile(image, renamed)
    r = subprocess.run([str(UNDO), str(journal), str(renamed)], capture_output=True, text=True)
    check(r.returncode == 0 and sha(renamed) == before,
          'undo matches volume by boot-sector SHA-256 even after device name changes')

    # Extraneous post-journal write ('Z') MUST be refused in strict (non-resume) mode.
    saved = image.parent / 'saved.img'
    shutil.copyfile(image, saved)
    with image.open('r+b') as f:
        f.seek(8 * 1024 * 1024 + 100)
        f.write(b'Z')
    t_before = sha(image)
    r = subprocess.run([str(UNDO), str(journal), str(image)], capture_output=True, text=True)
    check(r.returncode == 8 and 'Nothing was written' in r.stderr and sha(image) == t_before,
          'undo refuses a volume changed after the journal in strict mode')

    # Mid-sector torn/corrupted bytes inside a journaled record ARE restored by --resume!
    r = subprocess.run([str(UNDO), '--resume', str(journal), str(image)], capture_output=True, text=True)
    check(r.returncode == 0 and sha(image) == before,
          'undo --resume safely restores mid-sector corrupted torn bytes within verified journal ranges')

    # Restore post-replay state, test exact rollback, then verify second undo is refused.
    os.replace(saved, image)
    r = subprocess.run([str(UNDO), str(journal), str(image)], capture_output=True, text=True)
    check(r.returncode == 0 and sha(image) == before, 'undo restores every byte exactly')
    with journal.open('ab') as f:
        f.write(b'MBREC1\n\0' + b'\x01' * 7)
    r = subprocess.run([str(UNDO), '--check', str(journal), str(image)], capture_output=True, text=True)
    check(r.returncode == 8, 'a restored volume no longer matches the journal, so a second undo is refused')

    # 1b. Torn write (partial block write) & out-of-order flush rollback!
    torn_img = case('torn', ('garbage', 3))
    torn_orig = torn_img.parent / 'orig.img'
    shutil.copyfile(torn_img, torn_orig)
    orig_sha = sha(torn_orig)
    torn_j = torn_img.parent / 'torn.dpundo'
    subprocess.run([str(UNDO_TEST), str(torn_img)], check=True, capture_output=True,
                   env={'PATH': '/usr/bin:/bin', 'MOUNTBRIDGE_UNDO': str(torn_j)})
    # Simulate BOTH out-of-order flush (first extent partially reverted to orig while later unaligned write at 20MB+3 stayed)
    # AND torn write (bytes 4096..8191 of the 8MB write reverted to orig, bytes 0..4095 remain after).
    with torn_orig.open('rb') as src, torn_img.open('r+b') as dst:
        src.seek(8 * 1024 * 1024 + 4096)
        half = src.read(4096)
        dst.seek(8 * 1024 * 1024 + 4096)
        dst.write(half)
    check(sha(torn_img) != orig_sha, 'torn + out-of-order state differs from original')
    r = subprocess.run([str(UNDO), str(torn_j), str(torn_img)], capture_output=True, text=True)
    check(r.returncode == 0 and sha(torn_img) == orig_sha,
          f'ntfs-undo safely rolls back torn write + out-of-order flush to exact original bytes: {r.stderr.strip()}')

    # Pure out-of-order flush across disjoint blocks (write 0 never hit disk, write 3 did hit disk).
    ooo_img = case('ooo', ('garbage', 3))
    ooo_orig = ooo_img.parent / 'orig.img'
    shutil.copyfile(ooo_img, ooo_orig)
    ooo_sha = sha(ooo_orig)
    ooo_j = ooo_img.parent / 'ooo.dpundo'
    subprocess.run([str(UNDO_TEST), str(ooo_img)], check=True, capture_output=True,
                   env={'PATH': '/usr/bin:/bin', 'MOUNTBRIDGE_UNDO': str(ooo_j)})
    with ooo_orig.open('rb') as src, ooo_img.open('r+b') as dst:
        src.seek(8 * 1024 * 1024)
        dst.seek(8 * 1024 * 1024)
        dst.write(src.read(8192))  # records 0,1,2 never reached disk; record 3 at 20MB+3 DID reach disk!
    r = subprocess.run([str(UNDO), '--resume', str(ooo_j), str(ooo_img)], capture_output=True, text=True)
    check(r.returncode == 0 and sha(ooo_img) == ooo_sha,
          f'ntfs-undo --resume rolls back out-of-order flush with no linear prefix cutoff: {r.stderr.strip()}')

    # 1c. O(N) performance test with 10,000 records (would hang for hours under O(N^3)!).
    perf_img = case('perf', ('garbage', 3))
    perf_orig = perf_img.parent / 'orig.img'
    shutil.copyfile(perf_img, perf_orig)
    perf_orig_sha = sha(perf_orig)
    perf_fp = boot_fp(perf_img)
    perf_j = perf_img.parent / 'many.dpundo'
    N_RECS = 10000
    N_BLOCKS = 512
    base_off = 12 * 1024 * 1024
    with perf_img.open('r+b') as img_f, perf_j.open('wb') as jf:
        hdr = str(perf_img).encode() + b'\x00FP=' + perf_fp.encode()
        jf.write(b'MBUNDO1\n' + struct.pack('<I', len(hdr)) + hdr)
        img_f.seek(base_off)
        cur_data = bytearray(img_f.read(N_BLOCKS * 512))
        for i in range(N_RECS):
            blk = i % N_BLOCKS
            off = base_off + blk * 512
            bef = bytes(cur_data[blk * 512:(blk + 1) * 512])
            aft = bytes([(i + blk) & 0xFF]) * 512
            jf.write(b'MBREC1\n\x00' + struct.pack('<qI', off, 512) + bef + aft)
            cur_data[blk * 512:(blk + 1) * 512] = aft
        img_f.seek(base_off)
        img_f.write(cur_data)
    t0 = time.time()
    r = subprocess.run([str(UNDO), str(perf_j), str(perf_img)], capture_output=True, text=True, timeout=30)
    elapsed = time.time() - t0
    check(r.returncode == 0 and sha(perf_img) == perf_orig_sha and elapsed < 5.0,
          f'O(N) ntfs-undo restored {N_RECS} records in {elapsed:.3f}s (exact match)')

    # 2. Real ntfs-replay on a pending journal it cannot apply: dry run stops it.
    image = case('pending', ('restart', 1, 1, 'dirty'))
    before = sha(image)
    code, out, err = preflight(image)
    st = status(image)
    check(code == 23 and 'незавершённые изменения Windows' in err and 'Диск не изменён' in err and sha(image) == before,
          'unappliable Windows journal: dry run refuses, nothing written')
    check(st['state'] == 'refused' and not list(image.parent.glob('undo-*')),
          'refusal recorded, no undo journal created')

    # 3. A replay that completes and leaves a clean journal.
    good = wrapper(folder, 'replay-good.sh', 'MB_TEST_CLEAN=1;export MB_TEST_CLEAN')
    image = case('good', ('restart', 1, 1, 'dirty'))
    original = image.parent / 'original.img'
    shutil.copyfile(image, original)
    code, out, err = preflight(image, tool=good)
    st = status(image)
    check(code == 0 and 'применил незавершённые изменения' in out and 'изменено блоков: 2' in out and 'passed' in out,
          'pending journal is applied and the volume passes: ' + err)
    check(file_digests(image) == expected, 'files are intact after the replay')
    after = sha(image)
    code, out, _ = preflight(image)
    check(code == 0 and 'применил' not in out and sha(image) == after, 'second run finds a clean journal and writes nothing')
    undo = Path(st['undo'])
    check(st['state'] == 'done' and st['writes'] == 2 and undo.exists(), 'undo journal kept after success')
    r = subprocess.run([str(UNDO), str(undo), str(image)], capture_output=True, text=True)
    check(r.returncode == 0 and sha(image) == sha(original), 'a successful replay can still be undone byte for byte')

    # 4. A replay that fails midway after writing: automatic rollback.
    failing = wrapper(folder, 'replay-fail.sh', 'MB_TEST_EXIT=1;export MB_TEST_EXIT')
    image = case('fail', ('restart', 1, 1, 'dirty'))
    before = sha(image)
    code, _, err = preflight(image, tool=failing)
    check(code == 23 and 'автоматически восстановлены' in err and sha(image) == before and status(image)['state'] == 'rolled-back',
          'failed replay is rolled back to the exact previous bytes')
    code, _, err = preflight(image, tool=failing)
    check(code == 23 and 'автоматически восстановлены' in err and sha(image) == before and len(list(image.parent.glob('undo-*'))) == 1,
          'a recent rollback is reported without another attempt')

    # 5. A replay that exits 0 but leaves the journal pending: rolled back too.
    unclean = wrapper(folder, 'replay-unclean.sh', ':')
    image = case('unclean', ('restart', 1, 1, 'dirty'))
    before = sha(image)
    code, _, err = preflight(image, tool=unclean)
    check(code == 23 and 'not clean after the replay' in err and sha(image) == before,
          'replay that does not leave a clean volume is rolled back')

    # 6. Persistent /var/db auto-rollback surviving simulated reboot (/var/run wiped + device renamed disk6s2 -> disk9s2)
    #    + JSON parser trap ("reason" containing escaped "state":"done" before real "state":"running").
    sub6 = folder / 'reboot-recovery'
    sub6.mkdir()
    run_dir = sub6 / 'var-run'
    db_dir = sub6 / 'var-db'
    run_dir.mkdir()
    db_dir.mkdir(mode=0o700)
    img_before_reboot = sub6 / 'disk6s2.img'
    shutil.copyfile(base, img_before_reboot)
    fixture('restart', img_before_reboot, 1, 1, 'dirty')
    orig6 = sub6 / 'original.img'
    shutil.copyfile(img_before_reboot, orig6)
    fp6 = boot_fp(img_before_reboot)
    stale_undo = db_dir / 'undo-disk6s2-1.dpundo'
    subprocess.run([str(UNDO_TEST), str(img_before_reboot)], capture_output=True,
                   env={'PATH': '/usr/bin:/bin', 'MOUNTBRIDGE_UNDO': str(stale_undo)}, check=True)
    # Write persistent status into db_dir with a JSON parser trap before "state".
    (db_dir / f'replay-{fp6}.json').write_text(
        '{"reason":"trap \\"state\\":\\"done\\"","device":"disk6s2.img","state":"running",'
        f'"time":{int(time.time())},"writes":0,"undo":"{stale_undo}","fp":"{fp6}"}}\n'
    )
    check(sha(img_before_reboot) != sha(orig6), 'interrupted replay left partial writes')
    # Simulate reboot: wipe /var/run AND rename device disk6s2 -> disk9s2!
    shutil.rmtree(run_dir)
    run_dir.mkdir()
    img_after_reboot = sub6 / 'disk9s2.img'
    img_before_reboot.rename(img_after_reboot)
    code, out, err = preflight(img_after_reboot, tool=good, state=run_dir, db=db_dir)
    with img_after_reboot.open('rb') as a, orig6.open('rb') as b:
        a.seek(8 * 1024 * 1024)
        b.seek(8 * 1024 * 1024)
        same = a.read(16384) == b.read(16384)
    check(code == 0 and 'применил' in out and same and file_digests(img_after_reboot) == expected,
          'persistent /var/db recovery rolls back across /var/run wipe + BSD name change (and resists JSON trap): ' + err)

    # 7. Caller timeout never interrupts a running replay.
    slow = wrapper(folder, 'replay-slow.sh', 'sleep 2;MB_TEST_CLEAN=1;export MB_TEST_CLEAN')
    image = case('slow', ('restart', 1, 1, 'dirty'))
    env = {'PATH': '/usr/bin:/bin', 'MOUNTBRIDGE_TEST_REPLAY_TOOL': str(slow)}
    p = subprocess.Popen([str(PREFLIGHT), str(image)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    time.sleep(0.8)
    p.send_signal(signal.SIGTERM)
    p.wait(timeout=10)
    check(p.returncode != 0 and status(image)['state'] == 'running',
          'caller timeout ends the preflight while the replay keeps running')
    started = time.time()
    code, out, err = preflight(image, tool=slow)
    check(code == 0 and 'применил' in out and time.time() - started > 0.3,
          'the next request waits for the running replay and then passes: ' + err)
    check(file_digests(image) == expected and len(list(image.parent.glob('undo-*'))) == 1, 'only one replay ran')

    # 8. Parallel ntfs-preflight invocations serialize via exclusive flock (no double spawn, no race).
    par_img = case('parallel', ('restart', 1, 1, 'dirty'))
    env = {'PATH': '/usr/bin:/bin', 'MOUNTBRIDGE_TEST_REPLAY_TOOL': str(slow)}
    p1 = subprocess.Popen([str(PREFLIGHT), str(par_img)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    p2 = subprocess.Popen([str(PREFLIGHT), str(par_img)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    out1, err1 = p1.communicate(timeout=60)
    out2, err2 = p2.communicate(timeout=60)
    check(p1.returncode == 0 and p2.returncode == 0 and len(list(par_img.parent.glob('undo-*'))) == 1,
          f'parallel ntfs-preflight serializes cleanly with single undo journal (rc={p1.returncode},{p2.returncode})')

    # 9. Active mb-guard dev-*.lock blocks ntfs-preflight writes (returns exit 20 Resource busy).
    lock_img = case('devlock', ('garbage', 3))
    lock_before = sha(lock_img)
    lock_state = lock_img.parent / 'run'
    lock_state.mkdir()
    dev_lock_path = lock_state / f'dev-{lock_img.name}.lock'
    lfd = os.open(str(dev_lock_path), os.O_RDWR | os.O_CREAT, 0o644)
    fcntl.flock(lfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    try:
        code, _, err = preflight(lock_img, state=lock_state)
    finally:
        fcntl.flock(lfd, fcntl.LOCK_UN)
        os.close(lfd)
    check(code == 20 and 'Cannot read NTFS metadata: Resource busy' in err and sha(lock_img) == lock_before,
          'ntfs-preflight detects held dev-*.lock and refuses writes with exit 20')

    # 10. --prune-undo rotation test: prunes >7d & excess >5 completed, NEVER deletes active/undo-failed!
    prune_dir = folder / 'prune-db'
    prune_dir.mkdir(mode=0o700)
    now_t = time.time()
    # 7 recent completed journals + 2 very old completed journals
    for i in range(7):
        f = prune_dir / f'undo-comp-recent-{i}.dpundo'
        f.write_bytes(b'MBUNDO1\n')
        os.utime(f, (now_t - i * 60, now_t - i * 60))
    for i in range(2):
        f = prune_dir / f'undo-comp-old-{i}.dpundo'
        f.write_bytes(b'MBUNDO1\n')
        os.utime(f, (now_t - 10 * 86400, now_t - 10 * 86400))
    # 1 old active "running" journal + 1 old "undo-failed" journal -> MUST SURVIVE!
    active_u = prune_dir / 'undo-active-interrupted.dpundo'
    active_u.write_bytes(b'MBUNDO1\n')
    os.utime(active_u, (now_t - 30 * 86400, now_t - 30 * 86400))
    failed_u = prune_dir / 'undo-failed-recovery.dpundo'
    failed_u.write_bytes(b'MBUNDO1\n')
    os.utime(failed_u, (now_t - 30 * 86400, now_t - 30 * 86400))
    (prune_dir / 'replay-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json').write_text(
        json.dumps({'state': 'running', 'undo': str(active_u)})
    )
    (prune_dir / 'replay-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.json').write_text(
        json.dumps({'state': 'undo-failed', 'undo': str(failed_u)})
    )
    (prune_dir / 'replay-cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.json').write_text(
        json.dumps({'state': 'done', 'undo': str(prune_dir / 'undo-comp-old-0.dpundo')})
    )
    r = subprocess.run([str(PREFLIGHT), '--prune-undo', str(prune_dir)], capture_output=True, text=True, timeout=30)
    remaining_comp = sorted(p.name for p in prune_dir.glob('undo-comp-*.dpundo'))
    check(
        r.returncode == 0
        and active_u.exists()
        and failed_u.exists()
        and len(remaining_comp) == 5
        and not (prune_dir / 'undo-comp-old-0.dpundo').exists()
        and not (prune_dir / 'undo-comp-old-1.dpundo').exists()
        and (prune_dir / 'undo-comp-recent-0.dpundo').exists(),
        f'--prune-undo keeps 5 newest completed, removes old/excess, preserves active & undo-failed: {r.stdout.strip()} ({remaining_comp})',
    )

    # 10b. Audit regression tests:
    #      - legacy journal without FP refuses --resume on extraneous bytes
    #      - --check-only fails closed (exit 28) on persistent undo-failed / running state
    #      - --prune-undo on missing directory (ENOENT) exits 0 with Pruned 0 / kept 0
    #      - replay_worker fails closed without invoking ntfs-replay when save_status fails
    #      - replay-<dev>.lock has mode 0644 even under umask 0077
    leg_img = case('legacy-no-fp', ('garbage', 3))
    leg_j = leg_img.parent / 'legacy.dpundo'
    leg_off = 10 * 1024 * 1024
    with leg_img.open('r+b') as img_f, leg_j.open('wb') as jf:
        hdr = str(leg_img).encode()  # legacy header without \x00FP=...
        jf.write(b'MBUNDO1\n' + struct.pack('<I', len(hdr)) + hdr)
        img_f.seek(leg_off)
        bef = img_f.read(512)
        aft = bytes((b ^ 0x55) for b in bef)
        jf.write(b'MBREC1\n\x00' + struct.pack('<qI', leg_off, 512) + bef + aft)
        # Write extraneous byte (neither before nor after) at offset 0 of the record.
        ext = bytes((b ^ 0xAA) for b in bef)
        img_f.seek(leg_off)
        img_f.write(ext)
    leg_before = sha(leg_img)
    r = subprocess.run([str(UNDO), '--resume', str(leg_j), str(leg_img)], capture_output=True, text=True)
    check(r.returncode == 8 and sha(leg_img) == leg_before,
          'legacy undo journal without SHA-256 fingerprint refuses --resume torn-write overwrite (exit 8)')

    chk_img = case('check-only-db')  # clean NTFS image!
    chk_fp = boot_fp(chk_img)
    chk_db = chk_img.parent / 'db'
    chk_missing_db = chk_img.parent / 'missing-db'
    chk_env = {'PATH': '/usr/bin:/bin', 'MOUNTBRIDGE_TEST_DB': str(chk_missing_db)}
    r = subprocess.run([str(PREFLIGHT), '--check-only', str(chk_img)], capture_output=True, text=True, env=chk_env)
    check(r.returncode == 0 and not chk_missing_db.exists(),
          '--check-only passes on clean NTFS with missing db dir without creating it')

    chk_db.mkdir(mode=0o700)
    chk_env['MOUNTBRIDGE_TEST_DB'] = str(chk_db)
    for bad_state in ('undo-failed', 'running'):
        (chk_db / f'replay-{chk_fp}.json').write_text(
            json.dumps({'state': bad_state, 'undo': str(chk_db / 'undo-x.dpundo'), 'fp': chk_fp}) + '\n'
        )
        r = subprocess.run([str(PREFLIGHT), '--check-only', str(chk_img)], capture_output=True, text=True, env=chk_env)
        check(r.returncode == 28,
              f'--check-only fails closed (exit 28) on clean volume with persistent state={bad_state} (got {r.returncode})')

    missing_prune = folder / 'prune-nonexistent-dir'
    r = subprocess.run([str(PREFLIGHT), '--prune-undo', str(missing_prune)], capture_output=True, text=True, timeout=30)
    check(r.returncode == 0 and 'Pruned 0' in r.stdout and 'kept 0' in r.stdout and not missing_prune.exists(),
          f'--prune-undo on missing directory (ENOENT) exits 0 cleanly: {r.stdout.strip()}')

    fc_img = case('failclosed-status', ('restart', 1, 1, 'dirty'))
    fc_before = sha(fc_img)
    fc_run = fc_img.parent / 'run'
    fc_db = fc_img.parent / 'db'
    fc_run.mkdir()
    fc_db.mkdir(mode=0o700)
    fc_marker = fc_img.parent / 'real-replay-invoked'
    fc_tool = fc_img.parent / 'failclosed-replay.sh'
    fc_tool.write_text(
        '#!/bin/sh\n'
        f'if [ "$1" = "-n" ]; then chmod 0500 "{fc_db}"; exit 0; fi\n'
        f'touch "{fc_marker}"\n'
        f'exec "{UNDO_TEST}" "$@"\n'
    )
    fc_tool.chmod(0o755)
    try:
        code, _, err = preflight(fc_img, tool=fc_tool, state=fc_run, db=fc_db)
    finally:
        fc_db.chmod(0o700)
    check(code == 23 and not fc_marker.exists() and sha(fc_img) == fc_before,
          f'replay_worker aborts fail-closed without invoking ntfs-replay when save_status fails (rc={code})')

    um_img = case('umask-lock', ('restart', 1, 1, 'dirty'))
    um_run = um_img.parent / 'run'
    um_db = um_img.parent / 'db'
    um_run.mkdir(mode=0o755)
    um_db.mkdir(mode=0o700)
    um_env = {
        'PATH': '/usr/bin:/bin',
        'MOUNTBRIDGE_TEST_REPLAY_TOOL': str(good),
        'MOUNTBRIDGE_TEST_STATE': str(um_run),
        'MOUNTBRIDGE_TEST_DB': str(um_db),
    }
    r = subprocess.run(
        [str(PREFLIGHT), str(um_img)],
        capture_output=True, text=True, timeout=60, env=um_env,
        preexec_fn=lambda: os.umask(0o077),
    )
    um_lock = um_run / f'replay-{um_img.name}.lock'
    um_mode = os.stat(um_lock).st_mode & 0o777
    check(r.returncode == 0 and um_mode == 0o644,
          f'replay-<dev>.lock is explicitly 0644 even under umask 0077 (got {oct(um_mode)})')

    # 10c. Interrupted replay followed by Windows chkdsk / clean mount + extraneous writes:
    #      ntfs-preflight must run strict ntfs-undo (no --resume) and refuse to overwrite Windows data (exit 28).
    win_img = case('windows-clean-after-interrupt')  # clean NTFS volume
    win_fp = boot_fp(win_img)
    win_run = win_img.parent / 'run'
    win_db = win_img.parent / 'db'
    win_run.mkdir(mode=0o755)
    win_db.mkdir(mode=0o700)
    win_j = win_db / f'undo-{win_fp}-win.dpundo'
    win_off = 10 * 1024 * 1024
    with win_img.open('r+b') as img_f, win_j.open('wb') as jf:
        hdr = f'{win_img}\x00FP={win_fp}'.encode()
        jf.write(b'MBUNDO1\n' + struct.pack('<I', len(hdr)) + hdr)
        img_f.seek(win_off)
        bef = img_f.read(512)
        aft = bytes((b ^ 0x55) for b in bef)
        jf.write(b'MBREC1\n\x00' + struct.pack('<qI', win_off, 512) + bef + aft)
        # Simulate Windows writing unrelated bytes (neither before nor after) on the clean volume.
        ext = bytes((b ^ 0xAA) for b in bef)
        img_f.seek(win_off)
        img_f.write(ext)
    (win_db / f'replay-{win_fp}.json').write_text(
        json.dumps({'state': 'running', 'undo': str(win_j), 'fp': win_fp}) + '\n'
    )
    win_before = sha(win_img)
    code, _, err = preflight(win_img, state=win_run, db=win_db)
    check(code == 28 and sha(win_img) == win_before,
          f'clean volume modified externally after interrupted replay refuses --resume overwrite (exit {code}): {err.strip()}')

    # 11. The production /dev path, through an attached test image.
    image = case('device', ('restart', 1, 1, 'dirty'))
    before = sha(image)
    state = image.parent / 'state'
    state.mkdir()
    attached = plistlib.loads(subprocess.check_output([
        '/usr/bin/hdiutil', 'attach', '-nomount', '-nobrowse',
        '-imagekey', 'diskimage-class=CRawDiskImage', '-plist', str(image),
    ]))
    device = [e['dev-entry'] for e in attached['system-entities']][0]
    try:
        assert device.startswith('/dev/disk') and device in subprocess.check_output(['/usr/bin/hdiutil', 'info'], text=True), 'attached test image'
        code, _, err = preflight(device)
        check(code == 23 and 'не защищены' in err, 'a device without a protected state folder is never replayed')
        subprocess.run(['/usr/sbin/diskutil', 'mount', 'readOnly', device], check=True, capture_output=True, timeout=60)
        time.sleep(3)
        code, _, err = preflight(device, state=state)
        check(code == 20 and 'Cannot read NTFS metadata: Resource busy' in err,
              'a mounted device keeps the exact busy text used for handoff')
        subprocess.run(['/usr/sbin/diskutil', 'unmount', device], check=True, capture_output=True, timeout=60)
        code, _, err = preflight(device, state=state)
        check(code == 23 and 'Диск не изменён' in err, 'device path: dry run refuses the unappliable journal')
    finally:
        subprocess.run(['/usr/bin/hdiutil', 'detach', device], capture_output=True, timeout=60)
    check(sha(image) == before, 'device was not written')

print(f'{passed} replay checks passed')
