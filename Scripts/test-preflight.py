#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Journal recovery tests for ntfs-preflight. Disposable image files only, never a disk."""
import argparse,time
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parents[1]
parser=argparse.ArgumentParser()
parser.add_argument('--mkntfs',default=str(ROOT/'.build/ntfs-tools/bin/mkntfs'))
parser.add_argument('--tools',default=str(ROOT/'.build/ntfs-tools/bin'))
args=parser.parse_args()
PREFLIGHT=Path(args.tools)/'ntfs-preflight'
FIXTURE=Path(args.tools)/'ntfs-fixture'
FILES={'a.bin':(300000,1),'b.bin':(2*1024*1024+17,2)}
passed=0

def check(value,description):
    global passed
    assert value,description
    passed+=1
    print('PASS: '+description,flush=True)

def fixture(*arguments,output=False):
    r=subprocess.run([str(FIXTURE),*map(str,arguments)],capture_output=True,timeout=120)
    assert r.returncode==0,r.stderr.decode()
    return r.stdout

def preflight(image,*options,budget_ms=None,extra_env=None):
    env=dict(os.environ)
    if budget_ms is not None:env['MOUNTBRIDGE_PREFLIGHT_BUDGET_MS']=str(budget_ms)
    if extra_env:env.update({k:str(v) for k,v in extra_env.items()})
    r=subprocess.run([str(PREFLIGHT),*options,str(image)],capture_output=True,text=True,timeout=60,env=env)
    return r.returncode,r.stdout,r.stderr

def boot_fp(path):
    with open(path,'rb') as f:sec=f.read(512)
    assert len(sec)==512 and sec[3:11]==b'NTFS    '
    return hashlib.sha256(sec).hexdigest()

def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()

def file_digests(image):
    return {name:hashlib.sha256(fixture('cat',image,name)).hexdigest() for name in FILES}

def changes_outside_allowed(before,after,ranges):
    """Offsets of 4 KiB blocks that differ outside $LogFile data and its MFT/MFTMirr records."""
    allowed=[(o,o+n) for o,n in ranges['runs']+ranges['records']]
    bad=[]
    with open(before,'rb') as a,open(after,'rb') as b:
        offset=0
        while True:
            x=a.read(4096);y=b.read(4096)
            if not x and not y:break
            if x!=y and not any(s<=offset and offset+4096<=e or s<offset+4096 and offset<e for s,e in allowed):bad.append(offset)
            offset+=4096
    return bad

def make(folder,name,size=64*1024*1024):
    image=folder/name
    with image.open('wb') as f:f.truncate(size)
    subprocess.run([args.mkntfs,'-F','-Q','-L','MountBridgeTest',str(image)],check=True,capture_output=True,timeout=60)
    for file,(length,seed) in FILES.items():fixture('put',image,file,length,seed)
    return image

