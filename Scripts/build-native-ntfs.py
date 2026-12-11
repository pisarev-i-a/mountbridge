#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build original NTFS read core, tests and an uninstalled FSKit module artifact.
Requires Apple Command Line Tools. No installed NTFS/FUSE files are read or copied.
Does not register or enable an extension; an ad hoc build is not deployment proof.
"""
from pathlib import Path
import json,plistlib,subprocess
root=Path(__file__).resolve().parents[1];src=root/'Sources/NativeNTFS';out=root/'.build/native';out.mkdir(parents=True,exist_ok=True)
(out/'build-report.json').unlink(missing_ok=True)
def run(*args):subprocess.run([str(a) for a in args],check=True,cwd=root)
base=['/usr/bin/swiftc','-warnings-as-errors','-parse-as-library']
run(*base,src/'Reader.swift',root/'Tests/NativeNTFS/ParserTests.swift','-o',out/'NativeParserTests')
run(out/'NativeParserTests')
run(*base,src/'Reader.swift',src/'Image.swift',src/'Bridge.swift',root/'Tests/NativeNTFS/ImageTests.swift','-o',out/'NativeImageTests')
run(*base,'-O',src/'Reader.swift',src/'Image.swift',src/'CLI.swift','-o',out/'MountBridgeNativeNTFS')
run(*base,'-O','-module-name','MountBridgeOwnNTFS','-emit-object','-whole-module-optimization','-emit-objc-header-path',out/'MountBridgeOwnNTFS-Swift.h',src/'Reader.swift',src/'Bridge.swift','-o',out/'MountBridgeOwnNTFS.o')
run('/usr/bin/clang','-fobjc-arc','-fmodules','-Wall','-Wextra','-Werror','-Wno-unused-parameter','-I',out,'-c',src/'NativeFS.m','-o',out/'NativeOwnFS.o')
module=out/'MountBridgeOwnNTFS.appex';binary=module/'Contents/MacOS/MountBridgeOwnNTFS';binary.parent.mkdir(parents=True,exist_ok=True)
run(*base,'-O','-import-objc-header',src/'NativeFS.h',src/'Extension.swift',out/'NativeOwnFS.o',out/'MountBridgeOwnNTFS.o','-framework','FSKit','-o',binary)
info=dict(CFBundleExecutable=binary.name,CFBundleIdentifier='io.github.mountbridge.ownntfs',CFBundleName='MountBridge Own NTFS (Read Only Development)',CFBundlePackageType='XPC!',CFBundleShortVersionString='0.1.0',CFBundleVersion='1',LSMinimumSystemVersion='15.4',NSHumanReadableCopyright='Copyright © 2026 MountBridge Contributors. Licensed under GPL-3.0-or-later.',EXAppExtensionAttributes=dict(EXExtensionPointIdentifier='com.apple.fskit.fsmodule',FSShortName='mbntfsown',FSSupportsBlockResources=True,FSSupportsGenericURLResources=False,FSSupportsPathURLs=False,FSMediaTypes={},FSPersonalities=dict(NTFS=dict(FSName='MountBridge Own NTFS (Read Only)'))))
(module/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
(module/'Contents/Resources').mkdir(exist_ok=True)
(module/'Contents/Resources/LICENSE').write_bytes((root/'LICENSE').read_bytes())
# Template is kept separate: an ad hoc signature does not authorize entitlement use.
(out/'FSKit.entitlements.plist').write_bytes(plistlib.dumps({'com.apple.developer.fskit.fsmodule':True,'com.apple.security.app-sandbox':True}))
for file in [out/'MountBridgeNativeNTFS',module]:
    run('/usr/bin/codesign','--force','--sign','-',file)
    run('/usr/bin/codesign','--verify','--strict',file)
for file in [out/'MountBridgeNativeNTFS',binary]:
    deps=subprocess.check_output(['/usr/bin/otool','-L',str(file)],text=True)
    assert not any(s in deps.lower() for s in ['macfuse','libfuse','libntfs']),deps
(out/'build-report.json').write_text(json.dumps({'original_ntfs_reader':True,'macfuse_dependency':False,'ntfs3g_dependency':False,'write_supported':False,'extension_installed':False,'signing':'ad hoc compilation artifact only','cli':str((out/'MountBridgeNativeNTFS').relative_to(root)),'extension':str(module.relative_to(root))},indent=2)+'\n')
print(out)
