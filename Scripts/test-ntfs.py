#!/usr/bin/env python3
"""Real NTFS I/O test on a newly created image, never on a physical disk."""
import argparse
import hashlib
import json
import os
from pathlib import Path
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

with tempfile.TemporaryDirectory(prefix='mountbridge-ntfs-',dir=ROOT/'.build') as directory:
    folder=Path(directory)
    image=folder/'fixture.img'
    with image.open('wb') as f:f.truncate(64*1024*1024)
    subprocess.run([args.mkntfs,'-F','-Q','-L','MountBridgeTest',str(image)],check=True,capture_output=True,timeout=30)
    mount=folder/'mount' if args.backend=='nfs' else Path('/Volumes/MountBridge-Test-'+uuid.uuid4().hex)
    if args.backend=='nfs':mount.mkdir()
    process=None
    def attach(read_only=False):
        global process
        log=(folder/'driver.log').open('w')
        transport='backend=nfs,location=127.0.0.1' if args.backend=='nfs' else 'backend=fskit'
        options=transport+',quiet,no_detach,norecover,windows_names,noatime,nodev,nosuid,uid='+str(os.getuid())+',gid='+str(os.getgid())
        if read_only:options+=',ro'
        environment=dict(os.environ)
        if args.backend=='nfs':
            environment.update(FUSE_NFSSRV_PATH=str(payload/'bin/go-nfsv4'),
                               MB_GUARD_SCOPE=str(folder.resolve())+'/', MB_GUARD_RUN_DIR=str(folder),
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
        detach()
        result=subprocess.run([probe,str(image)],capture_output=True,text=True,timeout=15)
        check(result.returncode==0,'clean NTFS metadata after ordinary unmount')
        attach(True)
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
