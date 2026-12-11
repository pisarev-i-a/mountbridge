#!/usr/bin/env python3
"""Verify real libfuse forwards quiet=true without invoking the system mounter.
Only a private copy of the driver and a newly formatted temporary image are used.
The test interposes MFMount and returns failure before any system mount or dialog.
"""
import argparse,os,subprocess,tempfile,shutil
from pathlib import Path
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--mkntfs',required=True)
args=parser.parse_args()
root=Path(__file__).resolve().parents[1]
(root/'.build').mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix='mountbridge-quiet-test-',dir=root/'.build') as directory:
    folder=Path(directory)
    framework=Path('/Library/Filesystems/macfuse.fs/Contents/Frameworks')
    library=folder/'quiet_probe.dylib'
    subprocess.run(['/usr/bin/clang','-dynamiclib','-Wall','-Werror',
        '-I'+str(framework/'MFMount.framework/Headers'),'-F'+str(framework),
        '-framework','MFMount',str(root/'Tests/NTFSQuietProbe.c'),'-o',str(library)],check=True)
    shutil.copytree('/Library/PrivilegedHelperTools/local.mountbridge',folder/'payload')
    driver=folder/'payload/bin/ntfs-3g'
    subprocess.run(['/usr/bin/codesign','--force','--sign','-',str(driver)],check=True,capture_output=True)
    image=folder/'fixture.img'
    with image.open('wb') as stream:stream.truncate(64*1024*1024)
    subprocess.run([args.mkntfs,'-F','-Q',str(image)],check=True,capture_output=True,timeout=30)
    env=dict(os.environ,DYLD_INSERT_LIBRARIES=str(library))
    options='backend=fskit,quiet,no_detach,norecover,windows_names,noatime,nodev,nosuid,uid='+str(os.getuid())+',gid='+str(os.getgid())
    for ro in [False,True]:
        result=subprocess.run([str(driver),str(image),str(folder/'mount'),'-o',options+(',ro' if ro else '')],env=env,capture_output=True,text=True,timeout=15)
        output=result.stdout+result.stderr
        assert 'MOUNTBRIDGE_TEST_MFMOUNT_QUIET=1' in output,output
        assert 'MOUNTBRIDGE_TEST_MFMOUNT_QUIET=0' not in output,output
        assert not os.path.ismount(folder/'mount')
        print('PASS: real libfuse forwards quiet=true to MFMount ('+('read-only' if ro else 'write')+'); system mounting was replaced by test failure')
