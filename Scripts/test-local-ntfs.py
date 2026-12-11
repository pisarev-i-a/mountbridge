#!/usr/bin/env python3
"""Two disposable NTFS images: isolation, loopback binding and persisted data."""
import argparse,concurrent.futures,hashlib,json,os,pathlib,subprocess,tempfile,time,unicodedata
p=argparse.ArgumentParser();p.add_argument('--payload',required=True);p.add_argument('--mkntfs',required=True);args=p.parse_args()
root=pathlib.Path(__file__).resolve().parents[1];payload=pathlib.Path(args.payload).resolve()
env=dict(os.environ,FUSE_NFSSRV_PATH=str(payload/'bin/go-nfsv4'))
volumes=[];checks=[]
def check(value,name):
    if not value:raise AssertionError(name)
    checks.append(name);print('PASS: '+name,flush=True)
def detach(v):
    if os.path.ismount(v['mount']):subprocess.run(['/sbin/umount',str(v['mount'])],check=True,capture_output=True,timeout=30)
    proc=v['process']
    try:proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        if os.path.ismount(v['mount']):raise
        proc.terminate();proc.wait(timeout=5)
def attach(v,readonly=False):
    options='backend=nfs,location=127.0.0.1,quiet,no_detach,norecover,windows_names,noatime,nodev,nosuid,uid='+str(os.getuid())+',gid='+str(os.getgid())+(',ro' if readonly else '')
    log=open(v['folder']/'driver.log','a')
    v['process']=subprocess.Popen([str(payload/'bin/ntfs-3g-nfs'),str(v['image']),str(v['mount']),'-o',options],env=env,stdout=log,stderr=log);log.close()
    for _ in range(100):
        if os.path.ismount(v['mount']):return
        if v['process'].poll() is not None:break
        time.sleep(.1)
    raise RuntimeError('Image mount failed: '+str(v['folder']))
with tempfile.TemporaryDirectory(prefix='mountbridge-multiple-',dir=root/'.build') as tmp:
    try:
        for i in range(2):
            folder=pathlib.Path(tmp)/str(i);folder.mkdir();mount=folder/('mount'+str(i));mount.mkdir();image=folder/'fixture.img'
            with image.open('wb') as f:f.truncate(64*1024*1024)
            subprocess.run([args.mkntfs,'-F','-Q','-L','MountBridgeMulti'+str(i),str(image)],check=True,capture_output=True,timeout=30)
            v=dict(folder=folder,mount=mount,image=image,index=i);volumes.append(v);attach(v)
        check(all(os.path.ismount(v['mount']) for v in volumes),'two NTFS images mounted simultaneously')
        rows=subprocess.check_output(['/bin/ps','-axo','pid=,ppid=,comm='],text=True).splitlines();ports=[]
        for v in volumes:
            children=[line.strip().split(None,2) for line in rows if len(line.strip().split(None,2))==3]
            children=[r for r in children if int(r[1])==v['process'].pid and r[2]==str(payload/'bin/go-nfsv4')]
            check(len(children)==1,'one owned local server for image '+str(v['index']))
            sockets=subprocess.check_output(['/usr/sbin/lsof','-nP','-a','-p',children[0][0],'-iTCP','-sTCP:LISTEN','-Fn'],text=True)
            listeners=[line[1:] for line in sockets.splitlines() if line.startswith('n')]
            check(len(listeners)==1 and listeners[0].startswith('127.0.0.1:'),'server listens only on IPv4 loopback')
            ports.extend(listeners)
        check(len(set(ports))==2,'simultaneous volumes use distinct local ports')
        def write(v):
            data=bytes([v['index']+37])*(2*1024*1024+53);v['digest']=hashlib.sha256(data).hexdigest()
            target=v['mount']/'test.bin'
            with target.open('wb') as f:f.write(data);f.flush();os.fsync(f.fileno())
            directory=v['mount']/'Каталог';directory.mkdir()
            for i in range(40):(directory/('Файл-'+str(i)+'.txt')).write_text(str(i))
            target.rename(v['mount']/'renamed.bin')
            actual=hashlib.sha256((v['mount']/'renamed.bin').read_bytes()).hexdigest(); entries=list(directory.iterdir())
            files=[x for x in entries if not x.name.startswith('._')]
            sidecars=[x for x in entries if x.name.startswith('._')]
            expected={'Файл-'+str(i)+'.txt':str(i) for i in range(40)}
            contents={unicodedata.normalize('NFC',x.name):x.read_text() for x in files}
            metadata_ok=all(x.read_bytes()[:4]==bytes.fromhex('00051607') for x in sidecars)
            print(json.dumps(dict(index=v['index'],hash_ok=actual==v['digest'],file_count=len(files),appledouble_count=len(sidecars),metadata_ok=metadata_ok)),flush=True)
            return actual==v['digest'] and contents==expected and metadata_ok

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:check(all(pool.map(write,volumes)),'concurrent writes, Unicode directories, rename and isolated contents')
        detach(volumes[0]);check(os.path.ismount(volumes[1]['mount']),'unmounting one image preserves the other')
        check(hashlib.sha256((volumes[1]['mount']/'renamed.bin').read_bytes()).hexdigest()==volumes[1]['digest'],'other image remains readable after sibling unmount')
        detach(volumes[1])
        for v in volumes:
            subprocess.run([str(payload/'bin/ntfs-preflight'),str(v['image'])],check=True,capture_output=True,timeout=15)
            attach(v,True)
            check(hashlib.sha256((v['mount']/'renamed.bin').read_bytes()).hexdigest()==v['digest'],'persisted contents survive read-only remount '+str(v['index']))
            detach(v)
        (root/'.build/local-ntfs-multiple-report.json').write_text(json.dumps(dict(passed=True,checks=checks),indent=2)+'\n')
    finally:
        for v in volumes:
            if 'process' in v:detach(v)
