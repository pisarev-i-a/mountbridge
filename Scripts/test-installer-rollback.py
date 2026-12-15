#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the installer transaction with a fake launchctl in a disposable tree."""
import pathlib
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
script = script.replace('range(50)', 'range(1)').replace('time.sleep(0.2)', 'pass')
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


def exercise(previous, scenario):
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
        if scenario == 'ready':
            listener.bind(str(root / 'control.sock'))
            listener.listen(1)
        result = subprocess.run(['/bin/bash', '-c', script], cwd=root, capture_output=True,
                                env={'PATH': '/usr/bin:/bin', 'scenario': scenario}, timeout=15)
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


for upgrade in (False, True):
    for outcome in ('ready', 'failed', 'no-socket'):
        exercise(upgrade, outcome)
exercise(True, 'busy')
