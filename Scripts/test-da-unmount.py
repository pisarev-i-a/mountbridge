#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Ordinary Disk Arbitration unmount on a disposable HFS+ image only."""
import json,os,pathlib,platform,plistlib,re,subprocess,tempfile,time
root=pathlib.Path(__file__).resolve().parents[1]
subprocess.run(['/usr/bin/swiftc','-warnings-as-errors','-parse-as-library','-target',f'{platform.machine()}-apple-macosx14.0',
                str(root/'Sources/Localization.swift'),str(root/'Sources/Core.swift'),str(root/'Sources/Ejection.swift'),str(root/'Sources/NTFS.swift'),
                str(root/'Tests/DAUnmountProbe.swift'),'-framework','Security','-framework','ServiceManagement','-o',str(root/'.build/DAUnmountProbe')],check=True)
with tempfile.TemporaryDirectory(prefix='mountbridge-da-',dir=root/'.build') as tmp:
    image=pathlib.Path(tmp)/'fixture.dmg'; mount=pathlib.Path(tmp)/'mount';mount.mkdir();device=None;holder=None
    try:
        subprocess.run(['/usr/bin/hdiutil','create','-size','32m','-fs','HFS+','-volname','MountBridgeDA','-ov',str(image)],check=True,capture_output=True)
        result=subprocess.check_output(['/usr/bin/hdiutil','attach','-plist','-nobrowse','-mountpoint',str(mount),str(image)])
        record=next(x for x in plistlib.loads(result)['system-entities'] if x.get('mount-point')==str(mount));device=record['dev-entry'].removeprefix('/dev/')
        inventory=json.loads(subprocess.check_output([str(root/'.build/MountBridge.app/Contents/MacOS/MountBridge'),'--inventory']))
        assert re.sub(r's[0-9]+$', '', device) not in inventory['wholes']
        assert all(v['id'] != device for v in inventory['volumes']);print('PASS: disposable disk image excluded from production registry inventory',flush=True)
        (mount/'sentinel.txt').write_text('MountBridge ordinary unmount preserves data')
        holder=subprocess.Popen(['/bin/sleep','30'],cwd=mount)
        busy=subprocess.run([str(root/'.build/DAUnmountProbe'),device],capture_output=True,text=True,timeout=15)
        assert busy.returncode==3,busy.stdout+busy.stderr
        assert os.path.ismount(mount);print('PASS: open working directory blocks ordinary Disk Arbitration unmount',flush=True)
        holder.terminate();holder.wait();holder=None
        result=subprocess.run([str(root/'.build/DAUnmountProbe'),device],capture_output=True,text=True,timeout=15)
        assert result.returncode==0,result.stdout+result.stderr
        assert not os.path.ismount(mount);print('PASS: ordinary unmount succeeds after owned blocker exits',flush=True)
        subprocess.run(['/usr/bin/hdiutil','detach','/dev/'+re.sub(r's[0-9]+$', '', device)],check=True,capture_output=True);device=None
        result=subprocess.check_output(['/usr/bin/hdiutil','attach','-plist','-readonly','-nobrowse','-mountpoint',str(mount),str(image)])
        record=next(x for x in plistlib.loads(result)['system-entities'] if x.get('mount-point')==str(mount));device=record['dev-entry'].removeprefix('/dev/')
        assert (mount/'sentinel.txt').read_text()=='MountBridge ordinary unmount preserves data';print('PASS: sentinel survives read-only reattachment',flush=True)
        time.sleep(0.5)
    finally:
        if holder:holder.terminate();holder.wait()
        if device:subprocess.run(['/usr/bin/hdiutil','detach','/dev/'+re.sub(r's[0-9]+$', '', device)],check=True,capture_output=True)
