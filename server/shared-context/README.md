# Ares-managed shared-context server v1

**Local publication staging only. Nothing here publishes, tags, signs, installs on a live host or changes an existing Hermes installation.** The server release is separate from Android releases. Read [CONTRACT.md](CONTRACT.md) before changing the implementation.

**Combined-core hold:** parent is adding bot completion/results and coordinator continuation in a separate core lane. All hashes below and the checked-in manifest are installer-baseline proof, **not the final combined publication pin**. After parent hands off the reviewed merged core HEAD, rebuild with its explicit `--commit`, repin both manifests/client and rerun combined proofs. Do not publish the baseline candidate while this hold is open.

## Artifact identity

Release tag: `ares-shared-context-v1.0.0` (not a `v*` tag).

- Fixed runner URL: `https://github.com/rusty4444/ares/releases/download/ares-shared-context-v1.0.0/installer.py`
- Fixed full-source URL: `https://github.com/rusty4444/ares/releases/download/ares-shared-context-v1.0.0/server-source.bundle`
- Exact pins: [release-manifest.json](release-manifest.json).
- Source snapshot: `7b41c451107bdde3243aae488e904632eed0fa28`, one history-free commit with **exactly the frozen core tree**, `2810dffd882427c7acb0b4bcbad88b817239af6c`.
- Frozen input: `fc0d6d3ec186afe6fa76885fc3017574fad8ee54`. Its historical/private commits are **not** included in the source bundle.

The bundle is a **full Git source distribution**, not the old incremental relink bundle. It includes all tracked source (including tracked-but-ignored files). Packaging asserts tree equality, retains LICENSE/notices, fixes commit identity/date, disables user Git configuration and uses single-thread packing for reproducible bytes. No fake `.git`, archive provenance or plugin shim is used. `server-source.bundle` is cloned through the official installer repository stage using the pinned real source commit. Dependencies are installed only through the official venv/python-deps stages and their locked PM inputs. Stages which register services, modify shell profiles or configure providers are never invoked.

## Reproduce locally

Use Python 3.11+ with tar extraction filtering support. From this publication worktree:

```sh
CORE=/Volumes/Storage/Hermes/workspace/hermes-ares-chat-bridge
PIN=fc0d6d3ec186afe6fa76885fc3017574fad8ee54 # baseline reproduction only; parent replaces with merged HEAD
APP=/Volumes/Storage/Hermes/workspace/ares-managed-server-installer
OUT=/Users/sam.russell/.hermes/cache/scratch/ares-server-v1-reproduction
/opt/homebrew/bin/python3 server/shared-context/package.py --core "$CORE" --commit "$PIN" --output "$OUT"
/opt/homebrew/bin/python3 server/shared-context/pin_client.py --package "$OUT" --app "$APP"
```

`OUT` must not exist. `--commit` is required, validates a literal 40-hex SHA before lookup and requires that exact HEAD in the supplied source worktree; it does not hardcode fc forever. `source/` is a new private Git repository with no remotes and one source-snapshot commit. `installer.py`, `server-source.bundle`, and `manifest.json` are the three publication files. `pin_client.py` checks the actual bytes before generating Dart pins and updating the checked-in publication manifest. If installer/probe/pins change, rerun packaging and proofs; do not hand-edit a hash or overwrite an already published version.

**Verified guarded candidate directory:** `/Users/sam.russell/.hermes/cache/scratch/ares-server-v1-guarded`. Its bundle is 123090596 bytes. The checked-in manifest and client pins identify those exact bytes. A second single-thread bundle generation reproduced the same SHA256. Earlier scratch packages are superseded and must not be published.

## Support boundary

POSIX Linux/macOS, non-root SSH account, Python 3.11+, Git, Bash, Curl, CA certificates and native libraries required by the locked PM runtime. Installation is separate, under `~/.local/share/ares-server`; no provider keys, history, profiles, original origins, service state, model defaults or fallbacks are migrated. No root/sudo installation or package-manager prerequisite stage is offered.

V1 performs **fresh installation and separately consented loopback start only**. Existing/partial managed versions, unknown busy state, changed configuration/source, symlink/foreign roots and previous/uncertain activation are refused. There is no in-place update/restart/rollback/delete path: those need a future native quiescence proof. Previous versions/data are kept rather than overwritten. Embedded Android, Docker/system conversions, public/reverse-proxy listeners, VPN enrollment and automatic LAN binding are unsupported.

A disposable no-model validation home is started/stopped during staging; this does not activate the managed user's home. Activation needs a separate action/consent and earns native readiness again. Native bootstrap authentication remains in the owned server home; purpose-bound tickets are never returned in receipts or UI. New connection creation is not implemented: a safe tunnel and provider/connection setup remain separate. Sharing remains disabled. `runtime.describe` deliberately does not advertise `chat-bridge-v1` before sharing consent, so readiness validates the actual `chat.bridge.describe` protocol instead of secretly enabling sharing to make a capability string appear.

