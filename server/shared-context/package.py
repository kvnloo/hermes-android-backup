#!/usr/bin/env python3
"""Build a history-free, deterministic full-source release; never publish it."""
import argparse
import hashlib
import io
import json
import os
import re
from pathlib import Path
import subprocess
import tarfile

RELEASE = 'ares-shared-context-v1.0.0'
BASE = f'https://github.com/rusty4444/ares/releases/download/{RELEASE}'


def git(root, *args, **kwargs):
    kwargs.setdefault('env', os.environ | {'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': os.devnull})
    return subprocess.check_output(['git', '-C', str(root), *args], **kwargs)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def audit_oauth(source):
    notice = (source / 'LICENSE').read_text()
    if "must not reuse Nous Research's Google Cloud OAuth Client" not in notice:
        raise ValueError('redistribution_notice_missing')
    # This frozen source does not bundle Connect-with-Gemini. Refuse any
    # future snapshot that adds a Google registered-client default. No approval
    # or app enrollment is inferred from a provider API-key implementation.
    for area in ('hermes_cli', 'plugins', 'agent', 'gateway'):
        for file in (source / area).rglob('*'):
            if file.is_file() and file.suffix in ('.py', '.toml', '.json'):
                text = file.read_text()
                if re.search(r'[0-9]{8,}-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com', text):
                    raise ValueError('google_registered_client_default_refused')
    providers = source / 'plugins/model-providers'
    if any((providers / name).exists() for name in ('solstice', 'gemini-oauth', 'google-account', 'google-ai-ultra')):
        raise ValueError('google_oauth_requires_separate_audited_client_policy')


def build(core, output, revision):
    if not re.fullmatch(r'[0-9a-f]{40}', revision):
        raise ValueError('invalid_source_commit')
    if git(core, 'rev-parse', 'HEAD').decode().strip() != revision:
        raise ValueError('source_commit_not_checked_out')
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    source = output / 'source'
    source.mkdir(mode=0o700)
    archive = git(core, 'archive', revision)
    with tarfile.open(fileobj=io.BytesIO(archive)) as tf:
        # Only tracked source, not worktree environments, credentials or history.
        tf.extractall(source, filter='data')
    audit_oauth(source)
    subprocess.run(['git', 'init', '--initial-branch=main', str(source)], check=True, capture_output=True)
    git(source, 'add', '--force', '--all')
    if git(source, 'write-tree').strip() != git(core, 'rev-parse', revision + '^{tree}').strip():
        raise ValueError('snapshot_tree_differs_from_frozen_input')
    env = os.environ | {'GIT_AUTHOR_NAME': 'Ares Server Distribution',
        'GIT_AUTHOR_EMAIL': 'server@ares.invalid', 'GIT_COMMITTER_NAME': 'Ares Server Distribution',
        'GIT_COMMITTER_EMAIL': 'server@ares.invalid', 'GIT_AUTHOR_DATE': '2026-12-12T00:00:00Z',
        'GIT_COMMITTER_DATE': '2026-12-12T00:00:00Z', 'GIT_CONFIG_NOSYSTEM': '1',
        'GIT_CONFIG_GLOBAL': os.devnull}
    git(source, '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', 'commit',
        '-m', f'Ares shared-context v1 source snapshot\n\nFrozen input: {revision}', env=env)
    sha = git(source, 'rev-parse', 'HEAD').decode().strip()
    bundle = output / 'server-source.bundle'
    git(source, '-c', 'pack.threads=1', 'bundle', 'create', str(bundle), 'main')
    installer = (source / 'scripts/install.sh').read_bytes()
    pins = {'schema': 1, 'release': RELEASE, 'source_commit': sha,
            'frozen_input': revision, 'bundle_size': bundle.stat().st_size,
            'bundle_sha256': digest(bundle.read_bytes()),
            'installer_sha256': digest(installer),
            'pm_lock_sha256': digest((source / 'pm/lock.json').read_bytes()),
            'uv_lock_sha256': digest((source / 'uv.lock').read_bytes())}
    template = Path(__file__).with_name('installer.py').read_text()
    runner = template.replace('PINS = None  # PACKAGING_INPUT', 'PINS = ' + repr(pins))
    runner = runner.replace("PROBE = ''  # PACKAGING_PROBE", 'PROBE = ' + repr(Path(__file__).with_name('probe.py').read_text()))
    (output / 'installer.py').write_text(runner)
    pins['runner_sha256'] = digest(runner.encode())
    pins['runner_url'] = BASE + '/installer.py'
    pins['source_url'] = BASE + '/server-source.bundle'
    (output / 'manifest.json').write_text(json.dumps(pins, indent=2, sort_keys=True) + '\n')
    print(json.dumps(pins, sort_keys=True))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--core', type=Path, required=True)
    parser.add_argument('--commit', required=True, help='Exact reviewed source HEAD; never a branch/ref')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    build(args.core, args.output.resolve(), args.commit)
