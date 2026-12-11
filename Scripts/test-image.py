#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Integration test restricted to its own disposable HFS+ image."""
import pathlib,platform,time
import plistlib
import re
import subprocess
import sys
import tempfile
import uuid

ROOT=pathlib.Path(__file__).resolve().parents[1]
subprocess.run(['/usr/bin/swiftc','-warnings-as-errors','-parse-as-library','-target',f'{platform.machine()}-apple-macosx14.0',
                str(ROOT/'Sources/Localization.swift'),str(ROOT/'Sources/Core.swift'),str(ROOT/'Sources/Ejection.swift'),str(ROOT/'Sources/NTFS.swift'),
                str(ROOT/'Tests/ImageEjectionTests.swift'),'-framework','Security','-framework','ServiceManagement','-o',str(ROOT/'.build/ImageEjectionTests')],check=True)
device=None
blocker=None
test=None
with tempfile.TemporaryDirectory(prefix='mountbridge-integration-') as folder:
    image=pathlib.Path(folder)/'fixture.dmg'
    name='MountBridge-Test-'+uuid.uuid4().hex[:8]
    try:
        subprocess.run(['/usr/bin/hdiutil','create','-size','32m','-fs','HFS+','-volname',name,str(image)],check=True,capture_output=True)
        attached=plistlib.loads(subprocess.check_output(['/usr/bin/hdiutil','attach','-nobrowse','-plist',str(image)]))
        entities=attached['system-entities']
        device=next(e['dev-entry'] for e in entities if re.fullmatch(r'/dev/disk[0-9]+', e['dev-entry']))
        mount=next(e['mount-point'] for e in entities if 'mount-point' in e)
        assert mount == '/Volumes/'+name
        expected=b'MountBridge disposable integration fixture\n'
        (pathlib.Path(mount)/'fixture.txt').write_bytes(expected)
        # An independent process with its cwd on the volume reproduces a dissent.
        blocker=subprocess.Popen([sys.executable,'-c',"import sys;print('READY',flush=True);sys.stdin.read()"],cwd=mount,stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
        assert blocker.stdout.readline().strip() == 'READY'
        test=subprocess.Popen([str(ROOT/'.build/ImageEjectionTests'),device.removeprefix('/dev/'),mount],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
        for line in test.stdout:
            print(line,end='',flush=True)
            if line.startswith('BLOCKED:') and blocker.poll() is None:
                blocker.stdin.close()
                blocker.wait(timeout=5)
        assert test.wait(timeout=5) == 0
        device=None
        # Reattach the same image to verify contents survived the ordinary eject.
        attached=plistlib.loads(subprocess.check_output(['/usr/bin/hdiutil','attach','-readonly','-nobrowse','-plist',str(image)]))
        device=next(e['dev-entry'] for e in attached['system-entities'] if re.fullmatch(r'/dev/disk[0-9]+', e['dev-entry']))
        mount=next(e['mount-point'] for e in attached['system-entities'] if 'mount-point' in e)
        assert (pathlib.Path(mount)/'fixture.txt').read_bytes() == expected
        print('PASS: fixture contents unchanged after eject and read-only reattach')
        time.sleep(0.5)
    finally:
        if blocker is not None and blocker.poll() is None:
            blocker.stdin.close()
            blocker.wait(timeout=5)
        if test is not None and test.poll() is None:
            test.terminate()
            test.wait(timeout=5)
        if device is not None:
            subprocess.run(['/usr/bin/hdiutil','detach',device],check=True,capture_output=True)
