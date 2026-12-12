"""Authenticated no-model probe executed on the newly installed interpreter."""
import asyncio
import json
import os
from pathlib import Path
import socket
import signal
import subprocess
import sys
import time
from urllib.parse import urlsplit
from websockets.asyncio.client import connect


def control(home, verb, params=None):
    pointer = home / 'gateway.sock.path'
    location = pointer.read_text().strip() if pointer.exists() else str(home / 'gateway.sock')
    with socket.socket(socket.AF_UNIX) as peer:
        peer.settimeout(2)
        peer.connect(location)
        peer.sendall(json.dumps({'protocol': 1, 'id': 1, 'verb': verb, 'params': params or {}}).encode() + b'\n')
        with peer.makefile('rb') as stream:
            reply = json.loads(stream.readline())
    if not reply.get('ok'):
        raise RuntimeError('control_refused')
    return reply['result']


async def verify(home, desc):
    address = urlsplit(desc['api_origin'])
    if address.scheme != 'http' or address.hostname not in ('127.0.0.1', '::1') or address.username or address.password or not address.port:
        raise RuntimeError('non_loopback_listener_refused')
    grant = control(home, 'session-ticket', {'profile_id': str(home),
        'instance_id': desc['instance_id'], 'purpose': 'interactive', 'scope': 'host'})
    async with connect(desc['api_origin'].replace('http:', 'ws:') + '/api/ws',
        subprotocols=['hermes-gateway-v1', 'hermes-gateway-ticket.' + grant['ticket']]) as ws:
        async def rpc(method, **params):
            await ws.send(json.dumps({'jsonrpc': '2.0', 'id': method, 'method': method, 'params': params}))
            async with asyncio.timeout(30):
                while True:
                    reply = json.loads(await ws.recv())
                    if reply.get('id') == method:
                        if 'error' in reply:
                            raise RuntimeError('native_readback_failed')
                        return reply['result']
        runtime = await rpc('runtime.describe')
        if (not isinstance(runtime.get('capabilities'), list) or
                runtime.get('instance_id') != desc['instance_id'] or
                runtime.get('profile_id') != str(home) or
                runtime.get('authority_epoch') != desc['authority_epoch'] or
                desc['authority_epoch'] <= 0):
            raise RuntimeError('runtime_contract_missing')
        session = await rpc('session.create', request_id='ares-installer-validation', source='cli', toolsets=[])
        bridge = await rpc('chat.bridge.describe', session_id=session['session_id'], protocol=1)
        if bridge.get('protocol') != 1 or bridge.get('value', {}).get('enabled') is not False:
            raise RuntimeError('sharing_not_disabled')
        return {'runtime_describe': True, 'chat_bridge_describe': True,
                'sharing_enabled': False, 'instance_id': desc['instance_id'],
                'api_origin': desc['api_origin']}


def probe_timeout(signum, frame):
    raise TimeoutError('native_probe_deadline')


def main():
    signal.signal(signal.SIGALRM, probe_timeout)
    signal.signal(signal.SIGTERM, probe_timeout)
    signal.alarm(150)
    home = Path(os.environ['HERMES_HOME'])
    keep = sys.argv[1] == 'start'
    process = None
    try:
        with (home.parent / ('start.log' if keep else 'validation.log')).open('ab') as log:
            process = subprocess.Popen([sys.executable, '-m', 'gateway.run'], stdin=subprocess.DEVNULL,
                stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        deadline = time.monotonic() + 90
        desc = {}
        while process.poll() is None and time.monotonic() < deadline:
            try:
                desc = control(home, 'identify')
                if desc.get('state') == 'ready':
                    break
            except (OSError, ValueError, RuntimeError):
                pass
            time.sleep(.1)
        if desc.get('state') != 'ready':
            raise RuntimeError('runtime_not_ready')
        result = asyncio.run(verify(home, desc))
        if keep:
            result['pid'] = process.pid
        print(json.dumps(result))
    finally:
        signal.alarm(0)
        # A readback failure never leaves an unverified listener behind.
        if process is not None and (not keep or sys.exc_info()[0] is not None):
            process.terminate()
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=10)


if __name__ == '__main__':
    main()
