#!/usr/bin/env python3
"""Real local release bootstrap, with only unpublished download served from disk."""
import argparse
import importlib.util
import json
from pathlib import Path
import tempfile
import uuid
from unittest.mock import patch


def load(path):
    spec = importlib.util.spec_from_file_location('packaged_installer', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--package', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    package = args.package.resolve()
    module = load(package / 'installer.py')
    args.output.mkdir(mode=0o700, parents=True, exist_ok=False)
    original = args.output / 'original-stock'
    original.mkdir()
    sentinel = b'untouched stock origin, provider and history\n'
    (original / 'sentinel').write_bytes(sentinel)
    home = args.output / 'ssh-account-home'
    home.mkdir(mode=0o700)
    action = str(uuid.uuid4())
    def local_asset(url, timeout):
        assert url == module.BASE + '/server-source.bundle'
        return (package / 'server-source.bundle').open('rb')
    with patch.object(module.urllib.request, 'urlopen', local_asset):
        result = module.execute(home, action, 'stage', module.PINS)
    assert (original / 'sentinel').read_bytes() == sentinel
    assert list(original.iterdir()) == [original / 'sentinel']
    result['original_preserved'] = True
    (args.output / 'proof.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))
    if result['state'] != 'staged':
        raise SystemExit(1)


if __name__ == '__main__':
    main()
