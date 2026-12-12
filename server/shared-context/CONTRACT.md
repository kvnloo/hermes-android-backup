# Ares-managed shared-context installer v1

Release: `ares-shared-context-v1.0.0`, separate from APK releases. Publication is a parent-owned gate, not performed by this tooling.

## Support and authority

POSIX Linux/macOS, non-root SSH account, Python 3.11+, git, bash, curl and sanctioned Hermes PM bootstrap. Embedded Android, Docker/system installs, public listeners and reverse proxies are unsupported. A verified SSH SHA256 host fingerprint and explicit install consent are mandatory. The installer owns only `$HOME/.local/share/ares-server`; refuse symlinks, foreign contents, unknown receipts and concurrent operations. No sudo, stock-root updates, provider/history/config migration or service registration. A new private home requires separate provider setup. Existing endpoints remain selectable; the new session is not the original chat.

## Transaction

Freeze host/account/fingerprint/release/action at admission. Each remote mutation requires a live admission fence after each await. Actions are UUIDs and durable receipts are create-exclusive. A lost response is **unknown**, never retried with a new action automatically. Read the exact receipt before any further action. State: admitted -> staging -> staged (not ready); failed/unknown never imply compatibility. Activation is a separate explicit action and consent; v1 defaults to loopback and does not register an endpoint automatically. Update/rollback must refuse unknown busy state, not guess from a process exit.

Versioned sources and homes are private, isolated from stock installs. Source is an audited history-free snapshot of an explicitly reviewed core HEAD (installer baseline fc0d6d3ec186afe6fa76885fc3017574fad8ee54; final combined release waits for the parent's new merged core SHA), with exact source commit, installer and lock hashes pinned by deterministic packaging. The local packager requires a validated literal `--commit` matching the supplied worktree HEAD; the deployed client still accepts only its generated fixed release pin. Only fixed `rusty4444/ares` immutable publication URLs are accepted. No arbitrary remote URL/ref/command/prefix. Official stages are `repository`, `venv`, `python-deps`, `config`; skip products/setup/gateway/complete to avoid user command/service/profile changes. Bootstrap uses isolated HOME, HERMES_HOME, HERMES_RUNTIME_DIR and XDG paths. No raw pip/uv mutation.

## Results and readiness

JSON result schema 1: `{action, release, state, reason?}`; receipts contain no credentials or subprocess output. A staged receipt is not ready. Only actual authenticated `runtime.describe` and `chat.bridge.describe` readbacks may establish readiness after separately consented start. Sharing remains disabled until native consent. Token delivery must use existing client secret storage, never receipts/logs/UI. If safe activation cannot be proven, expose staged/restart-required, not ready or connected.

## Acceptance gates

Real fresh-home official bootstrap and authenticated native API proof without models; original sentinel tree unchanged. Refuse digest/ref mismatch, key mismatch, stale/disposed UI, foreign/symlink prefixes, concurrent/unknown/busy state, failed downloads and unconsented activation. No automatic retry/start or endpoint relink. Focused Python, Dart service/widget/l10n/version tests and fatal-info analysis, diff check. Parent owns full suite, signing, release/source publication and immutable-pin finalization.
