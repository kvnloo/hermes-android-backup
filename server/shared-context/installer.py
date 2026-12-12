#!/usr/bin/env python3
"""Fixed-release Ares installer. No shell input, credentials, sudo or service edits."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import urllib.request
import uuid

PINS = None  # PACKAGING_INPUT
PROBE = ''  # PACKAGING_PROBE
RELEASE = 'ares-shared-context-v1.0.0'
BASE = 'https://github.com/rusty4444/ares/releases/download/' + RELEASE
OWNER = 'ares-managed-server-v1'
INITIAL_CONFIG = json.dumps({'gateway': {'multiplex_profiles': True},
    'platform_toolsets': {'cli': []}, 'auxiliary': {'title_generation': {'enabled': False}}})


class Refused(Exception):
    pass


def safe_path(path):
    for part in [path, *path.parents]:
        if part.is_symlink():
            raise Refused('symlink')
    return path


def owned_root(home):
    root = safe_path(home / '.local/share/ares-server')
    if root.exists():
        owner = safe_path(root / 'owner')
        if not root.is_dir() or not owner.is_file() or owner.read_text() != OWNER:
            raise Refused('foreign_prefix')
        if root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077:
            raise Refused('unsafe_permissions')
    else:
        root.mkdir(parents=True, mode=0o700)
        (root / 'owner').write_text(OWNER)
    return root


def write_json(path, data, exclusive=False):
    safe_path(path)
    with path.open('x' if exclusive else 'w') as stream:
        json.dump(data, stream, sort_keys=True)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())


def run(args, cwd, env):
    # Never return subprocess diagnostics: they may contain host configuration.
    with (cwd / 'bootstrap.log').open('ab') as log:
        result = subprocess.run(args, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                stdout=log, stderr=subprocess.STDOUT)
    if result.returncode:
        raise Refused('bootstrap_failed')


def environment(version):
    home = version / 'user'
    home.mkdir(mode=0o700, exist_ok=True)
    runtime = version / 'runtime'
    return {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin',
            'HOME': str(home), 'USERPROFILE': str(home), 'LANG': 'en_US.UTF-8',
            'TMPDIR': str(version / 'tmp'), 'HERMES_HOME': str(version / 'home'),
            'HERMES_RUNTIME_DIR': str(runtime), 'XDG_CACHE_HOME': str(home / '.cache'),
            'XDG_CONFIG_HOME': str(home / '.config'), 'XDG_DATA_HOME': str(home / '.local/share'),
            'UV_PYTHON_INSTALL_DIR': str(runtime / 'python-bootstrap'),
            'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': os.devnull,
            'HERMES_REPO_URL': str(version / 'source.bundle'), 'HERMES_INSTALL_CHANNEL': 'main'}


def stage(root, pins):
    versions = safe_path(root / 'versions')
    if versions.exists() and any(versions.iterdir()):
        # Any earlier version could be live. V1 has no native quiescence proof.
        raise Refused('existing_version_read_receipt')
    version = safe_path(versions / RELEASE)
    if version.exists():
        # Unknown/partial/successful previous installs cannot be overwritten or retried.
        raise Refused('existing_version_read_receipt')
    version.mkdir(parents=True, mode=0o700)
    (version / 'tmp').mkdir(mode=0o700)
    env = environment(version)
    bundle = version / 'source.bundle'
    digest = hashlib.sha256()
    size = 0
    try:
        with urllib.request.urlopen(BASE + '/server-source.bundle', timeout=60) as response:
            with bundle.open('xb') as stream:
                while chunk := response.read(1024 * 1024):
                    size += len(chunk)
                    if size > pins['bundle_size']:
                        raise Refused('download_size_mismatch')
                    digest.update(chunk)
                    stream.write(chunk)
    except OSError:
        raise Refused('download_failed') from None
    if size != pins['bundle_size']:
        raise Refused('download_size_mismatch')
    if digest.hexdigest() != pins['bundle_sha256']:
        raise Refused('digest_mismatch')
    run(['git', 'clone', '--branch', 'main', str(bundle), str(version / 'bootstrap')], version, env)
    bootstrap = version / 'bootstrap'
    commit = subprocess.check_output(['git', '-C', str(bootstrap), 'rev-parse', 'HEAD'], env=env).decode().strip()
    if commit != pins['source_commit']:
        raise Refused('source_mismatch')
    installer = bootstrap / 'scripts/install.sh'
    for file, key in [(installer, 'installer_sha256'), (bootstrap / 'pm/lock.json', 'pm_lock_sha256'),
                      (bootstrap / 'uv.lock', 'uv_lock_sha256')]:
        if hashlib.sha256(file.read_bytes()).hexdigest() != pins[key]:
            raise Refused('digest_mismatch')
    for name in ('repository', 'venv', 'python-deps', 'config'):
        run(['/bin/bash', str(installer), '--dir', str(version / 'core'),
             '--hermes-home', str(version / 'home'), '--branch', 'main',
             '--commit', pins['source_commit'], '--stage', name, '--json',
             '--non-interactive', '--no-gateway-service', '--skip-browser', '--skip-computer-use'], version, env)
    (version / 'home/config.yaml').write_text(INITIAL_CONFIG)
    (version / 'home/.env').write_text('')
    write_json(version / 'pins.json', pins, exclusive=True)
    validation = probe(version, start=False)
    write_json(version / 'validation.json', validation, exclusive=True)
    return {'state': 'staged', 'reason': 'separate_start_consent_required',
            'runtime_describe': True, 'chat_bridge_describe': True}


def probe(version, start):
    env = environment(version)
    core = version / 'core'
    python = subprocess.check_output([sys.executable, '-c',
        'from pathlib import Path; from pm.environments import project_python; print(project_python(Path.cwd()))'],
        cwd=core, env=env, text=True).strip()
    if not start:
        validation = version / ('validation-' + str(uuid.uuid4()))
        validation.mkdir(mode=0o700)
        validation_home = validation / 'home'
        validation_home.mkdir(mode=0o700)
        env['HERMES_HOME'] = str(validation_home)
        key = hashlib.sha256(str(core.resolve()).encode()).hexdigest()[:16]
        env['HERMES_INSTALL_STATE_DIR'] = str(version / 'home' / 'installs' / key)
    else:
        # Native bootstrap owns authentication. Only a loopback endpoint is supported.
        validation_home = version / 'home'
    if not start:
        (validation_home / 'config.yaml').write_text(json.dumps({
            'gateway': {'multiplex_profiles': True}, 'platform_toolsets': {'cli': []},
            'auxiliary': {'title_generation': {'enabled': False}}}))
    try:
        result = subprocess.run([python, '-c', PROBE, 'start' if start else 'validate'],
            cwd=core, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=240)
        if result.returncode:
            (version / 'probe-diagnostic.log').write_text(result.stderr)
            raise Refused('native_readback_failed')
        return json.loads(result.stdout.strip().splitlines()[-1])
    except (subprocess.TimeoutExpired, ValueError, IndexError):
        raise Refused('native_readback_failed') from None


def start(root, pins):
    versions = safe_path(root / 'versions')
    version = safe_path(versions / RELEASE)
    if any(item != version for item in versions.iterdir()):
        raise Refused('unknown_or_busy')
    if json.loads(safe_path(version / 'pins.json').read_text()) != pins:
        raise Refused('source_mismatch')
    validation = json.loads(safe_path(version / 'validation.json').read_text())
    if not validation.get('chat_bridge_describe'):
        raise Refused('validation_missing')
    if safe_path(version / 'home/config.yaml').read_text() != INITIAL_CONFIG or safe_path(version / 'home/.env').read_text() != '':
        raise Refused('configuration_changed_manual_start_required')
    marker = safe_path(version / 'activation.json')
    if marker.exists():
        raise Refused('already_activated_or_unknown')
    core = safe_path(version / 'core')
    safe_path(core / '.git')
    env = environment(version)
    head = subprocess.check_output(['git', '-C', str(core), 'rev-parse', 'HEAD'], env=env, stderr=subprocess.DEVNULL).decode().strip()
    dirty = subprocess.check_output(['git', '-C', str(core), 'status', '--porcelain'], env=env, stderr=subprocess.DEVNULL)
    if head != pins['source_commit'] or dirty:
        raise Refused('source_changed_manual_start_required')
    # Existing activation (including uncertainty) cannot spawn a second process.
    write_json(marker, {'state': 'starting'}, exclusive=True)
    result = probe(version, start=True)
    write_json(marker, {'state': 'ready_loopback', **result})
    return {'state': 'ready_loopback', **json.loads(marker.read_text())}


def execute(home, action, operation, pins):
    if str(uuid.UUID(action)) != action:
        raise Refused('invalid_action')
    if pins is None:
        raise Refused('unpackaged')
    if platform.system() not in ('Linux', 'Darwin') or sys.version_info < (3, 11) or os.getuid() == 0:
        raise Refused('unsupported_host')
    os.umask(0o077)
    root = owned_root(home)
    receipts = safe_path(root / 'receipts')
    receipts.mkdir(mode=0o700, exist_ok=True)
    receipt = receipts / (action + '.json')
    if operation == 'receipt':
        return json.loads(safe_path(receipt).read_text())
    lock = safe_path(root / 'transaction.lock')
    try:
        lock.mkdir(mode=0o700)
    except FileExistsError:
        raise Refused('unknown_or_busy') from None
    result = {'schema': 1, 'action': action, 'release': RELEASE, 'state': 'admitted'}
    try:
        write_json(receipt, result, exclusive=True)
        result['state'] = 'staging'
        write_json(receipt, result)
        if operation == 'stage':
            result.update(stage(root, pins))
        elif operation == 'start':
            result.update(start(root, pins))
        else:
            raise Refused('unsupported_action')
        write_json(receipt, result)
        # Read exact durable target back before claiming anything.
        return json.loads(receipt.read_text())
    except Refused as error:
        result.update(state='refused', reason=str(error))
        write_json(receipt, result)
        return json.loads(receipt.read_text())
    finally:
        lock.rmdir()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('operation', choices=['stage', 'start', 'receipt'])
    parser.add_argument('action')
    args = parser.parse_args()
    try:
        result = execute(Path.home(), args.action, args.operation, PINS)
    except Refused as error:
        result = {'schema': 1, 'action': args.action, 'release': RELEASE,
                  'state': 'refused', 'reason': str(error)}
    except (OSError, ValueError, subprocess.SubprocessError):
        result = {'schema': 1, 'action': args.action, 'release': RELEASE,
                  'state': 'unknown', 'reason': 'readback_failed'}
    print(json.dumps(result, sort_keys=True))


if __name__ == '__main__':
    main()