Closing the client fences later client writes and closes SSH. A previously admitted remote step may finish on its original host; it is not redirected or silently retried. Exact durable receipts and create-exclusive version/activation markers prevent a lost ACK from creating a second copy. Unknown locks/receipts require operator inspection, not deletion or automatic recovery.

## Real proof and focused tests

```sh
ARES_TEST_TMPDIR=/Users/sam.russell/.hermes/cache/scratch \
  /opt/homebrew/bin/python3 -m unittest discover -s server/shared-context -p 'test_*.py' -v

/opt/homebrew/bin/python3 server/shared-context/ssh_prove.py \
  --package "$OUT" --root /Users/sam.russell/.hermes/cache/scratch/ares-ssh-reproduction
/opt/homebrew/bin/python3 server/shared-context/activate_prove.py \
  --package "$OUT" --home /Users/sam.russell/.hermes/cache/scratch/ares-ssh-reproduction/home
```

The SSH proof generates only task-owned test keys, starts a loopback high-port sshd with a force-command fence, never reads `~/.ssh`, rejects a wrong host key, executes the actual sanctioned bootstrap and reads both real native APIs through real authentication. The activation proof independently starts the actual managed home, reads both native APIs, proves a second start is refused, then stops exactly its own PID and confirms native PID-marker cleanup.

Because publication has not happened, proof programs replace **only** the fixed GitHub asset download with the exact local candidate asset. No bootstrap subprocess, PM install or native API result is mocked. GitHub CDN availability/digest readback remains a parent publication gate.

`original_prove.py` separately extracts the actual unsupported predecessor `2e0157dd930767521e3f9ed1a7f61a7b59a0576d`, boots it without a model using only a task-created dependency environment, authenticates and observes native `chat.bridge.describe` method-not-found. After stopping it, it hashes every original file, installs/validates a separate managed runtime, and requires every original file/symlink to remain identical. It does not edit the frozen core worktree or borrow a user's credentials/environment.

`test/Dockerfile` is a disposable non-root Linux proof host, **not** a deployment image. Its Python base is digest-pinned. Linux proof requires native case-sensitive Linux storage and the locked runtime's native libraries (including libatomic1/libstdc++6 on the tested Debian host); a macOS case-insensitive shared mount can self-loop Python terminfo symlinks. Colima on this machine does not share `/Volumes/Storage`; copy this small tooling directory to scratch under `/Users` before bind mounting it, and use the task-owned native Linux proof volume for installation data. Do not reconfigure Colima shares or touch another container to run the proof. Actual Linux/macOS results and retained fixture locations are in [VERIFICATION.md](VERIFICATION.md).

## Google OAuth redistribution gate

LICENSE lines 25–32 require forks to use their **own** Google-approved OAuth client, not Nous's registered client. This exact source has no bundled Connect-with-Gemini/Google-account/solstice OAuth provider or registered Google client default in the runtime areas. Packaging audits that absence and fails closed if such defaults/provider packages appear. Unit tests demonstrate rejection. Google API-key/Vertex support is not Connect-with-Gemini OAuth approval. A future OAuth provider needs a separate audited own-client policy; no OAuth apps, credentials or existing user login state are provisioned or copied here. All original notices remain byte-identical in the source tree.

## Parent-only finalization

1. Take the parent's reviewed merged core SHA/worktree (including group completion/results and coordinator continuation), then repackage with `--commit`, run `pin_client.py` to update both publication/client pins, and rerun real installer/native plus combined group tests. Baseline fc proof is not final combined publication approval. Inspect the two local commits/worktrees and run the combined/full client gates; no new review/delegation ceremony is required by this tooling.
2. Publish the exact history-free snapshot/source artifact and the three candidate files to `rusty4444/ares`, under `ares-shared-context-v1.0.0`, **`make_latest=false`**. Optionally make the exact snapshot commit browsable under a separate server-prefixed source ref; never upload private core history.
3. Use no `v*` tag and do not invoke the old Android release workflow. Do not publish Android/store artifacts. Publication requires a fresh human approval turn under current tool policy; no remote write has been attempted here.
4. Fetch the exact published runner/source URLs, check size/digests and bundle source commit, and read back release metadata to verify `make_latest=false`. Only then claim published availability.
5. Parent builds/signs/delivers the private **60444** APK from the app worktree after full-suite gates. Preserve 6043/6042 history, Windows 5.3.1.0 and all existing payload/dependency/signing pins. No live server install is part of publication.
