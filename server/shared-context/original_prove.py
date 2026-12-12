#!/usr/bin/env python3
"""Unsupported real predecessor stays byte-identical across a managed install."""
import argparse
import asyncio
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tarfile
import time
from unittest.mock import patch
import uuid

BASE_CORE = '2e0157dd930767521e3f9ed1a7f61a7b59a0576d'


def load(file):
    spec = importlib.util.spec_from_file_location('runner', file)
    assert spec and spec.loader
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


def fingerprint(root):
    result = {}
    for file in sorted(root.rglob('*')):
        if file.is_symlink():
            result[str(file.relative_to(root))] = ['symlink', os.readlink(file)]
        elif file.is_file():
            result[str(file.relative_to(root))] = hashlib.sha256(file.read_bytes()).hexdigest()
    return result


# Executed using only the task-created dependency environment, never a user's Python environment.
ORIGINAL_PROBE = '''
import asyncio,json,os,sys
from pathlib import Path
sys.path.insert(0,os.environ['ARES_PROBE_TOOLS'])
from probe import control
from websockets.asyncio.client import connect
async def check(desc):
 home=Path(os.environ['HERMES_HOME'])
 grant=control(home,'session-ticket',{'profile_id':str(home),'instance_id':desc['instance_id'],'purpose':'interactive','scope':'host'})
 async with connect(desc['api_origin'].replace('http:','ws:')+'/api/ws',subprotocols=['hermes-gateway-v1','hermes-gateway-ticket.'+grant['ticket']]) as ws:
  async def rpc(method,**params):
   await ws.send(json.dumps({'jsonrpc':'2.0','id':method,'method':method,'params':params}))
   async with asyncio.timeout(20):
    while True:
     answer=json.loads(await ws.recv())
     if answer.get('id')==method:return answer
  runtime=await rpc('runtime.describe')
  assert 'chat-bridge-v1' not in runtime['result']['capabilities']
  bridge=await rpc('chat.bridge.describe',protocol=1,session_id='missing')
  assert bridge['error']['code']==-32601,bridge
  return {'unsupported_runtime_describe':True,'bridge_method_not_found':True}
import subprocess,time
home=Path(os.environ['HERMES_HOME'])
with (home.parent/'original.log').open('wb') as log:
 child=subprocess.Popen([sys.executable,'-m','gateway.run'],stdin=subprocess.DEVNULL,stdout=log,stderr=log)
 try:
  deadline=time.monotonic()+60
  while child.poll() is None and time.monotonic()<deadline:
   try:
    desc=control(home,'identify')
    if desc.get('state')=='ready':break
   except (OSError,ValueError,RuntimeError):pass
   time.sleep(.1)
  assert desc['state']=='ready'
  print(json.dumps(asyncio.run(check(desc))))
 finally:
  child.terminate()
  try:child.wait(timeout=25)
  except subprocess.TimeoutExpired:child.kill();child.wait(timeout=10)
'''


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--core', type=Path, required=True)
    p.add_argument('--package', type=Path, required=True)
    p.add_argument('--installed-version', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    args = p.parse_args()
    output = args.output.resolve()
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    original = output / 'original'
    source = original / 'core'
    source.mkdir(parents=True, mode=0o700)
    archive = subprocess.check_output(['git', '-C', str(args.core), 'archive', BASE_CORE])
    with tarfile.open(fileobj=io.BytesIO(archive)) as tf:
        tf.extractall(source, filter='data')
    module = load(args.package / 'installer.py')
    env = module.environment(args.installed_version.resolve())
    installed_core = args.installed_version / 'core'
    python = subprocess.check_output([sys.executable, '-c',
        'from pathlib import Path; from pm.environments import project_python; print(project_python(Path.cwd()))'],
        cwd=installed_core, env=env, text=True).strip()
    state = original / 'state'
    state.mkdir(mode=0o700)
    user = original / 'user'
    user.mkdir(mode=0o700)
    (state / 'config.yaml').write_text('{"gateway":{"multiplex_profiles":true},"platform_toolsets":{"cli":[]}}')
    (state / '.env').write_text('')
    env.update(HOME=str(user), USERPROFILE=str(user), HERMES_HOME=str(state),
        HERMES_INSTALL_STATE_DIR=str(original / 'launch-state'),
        ARES_PROBE_TOOLS=str(Path(__file__).resolve().parent))
    original_result = subprocess.run([python, '-c', ORIGINAL_PROBE], cwd=source, env=env,
        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    (output / 'original-probe-diagnostic.log').write_text(original_result.stderr)
    if original_result.returncode:
        raise RuntimeError('real_predecessor_probe_failed')
    predecessor = json.loads(original_result.stdout.strip().splitlines()[-1])
    before = fingerprint(original)
    managed_home = output / 'managed-account'
    managed_home.mkdir(mode=0o700)
    action = str(uuid.uuid4())
    def fixture(url, timeout):
        assert url == module.BASE + '/server-source.bundle'
        return (args.package / 'server-source.bundle').open('rb')
    with patch.object(module.urllib.request, 'urlopen', fixture):
        receipt = module.execute(managed_home, action, 'stage', module.PINS)
    if receipt.get('state') != 'staged':
        raise RuntimeError(receipt)
    after = fingerprint(original)
    assert before == after, [name for name in set(before) | set(after) if before.get(name) != after.get(name)]
    result = {'predecessor': predecessor, 'original_preserved_byte_for_byte': True,
        'original_file_count': len(before), 'managed_receipt': receipt,
        'download_fixture': 'unpublished fixed release asset served from local package; all bootstrap subprocesses and native APIs real'}
    (output / 'proof.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))


if __name__ == '__main__':
    main()
