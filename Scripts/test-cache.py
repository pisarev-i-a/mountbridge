#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for the NTFS-3G write cache & mb-guard (Sources/NTFSCache).

1. Model test (safe & fast modes): random reads/writes/seeks/syncs compared with
   an in-memory model; safe-mode honest fsync/F_FULLFSYNC durability; fast-mode
   coalescing + dirty-overflow flush; lock-free non-cached FD pass-through +
   async-signal-safe SIGUSR1 self-pipe; MB_SYNC_INTERVAL validation; 2-arg fcntl.
2. Raw node of an attached test image (/dev/rdiskN + O_EXLOCK contention).
3. mb-guard, mb-foreground & ntfs-3g-nfs.sh unit/process tests (ALWAYS run even
   when private go-nfsv4/ntfs-3g-nfs.bin binaries are absent from payload).
4. Live NTFS-3G + mb-guard crash-recovery tests (run when private binaries exist
   in --payload, skipped cleanly otherwise).
Image files and attached test images only, never a real disk."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--build', default=str(ROOT / '.build/mbcache'))
parser.add_argument('--payload', help='payload folder with bin/ntfs-3g-nfs wrapper (enables live NTFS-3G tests if present)')
parser.add_argument('--tools', default=str(ROOT / '.build/ntfs-tools/bin'))
args = parser.parse_args()
BUILD = Path(args.build)
LIB, TEST = BUILD / 'libmbcache.dylib', BUILD / 'mbcache-test'
passed = 0


def check(value, description):
    global passed
    assert value, description
    passed += 1
    print('PASS: ' + description, flush=True)


def cache_env(device, **extra):
    env = {'PATH': '/usr/bin:/bin', 'DYLD_INSERT_LIBRARIES': str(LIB), 'MB_CACHE_DEVICE': str(device)}
    env.update({k: str(v) for k, v in extra.items()})
    return env


def find_bin(name):
    if args.payload:
        p = Path(args.payload) / 'bin' / name
        if p.is_file() and os.access(p, os.X_OK):
            return p
    b = BUILD / name
    if b.is_file() and os.access(b, os.X_OK):
        return b
    return None


