# Installer baseline verification / combined-core handoff

## Status and scope

Installer/app source implemented and exercised, **not published or signed**. The new parent-owned bot completion/results + coordinator-continuation core lane must be merged and handed off before final server pins are chosen. Current candidate/manifest/client constants are **baseline evidence only**; do not publish them as the combined feature release. The repackager now requires `--commit <literal reviewed 40-hex HEAD>`, accepts the parent's separately prepared merged worktree, asserts exact source-tree equality and strips history. `pin_client.py` checks artifact bytes and updates both the publication manifest and formatted client pins. This is a local deterministic finalization path, not arbitrary remote-host refs/commands.

## Baseline artifacts actually verified

- Package directory: `/Users/sam.russell/.hermes/cache/scratch/ares-server-v1-guarded`.
- Frozen baseline input: fc0d6d3ec186afe6fa76885fc3017574fad8ee54.
- One-commit snapshot: 7b41c451107bdde3243aae488e904632eed0fa28.
- Snapshot tree and frozen input tree both: 2810dffd882427c7acb0b4bcbad88b817239af6c.
- Runner SHA256: 18a5080d83647c80e631150af26e3b15a862703ab9ba6549773702b167395b6d.
- Full source bundle SHA256: 541a496c5a069ad767459cf14e5eb8fbb7db5f10fa677118ff2ce7c54ec0a4e0; exact size 123090596 bytes.
- Official installer SHA256: 834210f073bf44b46d7831cb909287a5582de9dcad322c76e8fd7a70339faa39.
- Locked PM and uv digests are in `release-manifest.json`.
- Full second packaging run using the new explicit `--commit` CLI produced byte-identical runner and manifest: `/Users/sam.russell/.hermes/cache/scratch/ares-server-v1-repin-proof`.
- Single-thread Git repacking independently reproduced the bundle hash. Staging source has one commit and no remotes. An early packaging draft omitted tracked-but-ignored source; that was fixed with force-add plus mandatory tree equality. Only the 7b41… exact-tree snapshot is current baseline evidence.

## Real execution

### macOS arm64, SSH and native activation

`ssh_prove.py --package .../ares-server-v1-guarded --root .../ares-server-v1-guarded-ssh` passed. It used a task-owned loopback high-port sshd, generated test keys and force-command confinement. Wrong host key was rejected. The real official installer stages, locked PM/runtime/dependencies and both authenticated native APIs passed. Stage receipt action: `14c886e9-ff38-4d7f-afa1-ae0ef1f5021c`.

`activate_prove.py` then passed on that task-owned managed home: real `runtime.describe` identity/profile/epoch matching, native `chat.bridge.describe` protocol 1, sharing disabled, loopback origin. Action `b3c3b520-cdbf-4185-bf0a-0dd91377e15a`. A second start was refused; the proof stopped exactly its owned process and confirmed native PID-marker cleanup. The final guard refuses **any** earlier version entry (not just the current release) and refuses activation beside another version, so V1 never assumes an unknown earlier runtime is idle.

### Actual unsupported predecessor preserved

`original_prove.py` extracted the real predecessor 2e0157dd930767521e3f9ed1a7f61a7b59a0576d, started it without any model using a task-created dependency environment, authenticated native runtime.describe, and observed `chat.bridge.describe` method-not-found. After stopping it, a separate full-source managed install and native validation succeeded. Every one of 32700 original files/symlinks stayed byte-for-byte identical. Evidence: `/Users/sam.russell/.hermes/cache/scratch/ares-server-v1-release-proof/proof.json`.

That original-preservation run uses the exact same 7b41… core tree. The final candidate runner additionally enforces exact source download size and reports outer refusals more clearly; the candidate's real SSH/activation proof covers those newer runner bytes.

### Linux aarch64, native filesystem

Real non-root Linux bootstrap + native validation passed in the disposable `ares-managed-installer-proof:local` image, from digest-pinned Python base, with required Git/Curl/CA/Bash/libatomic1/libstdc++6 prerequisites. The installer itself ran as UID 501, not root, and performed no prerequisite elevation. A task-owned native Linux Docker volume was used, `ares-managed-installer-proof-v1-native`; no existing container/volume was changed.