with tempfile.TemporaryDirectory(prefix='mountbridge-preflight-',dir=ROOT/'.build') as directory:
    folder=Path(directory)
    base=make(folder,'base.img')
    expected=file_digests(base)
    ranges=json.loads(fixture('ranges',base))
    check(ranges['log_size']>0 and ranges['runs'],'fixture reports $LogFile placement')

    code,out,_=preflight(base);before=sha(base)
    check(code==0 and 'passed' in out,'clean NTFS passes')
    preflight(base);check(sha(base)==before,'clean NTFS is never written')

    def variant(name,*steps):
        image=folder/name;shutil.copyfile(base,image)
        for step in steps:fixture(*step[:1],image,*step[1:])
        return image

    garbage=variant('garbage.img',('garbage',3))
    original=folder/'garbage-original.img';shutil.copyfile(garbage,original)
    code,_,err=preflight(garbage,'--check-only')
    check(code==23 and 'contains no Windows data' in err and sha(garbage)==sha(original),'check-only mode reports the unreplayable journal without writing')
    code,out,err=preflight(garbage)
    check(code==0 and 'cleared' in out and 'passed' in out,'unreplayable journal is cleared and the volume passes: '+err)
    check(file_digests(garbage)==expected,'files are intact after journal recovery')
    check(changes_outside_allowed(original,garbage,ranges)==[],'only $LogFile data and its MFT records changed')
    with open(garbage,'rb') as f:
        f.seek(ranges['runs'][0][0]);head=f.read(65536)
    check(head==b'\xff'*65536,'journal is left in the NTFS-3G empty state')
    after=sha(garbage);code,_,_=preflight(garbage)
    check(code==0 and sha(garbage)==after,'second run makes no further changes')

    corrupt=variant('corrupt.img',('corrupt-restart',))
    original=folder/'corrupt-original.img';shutil.copyfile(corrupt,original)
    code,out,_=preflight(corrupt)
    check(code==0 and 'cleared' in out and file_digests(corrupt)==expected and changes_outside_allowed(original,corrupt,ranges)==[],'journal whose only restart page is invalid is unreplayable and cleared')

    for name,step,want,text in [
        ('pending.img',('restart',1,1,'dirty'),23,'NTFS transaction log is not clean'),
        ('cached.img',('restart',2,0,'clean'),24,'Fast Startup'),
        ('dirty-flag.img',('garbage',4),21,'chkdsk'),
        ('hibernated.img',('garbage',5),22,'hibernation'),
    ]:
        steps=[step]
        if name=='dirty-flag.img':steps.append(('dirty',))
        if name=='hibernated.img':steps.append(('hiber',))
        image=variant(name,*steps);before=sha(image)
        code,out,err=preflight(image)
        check(code==want and text in err and sha(image)==before,f'{name}: write blocked with guidance and nothing changed')

    windows=variant('windows-clean.img',('restart',1,1,'clean'));before=sha(windows)
    code,out,_=preflight(windows)
    check(code==0 and 'cleared' not in out and sha(windows)==before,'cleanly closed Windows journal passes untouched')

    big=make(folder,'big.img',1024*1024*1024)
    big_expected=file_digests(big);big_ranges=json.loads(fixture('ranges',big))
    fixture('garbage',big,6)
    original=folder/'big-original.img';shutil.copyfile(big,original)
    chunks=-(-big_ranges['log_size']//(1024*1024))
    progress=[]
    for _ in range(chunks+2):
        code,out,err=preflight(big,budget_ms=0)
        if code!=27:break
        progress.append(int(err.split(': ')[1].split('%')[0]))
    check(code==0 and len(progress)==chunks-1 and progress==sorted(progress) and len(set(progress))==len(progress),f'time budget stops between chunks and runs resume ({progress})')
    check(file_digests(big)==big_expected and changes_outside_allowed(original,big,big_ranges)==[],'resumed recovery keeps files and touches only the journal')

    # The production path: a /dev node, first held by a system read-only mount.
    device_image=variant('device.img',('garbage',8))
    original=folder/'device-original.img';shutil.copyfile(device_image,original)
    attached=plistlib.loads(subprocess.check_output(['/usr/bin/hdiutil','attach','-nomount','-nobrowse','-imagekey','diskimage-class=CRawDiskImage','-plist',str(device_image)]))
    device=[e['dev-entry'] for e in attached['system-entities']][0]
    try:
        assert device.startswith('/dev/disk') and device in subprocess.check_output(['/usr/bin/hdiutil','info'],text=True),'attached test image'
        subprocess.run(['/usr/sbin/diskutil','mount','readOnly',device],check=True,capture_output=True,timeout=60)
        time.sleep(3)  # Allow DiskArbitration and volume observers to settle before unmount.
        code,_,err=preflight(device)
        check(code==20 and 'Cannot read NTFS metadata: Resource busy' in err,'system read-only mount keeps the exact busy text used for handoff')
        subprocess.run(['/usr/sbin/diskutil','unmount',device],check=True,capture_output=True,timeout=60)
        check(sha(device_image)==sha(original),'busy device was not written')
        code,out,err=preflight(device)
        check(code==0 and 'cleared' in out,'unmounted device journal is recovered through /dev: '+err)
    finally:
        subprocess.run(['/usr/bin/hdiutil','detach',device],capture_output=True,timeout=60)
    check(file_digests(device_image)==expected and changes_outside_allowed(original,device_image,ranges)==[],'device recovery keeps files and touches only the journal')

    # CRIT-7 regression: dry-run crash recovery (state=running, undo="") + missing undo / corrupt JSON fail-closed (28).
    rec_dir=folder/'crit7-db';rec_dir.mkdir(mode=0o700)
    rec_run=folder/'crit7-run';rec_run.mkdir(mode=0o755)
    rec_img=variant('crit7-clean.img')
    rec_fp=boot_fp(rec_img)
    rec_status=rec_dir/f'replay-{rec_fp}.json'
    rec_env={'MOUNTBRIDGE_TEST_DB':str(rec_dir),'MOUNTBRIDGE_TEST_STATE':str(rec_run)}
    rec_before=sha(rec_img)

    # 1. Dry-run crash (state="running", undo=""): --check-only returns 28, then normal preflight heals to "refused" and passes (0), unblocking --check-only!
    rec_status.write_text(json.dumps({
        'device':rec_img.name,'state':'running','reason':'dry-run',
        'undo':'','writes':0,'time':int(time.time()),'fp':rec_fp
    })+'\n')
    code,_,_=preflight(rec_img,'--check-only',extra_env=rec_env)
    check(code==28,f'dry-run interrupted status blocks --check-only with exit 28 (got {code})')
    code,out,err=preflight(rec_img,extra_env=rec_env)
    healed=json.loads(rec_status.read_text())
    check(code==0 and 'passed' in out and healed['state']=='refused' and sha(rec_img)==rec_before,
          f'normal preflight heals dry-run crash (empty undo) to refused and passes: {healed}')
    code,out,_=preflight(rec_img,'--check-only',extra_env=rec_env)
    check(code==0 and 'passed' in out,'--check-only passes after dry-run crash recovery (not permanently locked out)')

    # 2. Running state with non-empty undo pointing to missing journal MUST fail closed (exit 28).
    rec_status.write_text(json.dumps({
        'device':rec_img.name,'state':'running','reason':'replay',
        'undo':str(rec_dir/'missing-undo.dpundo'),'writes':0,'time':int(time.time()),'fp':rec_fp
    })+'\n')
    code,_,_=preflight(rec_img,extra_env=rec_env)
    check(code==28 and sha(rec_img)==rec_before,f'missing undo journal on interrupted replay fails closed with exit 28 (got {code})')

    # 3. Corrupt JSON status file MUST fail closed (exit 28) in BOTH --check-only and normal preflight.
    rec_status.write_text('{corrupt-json\n')
    code_ro,_,_=preflight(rec_img,'--check-only',extra_env=rec_env)
    code_rw,_,_=preflight(rec_img,extra_env=rec_env)
    check(code_ro==28 and code_rw==28 and sha(rec_img)==rec_before,
          f'corrupt replay JSON fails closed with exit 28 in both --check-only ({code_ro}) and normal ({code_rw})')

    # 4. Mismatched fingerprint in status file MUST fail closed (exit 28) in BOTH --check-only and normal preflight.
    rec_status.write_text(json.dumps({
        'device':rec_img.name,'state':'done','reason':'','undo':'','writes':0,'time':int(time.time()),'fp':'0'*64
    })+'\n')
    code_ro,_,_=preflight(rec_img,'--check-only',extra_env=rec_env)
    code_rw,_,_=preflight(rec_img,extra_env=rec_env)
    check(code_ro==28 and code_rw==28 and sha(rec_img)==rec_before,
          f'mismatched fp in replay JSON fails closed with exit 28 in both --check-only ({code_ro}) and normal ({code_rw})')

    code,_,err=preflight('/dev/../tmp/disk1')
    check(code==2,'malformed device path refused')
    r=subprocess.run([str(FIXTURE),'garbage','/dev/disk999'],capture_output=True)
    check(r.returncode==2,'fixture refuses device paths')

print(f'{passed} preflight checks passed')
