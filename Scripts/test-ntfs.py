#!/usr/bin/env python3
"""Real NTFS I/O test on a newly created image, never on a physical disk."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

parser=argparse.ArgumentParser()
parser.add_argument('--mkntfs',required=True)
parser.add_argument('--backend',choices=['nfs','fskit'],default='nfs')
parser.add_argument('--payload',default='/Library/PrivilegedHelperTools/local.mountbridge')
args=parser.parse_args()
ROOT=Path(__file__).resolve().parents[1]
payload=Path(args.payload).resolve()
driver=str(payload/'bin'/('ntfs-3g-nfs' if args.backend=='nfs' else 'ntfs-3g'))
probe=str(payload/'bin/ntfs-preflight')
results=[]
def check(value,description):
    assert value,description
    results.append(description)
    print('PASS: '+description,flush=True)

def mounted_source(mount):
    # Read the kernel mount table. Test only the entry for this temporary image.
    table = subprocess.check_output(['/sbin/mount'], timeout=10)
    marker = b' on ' + os.fsencode(mount) + b' (nfs'
    sources = [line.partition(marker)[0] for line in table.splitlines() if marker in line]
    assert len(sources) == 1, 'Expected exactly one NFS mount for the test image'
    expected = rb'</private/tmp/mbnfs\.[a-zA-Z0-9]{12}/nfs>:/' + re.escape(os.fsencode(mount.name)) + b'/MountBridgeTest'
    assert re.fullmatch(expected, sources[0]), f'Unexpected local NFS source {sources[0]!r}'
    return sources[0]


def verify_protocol(folder, image):
    tools = ROOT / '.build/ntfs-tools'
    engine = ROOT / 'Sources/FSKitNTFS'
    server = ROOT / 'Sources/LocalNFS'
    inc = tools / 'include'
    binary = folder / 'wire-test'
    cc = ['/usr/bin/clang', '-O2', '-Wall', '-Wextra', '-Werror',
          '-D_FILE_OFFSET_BITS=64', '-DHAVE_CONFIG_H',
          '-I', inc, '-I', inc / 'ntfs-3g', '-I', engine, '-I', server]
    libs = [engine / 'FSKitBlockIO.c', tools / 'lib/libntfs-3g.a', '-framework', 'CoreFoundation']
    sample = folder / 'wire.img'
    for label, sources in (
        ('NFS credentials, stale handles, replay and error replies',
         [ROOT / 'Tests/LocalNFSProtocolTests.c', server / 'Protocol.c', engine / 'NTFS3GVolumeEngine.c']),
        ('rename rollback and recovery after nine injected failure scenarios',
         [ROOT / 'Tests/NTFSRenameTests.c']),
    ):
        subprocess.run([*cc, *sources, *libs, '-o', binary], check=True)
        shutil.copyfile(image, sample)
        subprocess.run([binary, sample], check=True, timeout=30)
        check(subprocess.run([probe, '--check-only', sample], capture_output=True, timeout=15).returncode == 0, label)
        sample.unlink()

    for condition in ('dirty', 'hiber'):
        shutil.copyfile(image, sample)
        subprocess.run([tools / 'bin/ntfs-fixture', condition, sample], check=True, timeout=30)
        before = hashlib.sha256(sample.read_bytes()).digest()
        proc = subprocess.run([payload / 'bin/mb-nfs', sample, folder / 'mount', '-o',
                               'uid=' + str(os.getuid())], timeout=15, capture_output=True)
        check(proc.returncode != 0 and b'NTFS open:' in proc.stderr and
              hashlib.sha256(sample.read_bytes()).digest() == before,
              condition + ' volume refused before any writes')
        sample.unlink()


def exercise_open_server(mount):
    import concurrent.futures
    import unicodedata

    def normalized(names):
        return {unicodedata.normalize('NFC', name) for name in names if not name.startswith('._')}

    folder = mount / 'Каталог'
    folder.mkdir()
    names = ['item-%04d-月-ä.txt' % i for i in range(360)]

    def write_one(name):
        path = folder / name
        data = name.encode('utf-8')
        with path.open('xb') as fp:
            fp.write(data)
        assert path.read_bytes() == data

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(write_one, names))
    check(normalized(os.listdir(folder)) == set(names), 'parallel clients and paginated Unicode directory')
    src, dst = folder / names[0], folder / names[1]
    data = src.read_bytes()
    os.replace(src, dst)
    check(dst.read_bytes() == data and not src.exists(), 'replace existing file')
    with dst.open('r+b') as fp:
        fp.truncate(5)
        fp.seek(100000)
        fp.write(b'end')
        fp.flush()
        os.fsync(fp.fileno())
    check(dst.read_bytes() == data[:5] + bytes(99995) + b'end', 'truncate and sparse extension with zero fill')
    linked = folder / 'linked'
    os.link(dst, linked)
    check(linked.read_bytes() == dst.read_bytes(), 'hard link')
    linked.unlink()
    link = folder / 'relative-link'
    os.symlink(names[1], link)
    check(link.is_symlink() and link.read_bytes() == dst.read_bytes(), 'relative symbolic link')
    link.unlink()
    aliases = ('NUL.txt', 'con .log', 'com¹.txt', 'LPT²', 'CoM³.bin')
    for reserved in aliases:
        try:
            (folder / reserved).write_bytes(b'invalid')
        except OSError:
            pass
        else:
            raise AssertionError('Reserved Windows name unexpectedly writable: ' + reserved)
    check(not normalized(os.listdir(folder)).intersection(aliases),
          'Windows device aliases refused, including superscript digits')
    draft = folder / 'COM10.txt'
    draft.write_bytes(b'changed')
    renamed = folder / 'com10.TXT'
    draft.rename(renamed)
    check(renamed.name in normalized(os.listdir(folder)) and renamed.read_bytes() == b'changed',
          'case-only rename preserves content and exact directory spelling')
    renamed.unlink()
    check(os.statvfs(mount).f_bavail > 0, 'volume reports available capacity')
    for name in names[1:]:
        (folder / name).unlink()
    folder.rmdir()
    check(not folder.exists(), 'bulk cleanup')

    # Exhaust only the small disposable NTFS image. Existing data is checked
    # again against its SHA-256 after unmount and read-only reattachment.
    import errno
    fill = mount / 'capacity.bin'
    try:
        with fill.open('wb', buffering=0) as out:
            chunk = b'x' * (1024 * 1024)
            for _ in range(66):
                out.write(chunk)
                os.fsync(out.fileno())
        raise AssertionError('volume capacity was not enforced')
    except OSError as exc:
        check(exc.errno == errno.ENOSPC, 'full image reports ENOSPC')
    fill.unlink()
    fill.write_bytes(b'after deletion')
    check(fill.read_bytes() == b'after deletion', 'writing resumes after reclaiming space')
    fill.unlink()


with tempfile.TemporaryDirectory(prefix='mountbridge-ntfs-',dir=ROOT/'.build') as directory:
    folder=Path(directory)
    image=folder/'fixture.img'
    with image.open('wb') as f:f.truncate(64*1024*1024)
    subprocess.run([args.mkntfs,'-F','-Q','-L','MountBridgeTest',str(image)],check=True,capture_output=True,timeout=30)
    mount=folder/'mount' if args.backend=='nfs' else Path('/Volumes/MountBridge-Test-'+uuid.uuid4().hex)
    if args.backend=='nfs':mount.mkdir()
    if args.backend == 'nfs' and (payload / 'bin/mb-nfs').exists():
        verify_protocol(folder, image)
    process=None
    def attach(read_only=False):
        global process
        log=(folder/'driver.log').open('w')
        transport='backend=nfs,location=127.0.0.1' if args.backend=='nfs' else 'backend=fskit'
        options=transport+',quiet,no_detach,norecover,windows_names,noatime,nodev,nosuid,uid='+str(os.getuid())+',gid='+str(os.getgid())
        if read_only:options+=',ro'
        environment=dict(os.environ)
        if args.backend=='nfs':
            environment.update(MB_GUARD_SCOPE=str(folder.resolve())+'/', MB_GUARD_RUN_DIR=str(folder),
                               MB_GUARD_LOG=str(folder/'guard.log'))
        process=subprocess.Popen([driver,str(image),str(mount),'-o',options],stdout=log,stderr=log,env=environment)
        log.close()
        for _ in range(100):
            if os.path.ismount(mount):return
            if process.poll() is not None:break
            time.sleep(.2)
        raise RuntimeError('NTFS mount was not confirmed ('+args.backend+').\n'+(folder/'driver.log').read_text())
    def detach():
        if os.path.ismount(mount):
            subprocess.run(['/sbin/umount',str(mount)],check=True,capture_output=True,timeout=40)
        if process is not None:
            try:process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                if os.path.ismount(mount):raise
                process.terminate()
                process.wait(timeout=30)
    try:
        attach()
        check(os.path.ismount(mount),'NTFS volume really mounted')
        local_source = mounted_source(mount) if args.backend == 'nfs' and (payload/'bin/mb-nfs').exists() else None
        if local_source is not None:
            nfs_info = subprocess.check_output(['/usr/bin/nfsstat', '-m', str(mount)], text=True, timeout=10)
            check('timeo=30' in nfs_info and 'retrans=10' in nfs_info and 'deadtimeout=0' in nfs_info
                  and 'readahead=4' in nfs_info and 'sec=sys' in nfs_info,
                  'local NFS mount applies resilient timeout/retry/readahead/sec=sys options')
        data=os.urandom(4*1024*1024+37)
        target=mount/'MountBridge.bin'
        with target.open('wb') as f:f.write(data);f.flush();os.fsync(f.fileno())
        digest=hashlib.sha256(data).hexdigest()
        check(hashlib.sha256(target.read_bytes()).hexdigest()==digest,'4 MiB write, fsync and byte-for-byte read')
        renamed=mount/'Renamed.bin';target.rename(renamed)
        subdirectory=mount/'Folder';subdirectory.mkdir()
        textfile=subdirectory/'Unicode-\u0442\u0435\u0441\u0442.txt'
        textfile.write_text('MountBridge NTFS test',encoding='utf-8')
        check(textfile.read_text(encoding='utf-8')=='MountBridge NTFS test','Unicode file name and nested directory')
        textfile.unlink();subdirectory.rmdir()
        check(not textfile.exists() and renamed.exists(),'rename and delete')
        if args.backend == 'nfs' and (payload/'bin/mb-nfs').exists():
            exercise_open_server(mount)
        detach()
        result=subprocess.run([probe,str(image)],capture_output=True,text=True,timeout=15)
        check(result.returncode==0,'clean NTFS metadata after ordinary unmount')
        attach(True)
        if local_source is not None:
            check(mounted_source(mount) != local_source,
                  'local NFS mount preserves the volume label and renews the session token on remount')
        check(hashlib.sha256(renamed.read_bytes()).hexdigest()==digest,'data survives read-only remount')
        refused=False
        try:
            with (mount/'must-not-write.txt').open('wb') as f:f.write(b'x')
        except OSError:refused=True
        check(refused,'read-only mount rejects writes')
        detach()
        check(not os.path.ismount(mount),'final unmount confirmed')
        if args.backend == 'nfs':
            # Keep the real NFS server alive while the original image disappears.
            # A different inode at the same path represents a recycled BSD name.
            attach()
            original = folder / 'disconnected.img'
            with subprocess.Popen([sys.executable, '-c', 'import sys; sys.stdin.read()'],
                                  cwd=mount, stdin=subprocess.PIPE) as blocker:
                try:
                    image.rename(original)
                    image.write_bytes(b'replacement')
                    deadline = time.monotonic() + 25
                    while time.monotonic() < deadline and process.poll() is None:
                        if 'old mount remains busy' in (folder/'guard.log').read_text():
                            break
                        time.sleep(0.25)
                    check('old mount remains busy' in (folder/'guard.log').read_text()
                          and os.path.ismount(mount) and blocker.poll() is None,
                          'guard leaves a busy mount and its client alone')
                finally:
                    blocker.stdin.close()
                    blocker.wait(timeout=10)
            try:
                process.wait(timeout=40)
                check(not os.path.ismount(mount), 'guard retires stale NFS mount despite a live server')
                check('original IOMedia detached' in (folder/'guard.log').read_text(), 'guard recorded attachment loss')
                check(image.read_bytes() == b'replacement', 'replacement device was untouched')
            finally:
                detach()
                original.replace(image)
            attach(True)
            check(hashlib.sha256(renamed.read_bytes()).hexdigest() == digest, 'original volume can reconnect with intact data')
            detach()
        (ROOT/'.build/ntfs-test-report.json').write_text(json.dumps({'passed':True,'backend':args.backend,'checks':results,'sha256':digest},indent=2)+'\n')
    finally:
        detach()
