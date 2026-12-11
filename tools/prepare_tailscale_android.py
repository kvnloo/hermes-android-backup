"""Build missing default Android Tailscale inputs; reject stale or untrusted caches."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]

def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def verify_inputs(root=ROOT):
    lock = json.loads((root / 'native/tailscale/android-artifacts.lock.json').read_text())
    module = root / 'native/tailscale'
    for path in module.rglob('*'):
        if ('build' in path.relative_to(module).parts or not path.is_file() or
                path.name.endswith('_test.go')):
            continue
        if path.suffix in ('.go', '.c', '.h', '.s', '.S', '.syso'):
            if path.relative_to(root).as_posix() not in lock['source_sha256']:
                raise ValueError('Unpinned Tailscale source input: ' + path.relative_to(root).as_posix())
    for name, digest in lock['source_sha256'].items():
        if sha(root / name) != digest:
            raise ValueError(f'Tailscale source input changed without reviewed lock: {name}')
    for abi, record in lock['libraries'].items():
        path = root / 'native/tailscale/build/android' / abi / 'libares_tailscale.so'
        if not path.is_file() or path.stat().st_size != record['bytes'] or sha(path) != record['sha256']:
            raise ValueError(f'Missing or stale locked Tailscale binary: {abi}')
    return lock

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--ndk', type=Path, required=True)
    args = p.parse_args()
    # Rebuild only absent artifacts. Existing corrupt/stale files are never trusted.
    paths = [ROOT / 'native/tailscale/build/android' / abi / 'libares_tailscale.so'
             for abi in ('arm64-v8a', 'armeabi-v7a', 'x86_64')]
    if not all(path.is_file() for path in paths):
        subprocess.run(['sh', str(ROOT / 'scripts/build_tailscale_android.sh'), '--ndk', str(args.ndk),
                        '--output', str(ROOT / 'native/tailscale/build/android')], cwd=ROOT, check=True,
                       timeout=1200)
    print(json.dumps(verify_inputs(), indent=2))

if __name__ == '__main__':
    main()
