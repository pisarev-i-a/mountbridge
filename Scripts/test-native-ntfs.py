#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise MountBridge's original NTFS reader on newly created disposable images.
NTFS-3G utilities create independent fixtures; they are not runtime dependencies.
No image is attached, no system extension starts, no user disk is opened.
"""
import argparse,hashlib,json,os,subprocess,tempfile
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--tools',default=str(Path(__file__).resolve().parents[1]/'.build/ntfs-tools/bin'),help='directory containing mkntfs and ntfscp')
p.add_argument('--binary',default='.build/native/MountBridgeNativeNTFS')
p.add_argument('--image-tests',default='.build/native/NativeImageTests')
a=p.parse_args();root=Path(__file__).resolve().parents[1];binary=Path(a.binary).resolve();tools=Path(a.tools).resolve();checks=[]
(root/'.build/native-ntfs-integration.json').unlink(missing_ok=True)
def run(*cmd,ok=True):
    r=subprocess.run([str(x) for x in cmd],capture_output=True,text=True,timeout=45)
    if ok and r.returncode:raise RuntimeError(r.stdout+r.stderr)
    return r

def check(value,description):
    if not value:raise AssertionError(description)
    checks.append(description);print('PASS: '+description,flush=True)
def digest(path):return hashlib.sha256(path.read_bytes()).hexdigest()
with tempfile.TemporaryDirectory(prefix='mountbridge-native-',dir=root/'.build') as temp:
    d=Path(temp)
    for sector in [512,4096]:
        image=d/f'fixture-{sector}.img'
        with image.open('wb') as f:f.truncate(64*1024*1024)
        run(tools/'mkntfs','-F','-Q','-s',sector,'-L','NativeTest',image)
        payloads={'small.txt':b'Original MountBridge reader\n','Unicode-тест-Ä.txt':'тест\n'.encode(),'large.bin':os.urandom(4*1024*1024+37),'empty':b'', 'Caf\u00e9.txt':b'composed'}
        for name,data in payloads.items():
            source=d/'source';source.write_bytes(data);run(tools/'ntfscp','-f',image,source,'/'+name)
        source.write_bytes(b'index-tree fixture')
        # Enough names to force INDEX_ALLOCATION and non-leaf INDEX_ROOT.
        for i in range(100):run(tools/'ntfscp','-f',image,source,f'/entry-{i:03d}.txt')
        before=digest(image)
        image_checks=run(Path(a.image_tests).resolve(),image).stdout
        for line in image_checks.splitlines():
            if line.startswith("PASS: "):check(True,str(sector)+": "+line[6:])
        info=json.loads(run(binary,'info',image).stdout)
        check(info['label']=='NativeTest' and info['readOnly'] and not info['macFUSE'] and not info['ntfs3g'],f'{sector}: original engine opens NTFS without mounting')
        listing=json.loads(run(binary,'list',image,'/').stdout);names={x['name'] for x in listing}
        check(all(x in names for x in payloads) and all(f'entry-{i:03d}.txt' in names for i in range(100)),f'{sector}: complete directory B-tree enumeration with Unicode')
        for name,data in payloads.items():
            out=d/(str(sector)+'-'+name)
            run(binary,'extract',image,'/'+name,out)
            check(out.read_bytes()==data,f'{sector}: exact extraction of {name}')
        out=d/f'folded-{sector}'
        run(binary,'extract',image,'/SMALL.TXT',out)
        check(out.read_bytes()==payloads['small.txt'],f'{sector}: NTFS $UpCase lookup')
        original=out.read_bytes();refused=run(binary,'extract',image,'/large.bin',out,ok=False)
        check(refused.returncode!=0 and out.read_bytes()==original,f'{sector}: existing destination is never overwritten')
        check(run(binary,'extract',image,'/../small.txt',d/'escape',ok=False).returncode!=0,f'{sector}: traversal component rejected')
        check(digest(image)==before,f'{sector}: entire source image unchanged after reads and failures')
        # Independent damaged fixtures, never edits to the input image.
        damaged=d/f'damaged-{sector}.img';damaged.write_bytes(image.read_bytes())
        with damaged.open('r+b') as f:f.seek(510);f.write(b'\0\0')
        check(run(binary,'info',damaged,ok=False).returncode!=0,f'{sector}: damaged boot signature rejected')
        link=d/f'link-{sector}';link.symlink_to(image)
        check(run(binary,'info',link,ok=False).returncode!=0,f'{sector}: symlink input rejected')
    check(run(binary,'info','/dev/null',ok=False).returncode!=0,'device input rejected by image CLI')
    links=run('/usr/bin/otool','-L',binary).stdout.lower()
    check('macfuse' not in links and 'libfuse' not in links and 'libntfs' not in links,'runtime links only Apple/system libraries')
(root/'.build/native-ntfs-integration.json').write_text(json.dumps({'passed':True,'checks':checks},indent=2)+'\n')
print(f'{len(checks)} native integration checks passed')
