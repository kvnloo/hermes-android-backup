#!/usr/bin/env python3
"""Start/readback/stop only the task-owned staged proof instance."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import signal
import time
import uuid


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--package', type=Path, required=True)
    p.add_argument('--home', type=Path, required=True)
    args = p.parse_args()
    spec = importlib.util.spec_from_file_location('runner', args.package / 'installer.py')
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    action = str(uuid.uuid4())
    result = module.execute(args.home.resolve(), action, 'start', module.PINS)
    if result.get('state') != 'ready_loopback':
        raise RuntimeError(result)
    # Exact action readback must agree; another start must not create a copy.
    assert module.execute(args.home.resolve(), action, 'receipt', module.PINS) == result
    try:
        assert result['runtime_describe'] and result['chat_bridge_describe']
        assert result['sharing_enabled'] is False
        assert result['api_origin'].startswith('http://127.0.0.1:')
        refused = module.execute(args.home.resolve(), str(uuid.uuid4()), 'start', module.PINS)
        assert refused['state'] == 'refused' and refused['reason'] == 'already_activated_or_unknown'
        print(json.dumps({'activation_proven': True, 'second_start_refused': True,
            'readback': result, 'cleanup': 'SIGTERM sent to exact task-created pid'}))
    finally:
        os.kill(result['pid'], signal.SIGTERM)
        # Native owned PID marker must disappear on orderly shutdown.
        marker = args.home / '.local/share/ares-server/versions' / module.RELEASE / 'home/gateway.pid'
        deadline = time.monotonic() + 25
        while marker.exists() and time.monotonic() < deadline:
            time.sleep(.1)
        if marker.exists():
            raise RuntimeError('owned_process_shutdown_not_confirmed')


if __name__ == '__main__':
    main()