Stage action `fabae618-7b40-4b2a-810a-5adf45c4db34` was `staged` with both authenticated APIs true and original sentinel retained. Separate real Linux activation passed with action `0684a3cf-0c8e-4cb1-933d-6311169edff2`, loopback `http://127.0.0.1:52277`, sharing false, duplicate start refused and owned process cleanup confirmed. No host port was published.

Qualification: initial minimal Linux image lacked libatomic1, and a macOS case-insensitive bind mount caused the pinned Python terminfo symlinks to self-loop. The production installer correctly refused with no readiness claim. The proof image gained explicit prerequisites, and a fresh native Linux volume fixed the filesystem issue. No frozen core/PM patch or raw-pip workaround was made. Linux hosts therefore need their native filesystem and the pinned runtime's native libraries; Docker conversion remains unsupported. The retained failed fixture is `/Users/sam.russell/.hermes/cache/scratch/ares-server-v1-linux-proof`. Do not reuse/delete its partial version as a retry strategy.

### Download/publication qualification

All real installer proofs substitute **only** the not-yet-published fixed source URL with its exact local candidate bundle. No bootstrap subprocess, source/core API or native authentication result is mocked. The real sshd proof authenticates the CLI with generated task-owned keys; the production Dart password-SSH path is covered by typed-channel/lifecycle unit tests and reused host-key primitives, not an Android-to-sshd password smoke. Parent native APK/device smoke remains a gate. Parent must still publish the final **combined** bytes and fetch/read back the fixed GitHub assets, digests, source commit and release `make_latest=false` metadata. No remote write was attempted.

## Focused tests

- `ARES_TEST_TMPDIR=.../scratch /opt/homebrew/bin/python3 -m unittest discover -s server/shared-context -p 'test_*.py' -v`: **19 passed**. Includes real clone/wrong source ref, digest, download, foreign/symlink/permissions, unknown busy/partial/activation, exact receipts, literal source-pin validation and OAuth redistribution gates.
- `flutter test --no-pub` across managed installer, release identity, What's New, shared bridge UI/l10n/service/edges: **54 passed**.
- Host operations screen/localization plus l10n placeholders: **10 passed**. Existing strong assertions were retained; the long managed-install explanation moved below normal host diagnostics to preserve their visibility.
- `python3 -m unittest scripts.test_release_candidate_materials scripts.test_check_readme_release_window`: **11 passed** after synchronizing current 6044 store-note surfaces; old 6043/6042 notes remain intact.
- Fatal-info analysis of all changed functional Dart and installer tests: **no issues**.
- All 14 ARBs source-order/ICU placeholder check passed; generated translations are committed. Existing unrelated Russian/Ukrainian ICU warnings persist.
- Python compilation and both worktree `git diff --check` passed.

## Final parent gates / no hidden completion claims

1. Parent supplies reviewed merged new core SHA/worktree, including the new group completion/results/continuation behavior. Repackage with required `--commit`; run `pin_client.py` for both manifests/client pins; rerun real bootstrap/native and combined group tests.
2. Parent full app/core suites and native build/signing for private full **60444** (splits 60441/42/43). Windows 5.3.1.0, dependencies, signer and existing runtime payload pins are unchanged by this lane.
3. Parent server publication only, under `ares-shared-context-v1.0.0`, `make_latest=false`, not `v*`; no Android/store publish or live install. Tool policy requires a fresh human approval turn before remote publication.
4. Read back published metadata/assets/source identity before claiming availability. Current baseline fc pins must not silently survive this finalization.

V1's deliberate limits remain fresh installation + separately consented authenticated loopback start; no in-place updates/restarts/rollback/deletion without native quiescence proof, no automatic new endpoint/tunnel/provider/history migration and no public listener. Existing versions/data/connections remain intact. Connect-with-Gemini OAuth is not bundled and packaging fails closed on registered Google client defaults; no OAuth app or real credential was created.