with tempfile.TemporaryDirectory(prefix='mountbridge-cache-', dir=ROOT / '.build') as directory:
    folder = Path(directory)
    guard_test = folder / 'guard-attachment-tests'
    subprocess.run(['/usr/bin/clang', '-O2', '-Wall', '-Wextra', '-Werror',
                    ROOT / 'Tests/GuardAttachmentTests.c', '-framework', 'DiskArbitration',
                    '-framework', 'CoreFoundation', '-framework', 'IOKit', '-o', guard_test], check=True)
    subprocess.run([guard_test], check=True, timeout=10)
    base = folder / 'base.img'
    base.write_bytes(os.urandom(24 * 1024 * 1024 + 1536))  # not a multiple of the 4 KiB page

    # 1a. Model test in default safe mode & explicit fast mode across cache sizes and intervals.
    configs = [
        ('safe', 1, 1, 64, 1000),
        ('safe', 2, 0, 4, 0.05),
        ('fast', 1, 1, 64, 1000),
        ('fast', 1, 1, 64, 0),
        ('fast', 64, 64, 256, 5),
        ('fast', 8, 3, 1024, 1000),
    ]
    for mode, dirty, clean, big, interval in configs:
        for seed in (11, 12):
            image = folder / 't.img'
            shutil.copyfile(base, image)
            r = subprocess.run(
                [str(TEST), str(image), str(seed), '6000'],
                capture_output=True, text=True, timeout=300,
                env=cache_env(
                    image,
                    MB_CACHE_MODE=mode,
                    MB_CACHE_DIRTY_MB=dirty,
                    MB_CACHE_CLEAN_MB=clean,
                    MB_CACHE_BIG_READ_KB=big,
                    MB_SYNC_INTERVAL=interval,
                    MB_EXPECT_CACHED=1,
                ),
            )
            check(
                r.returncode == 0 and 'bytes identical' in r.stdout,
                f'model test mode={mode} dirty={dirty}MB clean={clean}MB big={big}KB interval={interval}s seed={seed}: {r.stderr.strip()}',
            )

    # 1b. Safe mode (default when MB_CACHE_MODE unset): every fsync & F_FULLFSYNC flushes immediately.
    image = folder / 'safe-sync.img'
    shutil.copyfile(base, image)
    r = subprocess.run(
        [str(TEST), str(image), '31', '1000'],
        capture_output=True, text=True, timeout=120,
        env=cache_env(
            image,
            MB_CACHE_DIRTY_MB=4,
            MB_SYNC_INTERVAL=1000,
            MB_EXPECT_CACHED=1,
            MB_EXPECT_SAFE_SYNC=1,
            MB_TEST_FCNTL_2ARG=1,
            MB_CACHE_LOG=1,
        ),
    )
    check(
        r.returncode == 0 and 'bytes identical' in r.stdout and 'mode=safe' in r.stderr,
        f'default safe mode flushes immediately on fsync() and F_FULLFSYNC (plus 2-arg fcntl): {r.stderr.strip()}',
    )

    # 1c. Fast mode (explicit opt-in): coalesces syncs, flushes on dirty overflow, flushes on close.
    image = folder / 'fast-coalesce.img'
    shutil.copyfile(base, image)
    r = subprocess.run(
        [str(TEST), str(image), '32', '1000'],
        capture_output=True, text=True, timeout=120,
        env=cache_env(
            image,
            MB_CACHE_MODE='fast',
            MB_CACHE_DIRTY_MB=1,
            MB_SYNC_INTERVAL=1000,
            MB_EXPECT_CACHED=1,
            MB_EXPECT_FAST_COALESCE=1,
            MB_CACHE_LOG=1,
        ),
    )
    check(
        r.returncode == 0 and 'bytes identical' in r.stdout and 'mode=fast' in r.stderr,
        f'fast mode coalesces fsync and flushes on dirty overflow + close: {r.stderr.strip()}',
    )

    # 1c2. HIGH-12 regression: MB_MODE_SAFE dirty-page rewrite flushes older dirty pages before bumping dirty_seq.
    image = folder / 'safe-rewrite-order.img'
    shutil.copyfile(base, image)
    r = subprocess.run(
        [str(TEST), str(image), '35', '500'],
        capture_output=True, text=True, timeout=120,
        env=cache_env(
            image,
            MB_CACHE_MODE='safe',
            MB_CACHE_DIRTY_MB=4,
            MB_SYNC_INTERVAL=1000,
            MB_EXPECT_CACHED=1,
            MB_TEST_SAFE_REWRITE_ORDER=1,
        ),
    )
    check(
        r.returncode == 0 and 'bytes identical' in r.stdout,
        f'MB_MODE_SAFE dirty-page rewrite ordering flushes A1+B2 before applying A3: {r.stderr.strip()}',
    )

    # 1c3. HIGH-13 regression: single large pwrite stays bounded by max_total RAM cap via in-loop trim().
    image = folder / 'ram-cap.img'
    shutil.copyfile(base, image)
    r = subprocess.run(
        [str(TEST), str(image), '36', '200'],
        capture_output=True, text=True, timeout=120,
        env=cache_env(
            image,
            MB_CACHE_MODE='safe',
            MB_CACHE_DIRTY_MB=1,
            MB_CACHE_CLEAN_MB=0,
            MB_SYNC_INTERVAL=1000,
            MB_TEST_RAM_CAP=1,
        ),
    )
    check(
        r.returncode == 0 and 'bytes identical' in r.stdout,
        f'mbcache enforces RAM cap (trim after write_back_full) during 20 MiB single write: {r.stderr.strip()}',
    )

    # 1d. Lock-free non-cached FD pass-through + async-signal-safe SIGUSR1 self-pipe during active flushes.
    image = folder / 'lockfree.img'
    shutil.copyfile(base, image)
    r = subprocess.run(
        [str(TEST), str(image), '33', '3000'],
        capture_output=True, text=True, timeout=120,
        env=cache_env(
            image,
            MB_CACHE_DIRTY_MB=1,
            MB_SYNC_INTERVAL=0.05,
            MB_TEST_LOCKFREE=1,
            MB_TEST_FCNTL_2ARG=1,
        ),
    )
    check(
        r.returncode == 0 and 'bytes identical' in r.stdout,
        f'lock-free non-cached FD & SIGUSR1 self-pipe never deadlock during active flushes: {r.stderr.strip()}',
    )

    # 1e. Invalid MB_SYNC_INTERVAL values are rejected safely with warning (no crash, default preserved).
    for bad_iv in ('invalid', '-5', 'NaN', '10abc'):
        image = folder / 'bad-iv.img'
        shutil.copyfile(base, image)
        r = subprocess.run(
            [str(TEST), str(image), '34', '200'],
            capture_output=True, text=True, timeout=120,
            env=cache_env(image, MB_SYNC_INTERVAL=bad_iv, MB_EXPECT_CACHED=1),
        )
        check(
            r.returncode == 0 and 'invalid MB_SYNC_INTERVAL' in r.stderr and 'bytes identical' in r.stdout,
            f'MB_SYNC_INTERVAL={bad_iv!r} rejected safely with warning: {r.stderr.strip()}',
        )

    # 1f. A file that is not the cached device passes straight through.
    other = folder / 'other.img'
    shutil.copyfile(base, other)
    r = subprocess.run(
        [str(TEST), str(other), '5', '2000'],
        capture_output=True, text=True, timeout=300,
        env=cache_env(folder / 'not-this-one.img', MB_EXPECT_CACHED=1),
    )
    check(r.returncode != 0 and 'cache not active' in r.stderr, 'files other than MB_CACHE_DEVICE are not cached')

    # 2. Raw node of an attached test image (+ exclusive O_EXLOCK check).
    for seed in (21, 22):
        image = folder / 'd.img'
        shutil.copyfile(base, image)
        attached = plistlib.loads(subprocess.check_output([
            '/usr/bin/hdiutil', 'attach', '-nomount', '-nobrowse',
            '-imagekey', 'diskimage-class=CRawDiskImage', '-plist', str(image),
        ]))
        device = [e['dev-entry'] for e in attached['system-entities']][0]
        try:
            assert device.startswith('/dev/disk') and device in subprocess.check_output(['/usr/bin/hdiutil', 'info'], text=True), 'attached test image'
            subprocess.run([guard_test, device], check=True, timeout=15)
            r = subprocess.run(
                [str(TEST), device, str(seed), '3000', str(image), str(folder / 'model.bin')],
                capture_output=True, text=True, timeout=300,
                env=cache_env(
                    device,
                    MB_CACHE_DIRTY_MB=1,
                    MB_CACHE_CLEAN_MB=1,
                    MB_CACHE_BIG_READ_KB=64,
                    MB_SYNC_INTERVAL=0.05,
                    MB_TEST_ATTACHED_IMAGE=1,
                    MB_TEST_EXLOCK=1,
                    MB_TEST_FCNTL_2ARG=1,
                    MB_CACHE_LOG=1,
                ),
            )
        finally:
            subprocess.run(['/usr/bin/hdiutil', 'detach', device], capture_output=True, timeout=60)
        raw = '/dev/r' + device[5:]
        check(r.returncode == 0 and f'cached via {raw}' in r.stderr, f'raw device {raw} is used with O_EXLOCK: {r.stderr.strip()[-300:]}')
        check(image.read_bytes() == (folder / 'model.bin').read_bytes(), f'attached image identical to the model after detach (seed {seed})')

    # 3. mb-guard, mb-foreground & ntfs-3g-nfs.sh unit/process tests (ALWAYS run, no private binaries required).
    guard_bin = find_bin('mb-guard')
    fg_bin = find_bin('mb-foreground')
    if fg_bin and guard_bin:
        def closed_pipe(cmd):
            rfd, wfd = os.pipe()
            q = subprocess.Popen(cmd + ['/bin/sh', '-c', 'sleep 0.3; echo lost; echo survived >&2'], stdout=wfd, stderr=subprocess.PIPE)
            os.close(wfd)
            os.close(rfd)
            q.wait(timeout=30)
            return q.returncode, q.stderr.read().decode()

        plain = closed_pipe([])
        launched = closed_pipe([str(fg_bin)])
        check(plain[0] == -13 and launched[0] == 0 and 'survived' in launched[1],
              f'SIGPIPE is ignored by mb-foreground (without: {plain[0]}, with: {launched[0]})')
        guarded = closed_pipe([str(guard_bin)])
        check(guarded[0] == 0 and 'survived' in guarded[1],
              f'SIGPIPE is ignored by mb-guard (exit {guarded[0]})')

        # --volume-uuid fails cleanly for missing disk.
        t0 = time.time()
        r = subprocess.run([str(guard_bin), '--volume-uuid', '/dev/disk999s9'], capture_output=True, text=True, timeout=30)
        check(r.returncode == 1 and not r.stdout.strip() and time.time() - t0 < 15,
              'mb-guard --volume-uuid fails cleanly for a missing disk')

        # Persistent per-device lock (dev-*.lock) blocks duplicate guard and is released only after exit.
        u_run = folder / 'guard-unit-run'
        u_run.mkdir()
        u_lock = u_run / 'guard.lock'
        u_log = u_run / 'guard.log'
        u_img = u_run / 'unit.img'
        u_img.write_bytes(b'\x00' * 4096)
        u_mnt = u_run / 'MountBridge-unit'
        u_mnt.mkdir()
        u_env = {
            'PATH': '/usr/bin:/bin',
            'MB_GUARD_SCOPE': str(u_run.resolve()) + '/',
            'MB_GUARD_LOCK': str(u_lock),
            'MB_GUARD_LOG': str(u_log),
            'MB_GUARD_RUN_DIR': str(u_run),
        }
        sleeper = u_run / 'stub-driver.sh'
        sleeper.write_text('#!/bin/sh\nexec /bin/sleep 30\n')
        sleeper.chmod(0o755)
        p1 = subprocess.Popen(
            [str(guard_bin), str(sleeper), str(u_img), str(u_mnt)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=u_env,
        )
        # Wait until dev-unit.img.lock appears and is locked.
        dev_lock = u_run / 'dev-unit.img.lock'
        locked = False
        for _ in range(50):
            if dev_lock.exists():
                fd_chk = os.open(str(dev_lock), os.O_RDONLY)
                try:
                    fcntl.flock(fd_chk, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    fcntl.flock(fd_chk, fcntl.LOCK_UN)
                except BlockingIOError:
                    locked = True
                finally:
                    os.close(fd_chk)
                if locked:
                    break
            time.sleep(0.05)
        check(locked, 'mb-guard holds persistent exclusive dev-*.lock while driver runs')

        # Second mb-guard for the same device must fail closed immediately!
        r2 = subprocess.run(
            [str(guard_bin), '/usr/bin/true', str(u_img), str(u_mnt)],
            capture_output=True, text=True, timeout=15, env=u_env,
        )
        check(r2.returncode != 0 and 'already locked' in r2.stderr,
              f'second mb-guard fails closed on busy dev-*.lock: {r2.stderr.strip()}')

        # SIGTERM terminates mb-guard promptly and releases dev-*.lock.
        t_term = time.time()
        p1.terminate()
        p1.wait(timeout=15)
        check(time.time() - t_term < 5.0, 'mb-guard stops promptly on SIGTERM')
        fd_chk = os.open(str(dev_lock), os.O_RDONLY)
        try:
            fcntl.flock(fd_chk, fcntl.LOCK_EX | fcntl.LOCK_NB)
            released = True
            fcntl.flock(fd_chk, fcntl.LOCK_UN)
        except BlockingIOError:
            released = False
        finally:
            os.close(fd_chk)
        check(released, 'dev-*.lock is released after mb-guard finishes')

        # Exact JSON "path" matching in cleanup_own_receipt(): superstring must NOT be deleted!
        super_receipt = u_run / 'mount-unit.img.json'
        super_receipt.write_text(json.dumps({
            'device': 'unit.img',
            'path': str(u_mnt.resolve()) + '-other',
            'source': '127.0.0.1:/MountBridge-unit-other',
        }))
        r3 = subprocess.run(
            [str(guard_bin), '/usr/bin/true', str(u_img), str(u_mnt)],
            capture_output=True, text=True, timeout=15, env=u_env,
        )
        check(r3.returncode == 0 and super_receipt.exists(),
              'cleanup_own_receipt does not delete receipt with superstring path')
        super_receipt.write_text(json.dumps({
            'device': 'unit.img',
            'path': str(u_mnt.resolve()),
            'source': '127.0.0.1:/MountBridge-unit',
        }))
        prior = super_receipt.read_bytes()
        failed_close = subprocess.run(
            [str(guard_bin), '/usr/bin/false', str(u_img), str(u_mnt)],
            capture_output=True, text=True, timeout=15, env=u_env,
        )
        check(failed_close.returncode != 0 and super_receipt.read_bytes() == prior,
              'unclean driver exit preserves the attachment receipt for a later drain check')
        r4 = subprocess.run(
            [str(guard_bin), '/usr/bin/true', str(u_img), str(u_mnt)],
            capture_output=True, text=True, timeout=15, env=u_env,
        )
        check(r4.returncode == 0 and not super_receipt.exists(),
              'cleanup_own_receipt removes receipt on exact JSON path match under dev-*.lock')

        # LOW-37 regression: mb-guard -o parser recognizes -oro and -o quiet,rdonly.
        for opt_args, label in (
            (['-oro'], '-oro'),
            (['-o', 'quiet,rdonly,noatime'], '-o quiet,rdonly,noatime'),
        ):
            before_len = len(u_log.read_text()) if u_log.exists() else 0
            r_ro = subprocess.run(
                [str(guard_bin), '/usr/bin/true', str(u_img), str(u_mnt), *opt_args],
                capture_output=True, text=True, timeout=15, env=u_env,
            )
            delta_log = u_log.read_text()[before_len:] if u_log.exists() else ''
            check(r_ro.returncode == 0 and 'read-only' in delta_log,
                  f'mb-guard recognizes {label} as read-only ({delta_log.strip().splitlines()[:1]})')

        # Fail-closed guard.lock test: hold guard.lock -> mb-guard refuses to launch driver.
        marker = u_run / 'driver-ran'
        hold_fd = os.open(str(u_lock), os.O_RDWR | os.O_CREAT, 0o644)
        fcntl.flock(hold_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            r5 = subprocess.run(
                [str(guard_bin), '/usr/bin/touch', str(marker), str(u_mnt)],
                capture_output=True, text=True, timeout=30, env=u_env,
            )
        finally:
            fcntl.flock(hold_fd, fcntl.LOCK_UN)
            os.close(hold_fd)
        check(r5.returncode != 0 and not marker.exists(),
              f'mb-guard fails closed and refuses to launch driver when guard.lock is held (rc={r5.returncode})')

        # Wrapper ntfs-3g-nfs.sh passes MB_CACHE_MODE=safe by default and fast only on opt-in.
        stub_dir = folder / 'stub-wrap'
        (stub_dir / 'bin').mkdir(parents=True)
        (stub_dir / 'lib').mkdir(parents=True)
        shutil.copy2(ROOT / 'Sources/NTFSCache/ntfs-3g-nfs.sh', stub_dir / 'bin/ntfs-3g-nfs')
        (stub_dir / 'bin/ntfs-3g-nfs').chmod(0o755)
        shutil.copy2(fg_bin, stub_dir / 'bin/mb-foreground')
        (stub_dir / 'bin/ntfs-3g-nfs.bin').write_text('#!/bin/sh\necho "MODE=$MB_CACHE_MODE ARGS=$*"\n')
        (stub_dir / 'bin/ntfs-3g-nfs.bin').chmod(0o755)
        rw_def = subprocess.run(
            [str(stub_dir / 'bin/ntfs-3g-nfs'), '/tmp/x.img', '/tmp/m', '-o', 'quiet'],
            capture_output=True, text=True, env={'PATH': '/usr/bin:/bin'},
        )
        check(rw_def.returncode == 0 and 'MODE=safe ' in rw_def.stdout and 'noattrcache' in rw_def.stdout,
              f'ntfs-3g-nfs.sh defaults to MB_CACHE_MODE=safe and adds noattrcache: {rw_def.stdout.strip()}')
        rw_fast = subprocess.run(
            [str(stub_dir / 'bin/ntfs-3g-nfs'), '/tmp/x.img', '/tmp/m', '-o', 'quiet'],
            capture_output=True, text=True, env={'PATH': '/usr/bin:/bin', 'MB_CACHE_MODE': 'fast'},
        )
        check(rw_fast.returncode == 0 and 'MODE=fast ' in rw_fast.stdout,
              f'ntfs-3g-nfs.sh passes MB_CACHE_MODE=fast on explicit opt-in: {rw_fast.stdout.strip()}')

    # 4. Live NTFS-3G & mb-guard integration tests (only if private payload binaries are present).
    payload = Path(args.payload) if args.payload else None
    sys_go_nfsv4 = Path('/Library/Application Support/fuse-t/bin/go-nfsv4')
    live_ready = False
    if payload:
        wrapper = payload / 'bin/ntfs-3g-nfs'
        real = payload / 'bin/ntfs-3g-nfs.bin'
        guard = payload / 'bin/mb-guard'
        nfs = (payload / 'bin/go-nfsv4') if (payload / 'bin/go-nfsv4').is_file() else (sys_go_nfsv4 if sys_go_nfsv4.is_file() else None)
        live_ready = wrapper.is_file() and real.is_file() and guard.is_file() and nfs is not None
        if not live_ready:
            print('SKIP: live NTFS-3G & mb-guard mount tests (private ntfs-3g-nfs.bin / go-nfsv4 not present in payload)', flush=True)

    if live_ready:
        image = folder / 'ntfs.img'
        with image.open('wb') as f:
            f.truncate(512 * 1024 * 1024)
        subprocess.run([str(Path(args.tools) / 'mkntfs'), '-F', '-Q', '-L', 'CacheTest', str(image)], check=True, capture_output=True, timeout=60)
        mount = folder / 'mnt'
        mount.mkdir()
        options = f'backend=nfs,location=127.0.0.1,quiet,no_detach,norecover,windows_names,noatime,nodev,nosuid,uid={os.getuid()},gid=20'

        def mounted():
            return f' on {mount} ' in subprocess.check_output(['/sbin/mount'], text=True)

        def plain_start(binary, extra=''):
            log = (folder / 'ntfs.log').open('a')
            cmd = list(binary) if isinstance(binary, tuple) else [str(binary)]
            p = subprocess.Popen(
                cmd + [str(image), str(mount), '-o', options + extra],
                stdout=log, stderr=log,
                env={
                    'PATH': '/usr/bin:/bin',
                    'FUSE_NFSSRV_PATH': str(nfs),
                    'MB_CACHE_LOG': '1',
                    'MB_GUARD_SCOPE': str(folder.resolve()) + '/',
                    'MB_GUARD_LOCK': str(folder / 'guard.lock'),
                    'MB_GUARD_LOG': str(folder / 'guard.log'),
                },
            )
            for _ in range(150):
                if mounted():
                    return p
                time.sleep(0.1)
            p.terminate()
            raise SystemExit('NTFS-3G test mount failed: ' + (folder / 'ntfs.log').read_text()[-2000:])

        def start(binary, extra=''):
            if binary == wrapper:
                binary = ('/usr/sbin/taskpolicy', '-b', str(binary))
            return plain_start(binary, extra)

        def stop(p):
            subprocess.run(['/sbin/umount', str(mount)], check=True, timeout=60)
            p.wait(timeout=60)

        p = start(wrapper)
        servers = subprocess.run(['/bin/ps', '-axo', 'command='], capture_output=True, text=True).stdout.splitlines()
        check(any('go-nfsv4' in s and '--attrcache=false' in s and str(mount) in s for s in servers), 'the wrapper turns off the go-nfsv4 attribute cache')
        table = subprocess.run(['/bin/ps', '-axo', 'pri=,command='], capture_output=True, text=True).stdout.splitlines()
        drivers = [l.split(None, 1) for l in table if str(mount) in l and ('ntfs-3g-nfs.bin' in l or 'go-nfsv4' in l)]
        check(len(drivers) == 3 and all(int(d[0]) > 4 for d in drivers),
              f'guard, driver and go-nfsv4 leave the background band of the service: {[(d[0], d[1][:60]) for d in drivers]}')

        def probe(tag, n=150):
            sub = mount / tag
            sub.mkdir()
            t = time.time()
            for i in range(n):
                q = sub / f'f{i}.part'
                with q.open('wb') as f:
                    f.write(b'x' * 2000)
                    f.flush()
                    os.fsync(f.fileno())
                q.rename(sub / f'f{i}')
                os.utime(sub / f'f{i}', ns=(10**18, 10**18))
            return (time.time() - t) / n

        first = probe('probe-first')
        for j in range(1000):
            d = mount / 'many' / f'd{j}'
            d.mkdir(parents=True)
            for i in range(3):
                (d / f'f{i}').write_bytes(b'y' * 100)
        later = probe('probe-later')
        check(later < first * 3 + 0.005, f'operations stay fast after 1000 folders ({first*1000:.1f} ms -> {later*1000:.1f} ms per file)')

        scratch = {'many', 'probe-first', 'probe-later'}
        expected = {}
        for i in range(300):
            sub = mount / f'd{i%12}'
            sub.mkdir(exist_ok=True)
            data = os.urandom([100, 3000, 20000, 70000][i % 4])
            (sub / f'f{i}.bin').write_bytes(data)
            expected[f'd{i%12}/f{i}.bin'] = hashlib.sha256(data).hexdigest()
        big = os.urandom(40 * 1024 * 1024)
        (mount / 'big.bin').write_bytes(big)
        with (mount / 'big.bin').open('r+b') as f:
            f.seek(5 * 1024 * 1024 + 123)
            f.write(b'X' * 7777)
        big = big[:5 * 1024 * 1024 + 123] + b'X' * 7777 + big[5 * 1024 * 1024 + 123 + 7777:]
        expected['big.bin'] = hashlib.sha256(big).hexdigest()
        (mount / 'd1/f1.bin').rename(mount / 'd2/moved.bin')
        expected['d2/moved.bin'] = expected.pop('d1/f1.bin')
        (mount / 'd3/f3.bin').unlink()
        expected.pop('d3/f3.bin')
        stop(p)
        log_text = (folder / 'ntfs.log').read_text()
        check(f'cached via {image}' in log_text and 'closed; written' in log_text, 'writable mount ran with the cache and wrote everything back on unmount')
        p = start(real, ',ro')
        found = {
            str(q.relative_to(mount)): hashlib.sha256(q.read_bytes()).hexdigest()
            for q in mount.rglob('*')
            if q.is_file() and not q.name.startswith('.') and q.relative_to(mount).parts[0] not in scratch
        }
        stop(p)
        check(found == expected, f'NTFS-3G without the cache reads back all {len(expected)} files exactly')
        r = subprocess.run([str(Path(args.tools) / 'ntfs-preflight'), str(image)], capture_output=True, text=True, timeout=60, env={'PATH': '/usr/bin:/bin'})
        check(r.returncode == 0 and 'clean NTFS' in r.stdout, 'volume is clean after the cached session: ' + r.stdout.strip()[-200:])
        p = start(wrapper, ',ro')
        stop(p)
        check('cached via' not in (folder / 'ntfs.log').read_text().split('closed; written')[-1], 'read-only mounts run NTFS-3G without the cache')

        # Live mb-guard crash-recovery scenarios.
        home = folder.resolve()
        glog = home / 'guard.log'
        genv = {
            'PATH': '/usr/bin:/bin',
            'FUSE_NFSSRV_PATH': str(nfs),
            'MB_GUARD_SCOPE': str(home) + '/',
            'MB_GUARD_LOCK': str(home / 'guard.lock'),
            'MB_GUARD_LOG': str(glog),
        }

        def fresh_image(name):
            img = home / name
            with img.open('wb') as f:
                f.truncate(256 * 1024 * 1024)
            subprocess.run([str(Path(args.tools) / 'mkntfs'), '-F', '-Q', '-L', 'GuardTest', str(img)], check=True, capture_output=True, timeout=60)
            return img

        def mounts():
            return subprocess.run(['/sbin/mount'], capture_output=True, text=True, timeout=20).stdout

        def is_mounted(m):
            return f' on {m} (nfs' in mounts()

        def wait(condition, timeout=40):
            end = time.time() + timeout
            while time.time() < end:
                if condition():
                    return True
                time.sleep(0.2)
            return condition()

        def answers(m, timeout=30):
            try:
                subprocess.run(['/bin/ls', str(m)], capture_output=True, timeout=timeout)
                return True
            except subprocess.TimeoutExpired:
                return False

        def read_file(path, timeout=30):
            try:
                r = subprocess.run(['/bin/cat', str(path)], capture_output=True, timeout=timeout)
                return r.stdout if r.returncode == 0 else None
            except subprocess.TimeoutExpired:
                return None

        def processes(m, name):
            found_pids = []
            for row in subprocess.run(['/bin/ps', '-axo', 'pid=,command='], capture_output=True, text=True, timeout=20).stdout.splitlines():
                pid_s, command = row.strip().split(None, 1)
                if name == 'go-nfsv4':
                    if (command.startswith(str(nfs) + ' ') or command.startswith(str(payload / 'bin/go-nfsv4') + ' ')) and (command.endswith(' ' + str(m)) or f' {m} ' in command):
                        found_pids.append(int(pid_s))
                elif command.startswith(str(payload / 'bin' / name) + ' ') and f' {m} -o ' in command:
                    found_pids.append(int(pid_s))
            return found_pids

        def log_since(mark):
            return glog.read_text()[mark:] if glog.exists() else ''

        def log_mark():
            return len(glog.read_text()) if glog.exists() else 0

        def gstart(name, img, extra='', binary=None, env_extra=None):
            m = home / name
            m.mkdir(exist_ok=True)
            cmd = ['/usr/sbin/taskpolicy', '-b', str(binary or wrapper)]
            env = dict(genv)
            if env_extra:
                env.update(env_extra)
            g = subprocess.Popen(cmd + [str(img), str(m), '-o', options + extra], stdout=(home / 'ntfs.log').open('a'), stderr=subprocess.STDOUT, env=env)
            if not wait(lambda: is_mounted(m)):
                g.kill()
                raise SystemExit('guard test mount failed: ' + (home / 'ntfs.log').read_text()[-2000:])
            return g, m

        def kill_server(m):
            pids = processes(m, 'go-nfsv4')
            os.kill(pids[0], 9)
            return pids[0]

        def write_synced(path, data):
            with path.open('wb') as f:
                f.write(data)
                f.flush()
                os.fsync(f.fileno())

        def finish(g, m):
            if is_mounted(m):
                subprocess.run(['/sbin/umount', str(m)], capture_output=True, timeout=60)
            try:
                return g.wait(timeout=60)
            except subprocess.TimeoutExpired:
                g.kill()
                return None

        try:
            # a. NFS server dies in default safe mode: blocked programs get answer, volume comes back.
            image = fresh_image('guard-a.img')
            mark = log_mark()
            g, mount = gstart('MountBridge-ga', image)
            write_synced(mount / 'kept.txt', b'kept across the restart')
            old = kill_server(mount)
            t = time.time()
            check(answers(mount), 'a program reading the volume gets an answer after go-nfsv4 was killed')
            check(wait(lambda: is_mounted(mount) and read_file(mount / 'kept.txt') == b'kept across the restart') and old not in processes(mount, 'go-nfsv4'),
                  f'mb-guard mounts the volume again with its files ({time.time()-t:.1f} s)')
            check('RECOVERY' in log_since(mark) and 'started again' in log_since(mark), 'the recovery is logged')

            # b. Driver dies in safe mode.
            os.kill(processes(mount, 'ntfs-3g-nfs.bin')[0], 9)
            check(answers(mount), 'a program reading the volume gets an answer after the driver was killed')
            check(wait(lambda: is_mounted(mount) and read_file(mount / 'kept.txt') == b'kept across the restart') and g.poll() is None,
                  'after a killed driver the volume is back with its files')

            # c. Normal unmount is final.
            mark = log_mark()
            subprocess.run(['/sbin/umount', str(mount)], check=True, timeout=60)
            check(g.wait(timeout=60) == 0 and not is_mounted(mount) and 'started again' not in log_since(mark),
                  'a normal unmount ends the guard with exit 0 and no restart')

            # d. Write-back fast mode crash refuses blind RW auto-restart!
            mark = log_mark()
            g, mount = gstart('MountBridge-gfast', image, env_extra={'MB_CACHE_MODE': 'fast'})
            kill_server(mount)
            check(answers(mount) and g.wait(timeout=60) != 0 and not is_mounted(mount) and 'refusing blind RW auto-restart' in log_since(mark),
                  'write-back fast mode crash removes dead mount and refuses blind RW auto-restart')

            # e. SIGTERM is final.
            mark = log_mark()
            g, mount = gstart('MountBridge-gd', image)
            g.terminate()
            check(g.wait(timeout=60) is not None and wait(lambda: not is_mounted(mount), 10) and 'started again' not in log_since(mark),
                  'SIGTERM stops driver and guard without a restart')

            # f. The server stays alive but a different inode replaces the original backing file.
            mark = log_mark()
            g, mount = gstart('MountBridge-ge', image)
            detached = home / 'detached.img'
            image.rename(detached)
            image.write_bytes(b'replacement')
            code = g.wait(timeout=60)
            check(not is_mounted(mount) and 'started again' not in log_since(mark)
                  and image.read_bytes() == b'replacement',
                  f'removed attachment retires without reopening a replacement (guard exit {code})')
            detached.replace(image)

            # g. Restart limit: 3 restarts then give up.
            mark = log_mark()
            g, mount = gstart('MountBridge-gf', image)
            for _ in range(4):
                if not wait(lambda: is_mounted(mount) and processes(mount, 'go-nfsv4'), 40):
                    break
                time.sleep(1)
                kill_server(mount)
                answers(mount)
            code = finish(g, mount) if g.poll() is None else g.returncode
            check(code not in (None, 0) and not is_mounted(mount) and 'giving up' in log_since(mark) and log_since(mark).count('started again') == 3,
                  f'after 3 restarts in 15 minutes the guard gives up and leaves nothing mounted (exit {code})')

            # h. Unplugged image: no restart.
            image_g = fresh_image('guard-g.img')
            mark = log_mark()
            g, mount = gstart('MountBridge-gg', image_g)
            image_g.rename(home / 'guard-g.unplugged')
            kill_server(mount)
            check(answers(mount) and g.wait(timeout=60) != 0 and not is_mounted(mount) and 'no longer attached' in log_since(mark),
                  'an unplugged volume is unmounted and not mounted again')

            # i. Read-only mounts come back too.
            mark = log_mark()
            g, mount = gstart('MountBridge-gh', image, ',ro')
            kill_server(mount)
            check(answers(mount) and wait(lambda: is_mounted(mount) and read_file(mount / 'kept.txt') == b'kept across the restart') and 'read-only' in log_since(mark) and 'started again' in log_since(mark),
                  'a read-only volume is mounted again after its server died')
            finish(g, mount)

            # j. Dead mount left by someone else is swept.
            orphan = home / 'MountBridge-gi'
            orphan.mkdir()
            image_i = fresh_image('guard-i.img')
            q = subprocess.Popen([str(real), str(image_i), str(orphan), '-o', options], stdout=(home / 'ntfs.log').open('a'), stderr=subprocess.STDOUT, env=genv)
            check(wait(lambda: is_mounted(orphan)), 'an unguarded test mount for the orphan case')
            os.kill(processes(orphan, 'go-nfsv4')[0], 9)
            os.kill(q.pid, 9)
            q.wait(timeout=30)
            check(is_mounted(orphan), 'the unguarded mount is left dead')
            mark = log_mark()
            g, mount = gstart('MountBridge-gj', image)
            check(not is_mounted(orphan) and answers(orphan) and 'dead mount without a server found' in log_since(mark),
                  'mb-guard removes a dead MountBridge mount before starting a new one')
            finish(g, mount)

            # k. Stop request and dying server at the same moment.
            mark = log_mark()
            g, mount = gstart('MountBridge-gk', image)
            kill_server(mount)
            g.terminate()
            code = g.wait(timeout=120) if wait(lambda: g.poll() is not None, 110) else None
            time.sleep(2)
            check(code is not None and not is_mounted(mount) and answers(mount) and 'started again' not in log_since(mark),
                  f'a stop request that meets a dying server is never followed by a new mount (guard exit {code})')
        finally:
            subprocess.run([str(guard), '/usr/bin/true', str(home / 'none.img'), str(home / 'none')], env=genv, capture_output=True, timeout=120)
            for row in mounts().splitlines():
                if f' on {home}/' in row:
                    target = row.split(' on ', 1)[1].rsplit(' (', 1)[0]
                    subprocess.run(['/sbin/umount', target], capture_output=True, timeout=60)
            for name in ('ntfs-3g-nfs.bin', 'go-nfsv4'):
                for row in subprocess.run(['/bin/ps', '-axo', 'pid=,command='], capture_output=True, text=True).stdout.splitlines():
                    if str(home) + '/' in row and f'/{name} ' in row:
                        os.kill(int(row.split()[0]), 9)

print(f'{passed} cache checks passed')
