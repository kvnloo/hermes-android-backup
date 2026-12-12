# Combined server release verification

This supersedes the installer-baseline hold in `VERIFICATION.md`. The release combines the shared-context API with group delegation reporting/coordinator return.

## Exact source and assets

- Reviewed input: `2527abef2e6afafd396fe144e8ee436dd21dbd39`.
- History-free source snapshot: `9cb44d3556b9223c887d8a091f5eb8b2d8d7502d`; tree equality is checked against the reviewed input.
- Full source bundle: 123,095,014 bytes; SHA-256 `c990d7cdb5fc3b9e1ca451465dd2a71b1cb53bfade5c286225421202123d31ce`.
- Installer runner SHA-256: `5927fc4ae8dfc6a9c5c92a1ddb2eb3e10ab8f2ebd753571ad01d4684d9ac5059`.
- Dependency/installer hashes and fixed download URLs are in `release-manifest.json`. Original licence and fork notices remain intact; registered Google-client defaults are refused by packaging.

## Independently exercised

- Combined native/server regression gate: **748 passed, 71 files, zero failures**. Includes the complete previous shared-context/authority gate plus lead-return, room execution, ordinary API delegation and process-notification regressions.
- Both reported continuation gaps were proved red: worker completion settled the discussion without returning to the lead; room members advertised a later asynchronous consumer they did not have.
- Real room supervisor/store integration, with scripted model results, drives Ares → Hera → Ares from one human request and no client transport. No paid inference is claimed.
- Real task-owned SSH bootstrap with generated test keys: wrong key refused, full pinned source/dependencies installed, authenticated `runtime.describe` and `chat.bridge.describe` passed.
- Separately consented activation/readback passed; sharing remained disabled. A duplicate start was refused and the exact owned native process shut down cleanly.
- During unpublished-package testing, only the fixed source download was substituted with its exact local bundle. Bootstrap, source, dependency installation and native APIs were real. Public CDN/readback is a separate publication gate.

## Browser plugin 1.0.1

The companion dashboard-only plugin is included at `hermes_plugins/ares_browser_view`. It fixes the old element-centre click fallback; client trackpad controls are in the updated APK. In an isolated real Camofox instance, a requested `(80, 90)` reached `(340, 160)` on the baseline and `(80, 90)` with the correction. Unsupported iframe points are refused. The default browser service and user browser sessions were not modified.

The compatibility path dispatches exact-point DOM events; it is not a promise of every native pointer capability. Existing plugin scans, profile ownership and explicit user control remain required. Upgrading an installed older plugin uses the existing server plugin-management/consent workflow, not an automatic scan bypass.

## Deliberate limits

Fresh separate managed installation and authenticated loopback activation only. Existing Hermes code, origins, configuration, profiles and services are not converted. No automatic history/provider migration or connection enrollment. Phone use needs safe tunnel/connection/provider setup. Unknown/busy/previous installations and unproved update/restart/rollback remain refused. Publication is a server-prefixed non-latest release, not an Android/store release or a live-host deployment.
