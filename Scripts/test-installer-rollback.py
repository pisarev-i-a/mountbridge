#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the installer transaction with a fake launchctl in a disposable tree."""
import hashlib
import os
import pathlib
import shutil
import sys
import socket
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
source = (ROOT / 'Resources/install-ntfs.sh').read_text()
setup = source[source.index('stage=""'):source.index('stage=$(/usr/bin/mktemp')]
install = source[source.index('# Atomic LaunchDaemon'):source.index('for old in ')]
script = (setup + install).replace('/var/run/local.mountbridge.install.lock', './lock')
script = script.replace('/Library/LaunchDaemons/', './').replace('/bin/launchctl', './launch')
script = script.replace('/usr/sbin/chown root:wheel', '/usr/bin/true')
script = script.replace('/var/run/local.mountbridge/control.sock', './control.sock')
script = script.replace('attempt<50', 'attempt<1')
script = script.replace('"$destination/MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper" 2>/dev/null',
                        '"$expected_executable"')
assert '/bin/launchctl' not in script and '/var/run/' not in script
prelude = '''set -euo pipefail
helper_parent=.
destination=./payload
plist=./daemon.plist
check_mounts() { [ "$scenario" != busy ] || [ -f running ]; }
'''
script = prelude + script.replace('# Atomic LaunchDaemon', 'stage=./stage\n# Atomic LaunchDaemon')
launch = '''#!/bin/bash
case "$1" in
  print) [ "$2" = system/local.mountbridge.ntfs ] && [ -f running ] ;;
  bootout) rm running ;;
  bootstrap)
    if grep -q previous "$3"; then
      test -f payload/old || exit 4
    elif [ "$scenario" = failed ]; then
      exit 2
    fi
    touch running ;;
  *) exit 3 ;;
esac
'''


def exercise(previous, scenario, installer):
    # Keep sockaddr_un.sun_path short even when a CI job has a long TMPDIR.
    with tempfile.TemporaryDirectory(prefix='mbinstaller-', dir='/private/tmp') as name, socket.socket(socket.AF_UNIX) as listener:
        root = pathlib.Path(name)
        (root / 'launch').write_text(launch)
        (root / 'launch').chmod(0o700)
        (root / 'stage').mkdir()
        (root / 'stage/new').touch()
        if previous:
            (root / 'payload').mkdir()
            (root / 'payload/old').touch()
            (root / 'daemon.plist').write_text('previous')
            (root / 'running').touch()
        if scenario in ('ready', 'stale-peer'):
            listener.bind(str(root / 'control.sock'))
            listener.listen(1)
        # CLT Python may re-exec Python.app. Match the live Mach-O image.
        peer = subprocess.check_output(['/bin/ps', '-p', str(os.getpid()), '-o', 'comm='], text=True).strip()
        env = {'PATH': '/usr/bin:/bin', 'scenario': scenario, 'installer': str(installer),
               'expected_executable': '/bin/ls' if scenario == 'stale-peer' else peer}
        result = subprocess.run(['/bin/bash', '-c', script], cwd=root, capture_output=True,
                                env=env, timeout=15)
        success = scenario == 'ready'
        assert (result.returncode == 0) == success, result.stderr
        assert (root / 'payload/new').exists() == success, result.stderr
        assert (root / 'payload/old').exists() == (previous and not success), result.stderr
        assert (root / 'running').exists() == (previous or success), result.stderr
        assert (root / 'daemon.plist').exists() == (previous or success)
        if previous and not success:
            assert (root / 'daemon.plist').read_text() == 'previous'
        assert not any(root.glob('mountbridge-rollback.*'))
        assert not (root / 'lock').exists() and not (root / 'stage').exists()
        assert not any(root.glob('local.mountbridge.ntfs.plist.*'))
        print('PASS:', 'upgrade' if previous else 'first install', scenario)


def check_staging(app, root):
    """No root, no sockets, no disk operations. Only copy a signed disposable application."""
    clone = root / 'Программа с пробелами.app'
    shutil.copytree(app, clone)
    resources = clone / 'Contents/Resources'
    installer = clone / 'Contents/MacOS/mb-installer'
    payload = resources / 'NTFSPayload'
    expected = hashlib.sha256(installer.read_bytes()).hexdigest()
    for name in ['install-ntfs.sh', 'format-disk.sh']:
        wrapper = (resources / name).read_text()
        assert expected in wrapper and 'python3' not in wrapper, name
        subprocess.run(['/bin/bash', '-n', resources / name], check=True)

    def stage(case, success=False):
        target = root / case
        target.mkdir(mode=0o700)
        result = subprocess.run([installer, 'stage', resources, target], capture_output=True, timeout=20)
        assert (result.returncode == 0) == success, (case, result.stderr)
        if success:
            subprocess.run(['/usr/bin/diff', '-qr', payload, target], check=True)
        else:
            assert not (target / 'MountBridgeHelper').exists()
        print('PASS: native stage', case)

    stage('verified', True)
    script_file = payload / 'bin/ntfs-3g-nfs'
    for name, executable in [('wrapper', script_file), ('helper', payload / 'MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper')]:
        mode = executable.stat().st_mode & 0o777
        assert mode & 0o100
        executable.chmod(0o644)
        stage('non-executable-' + name)
        executable.chmod(mode)
    stage('permissions-restored', True)
    original = script_file.read_bytes()
    script_file.write_bytes(original + b'\n# changed\n')
    stage('tampered')
    script_file.write_bytes(original)
    outside = root / 'untouched'
    outside.write_bytes(original)
    script_file.unlink()
    script_file.symlink_to(outside)
    stage('symlink')
    script_file.unlink()
    os.link(outside, script_file)
    stage('hardlink')
    script_file.unlink()
    os.mkfifo(script_file)
    stage('fifo')
    script_file.unlink()
    stage('missing')
    assert outside.read_bytes() == original


if __name__ == '__main__':
    assert os.geteuid() != 0, 'installer tests run unprivileged'
    with tempfile.TemporaryDirectory(prefix='mb-staging-') as name:
        tmp = pathlib.Path(name)
        checks = tmp / 'installer-tests'
        subprocess.run(['/usr/bin/swiftc', '-parse-as-library', '-warnings-as-errors', '-D', 'INSTALLER_TEST',
                        ROOT / 'Sources/Installer/Installer.swift', ROOT / 'Tests/InstallerTests.swift',
                        '-o', checks], check=True)
        subprocess.run([checks], check=True, timeout=15)
        if len(sys.argv) == 2:
            built = pathlib.Path(sys.argv[1]).resolve()
            check_staging(built, tmp)
            utility = built / 'Contents/MacOS/mb-installer'
        else:
            utility = tmp / 'mb-installer'
            subprocess.run(['/usr/bin/swiftc', '-parse-as-library', '-warnings-as-errors',
                            ROOT / 'Sources/Installer/Installer.swift', ROOT / 'Sources/Installer/FormatGuard.swift',
                            '-o', utility], check=True)
        for upgrade in (False, True):
            for outcome in ('ready', 'failed', 'no-socket', 'stale-peer'):
                exercise(upgrade, outcome, utility)
        exercise(True, 'busy', utility)
