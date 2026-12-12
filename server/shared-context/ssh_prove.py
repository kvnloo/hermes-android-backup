#!/usr/bin/env python3
"""Task-owned sshd proof. Never reads ~/.ssh or contacts another host."""
import argparse
import getpass
import json
import os
from pathlib import Path
import shlex
import socket
import subprocess
import time
import uuid


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--root', type=Path, required=True)
    p.add_argument('--package', type=Path, required=True)
    args = p.parse_args()
    root = args.root.resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    home = root / 'home'
    home.mkdir(mode=0o700)
    for name in ['host', 'client', 'wrong']:
        subprocess.run(['/usr/bin/ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(root / name)], check=True)
    with socket.socket() as peer:
        peer.bind(('127.0.0.1', 0))
        port = peer.getsockname()[1]
    action = str(uuid.uuid4())
    # Unpublished source download uses a task-owned local fixture, never a caller URL.
    wrapper = root / 'forced.py'
    wrapper.write_text('import importlib.util,os,pathlib\n'
        + 'from unittest.mock import patch\n'
        + f'p=pathlib.Path({str(args.package.resolve())!r})\n'
        + "s=importlib.util.spec_from_file_location('runner',p/'installer.py')\n"
        + 'm=importlib.util.module_from_spec(s);s.loader.exec_module(m)\n'
        + "def fixture(url,timeout):\n assert url == m.BASE + '/server-source.bundle'\n return (p/'server-source.bundle').open('rb')\n"
        + f'os.environ.clear();os.environ.update(HOME={str(home)!r},PATH="/opt/homebrew/bin:/usr/bin:/bin")\n'
        + "with patch.object(m.urllib.request,'urlopen',fixture):\n"
        + f" print(__import__('json').dumps(m.execute(pathlib.Path({str(home)!r}),{action!r},'stage',m.PINS)))\n")
    config = root / 'sshd_config'
    config.write_text(f'Port {port}\nListenAddress 127.0.0.1\nHostKey {root}/host\n'
        + f'PidFile {root}/sshd.pid\nAuthorizedKeysFile {root}/client.pub\n'
        + 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nUsePAM no\n'
        + 'PermitRootLogin no\nPermitUserRC no\nPermitUserEnvironment no\nAllowTcpForwarding no\nX11Forwarding no\nPermitTunnel no\n'
        + f'SetEnv HOME={home} USERPROFILE={home}\n'
        + f'AllowUsers {getpass.getuser()}\n'
        + 'ForceCommand /opt/homebrew/bin/python3 ' + shlex.quote(str(wrapper)) + '\n')
    parts = (root / 'host.pub').read_text().split()
    (root / 'known_hosts').write_text(f'[127.0.0.1]:{port} {parts[0]} {parts[1]}\n')
    wrong = (root / 'wrong.pub').read_text().split()
    (root / 'wrong_hosts').write_text(f'[127.0.0.1]:{port} {wrong[0]} {wrong[1]}\n')
    with (root / 'sshd.log').open('wb') as log:
        daemon = subprocess.Popen(['/usr/sbin/sshd', '-D', '-e', '-f', str(config)], stdout=log, stderr=log)
        try:
            time.sleep(1)
            command = ['/usr/bin/ssh', '-F', '/dev/null', '-i', str(root / 'client'),
                '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=yes',
                '-o', 'ConnectTimeout=5', '-p', str(port)]
            wrong_result = subprocess.run(command + ['-o', f'UserKnownHostsFile={root}/wrong_hosts',
                '127.0.0.1', 'ignored'], capture_output=True)
            assert wrong_result.returncode != 0
            result = subprocess.run(command + ['-o', f'UserKnownHostsFile={root}/known_hosts',
                '127.0.0.1', 'ignored'], capture_output=True, text=True, timeout=900)
            (root / 'client.log').write_text(result.stderr)
            if result.returncode:
                print(json.dumps({'ssh_proven': False, 'wrong_key_refused': True, 'exit': result.returncode,
                    'diagnostics': str(root / 'sshd.log')}))
                raise SystemExit(1)
            receipt = json.loads(result.stdout.strip())
            assert receipt['state'] == 'staged', receipt
            (root / 'proof.json').write_text(json.dumps(receipt, indent=2))
            print(json.dumps({'ssh_proven': True, 'wrong_key_refused': True, 'receipt': receipt}))
        finally:
            daemon.terminate()
            daemon.wait(timeout=10)


if __name__ == '__main__':
    main()
