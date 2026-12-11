# Tailscale first-setup intake — scope extension required

Root: `/Volumes/Storage/Hermes/workspace/ares-h1-parity/lanes/tailscale-initial-setup`
Branch: `feat/tailscale-initial-setup`
Examined production source: `16844f28cb0157f769a375586d90d6e37fdbdc20`

## Outcome

**Not implemented. Do not ship this as functional onboarding.** No production files were changed, no real registration attempted, no account or device touched. Existing ownership constraints block the actual bootstrap boundary; adding only the choice would be a nonfunctional switch.

## Verified RED acceptance

`flutter pub get --offline` succeeded (initial worktree had no `.dart_tool/package_config.json`). Tracked lockfile and generated localization files remain unchanged.

`flutter test --no-pub artifacts/tailscale-onboarding/initial_setup_red_test.dart --reporter expanded`

Result: **0 passed, 1 failed**, specifically the expected missing `Embedded Tailscale` option. The preceding empty-saved-connections and existing Cloudflare-label assertions passed. This probe deliberately lives outside `test/` so default suites are not broken by an unimplemented acceptance criterion. It is an actual ConnectScreen widget, not a model-only assertion.

## Required ownership extension (please assign before resuming implementation)

1. `lib/core/services/connection_manager.dart`:
   - `saveSingleLoginConnection` currently generates the first connection ID inside its transaction (lines 705–732), with no provisional owner ID or `isCurrent` guard. A bootstrap node cannot retain its owner through this save.
   - Add a narrow transactional bootstrap commit API with reserved random owner ID, canonical URL collision rejection, tailnet-enabled metadata + existing secure settings atomically persisted, and caller ownership checks before side effects and commit. Do not overwrite an existing canonical URL owner. Roll back only staged owner state on failure/cancellation.
   - Preserve tailnet marker when saving another profile; current constructor path does not copy it.
2. `lib/core/services/tailnet_node.dart` (actual file; there is no `tailnet_node_service.dart`):
   - Add a provisional-owner lease/handoff boundary and scoped cancellation. `start` already has held-start invalidation and rejects another running owner; use it rather than `TailnetRuntime.start`, which can close a different active owner.
   - Derive private per-connection state directory. Current line 86 passes the common `_stateDirectory` unchanged to the backend; Go tsnet uses it directly as `Server.Dir`. A new enrollment must not reuse another configured node identity.
   - Clear staged auth key after successful native enrollment; keep detailed settings in the existing `TailnetSettingsStore`, never another credential namespace. Preserve the same node, owner ID, and authenticated proxy at handoff.
   - Cancellation while native start is held must invalidate synchronously; do not permit replacement lease until its late close drains. Never logout/delete a previously configured node as provisional cleanup.
3. `lib/core/services/hermes_sign_in.dart` **also needed, not in the original optional extension list**:
   - `GatewayProbe({this._client, ...})` and `HermesSignIn({this._client})` expose only private named client injection (lines 724 and 919), inaccessible from connect/new onboarding library. Production `signInHttpClient` uses the direct factory (line 704).
   - Add a public optional connection-scoped client factory parameter, defaulting to the unchanged direct behavior, with explicit client close ownership. Probe and password/token auth must use the lease's allowlisted `TlsClientFactory`; otherwise first registration still probes or sends gateway credentials over direct networking.
   - Do not use global `HttpOverrides`, a proxy server, request rewriting, duplicate sign-in implementations, or direct fallback to avoid this API change.
4. `lib/core/services/tailnet_runtime.dart` only if needed to expose availability/lease acquisition through the established runtime. Existing `service` and `nativeSupportPresent` getters may suffice. Do not change native packaging/build flags here; native writer owns those.

## Once granted

Implement new onboarding lease/service + widget and wire ConnectScreen choice next to Cloudflare in the same Wrap. Use existing translated `tailnet_*`, connect, and Cloudflare strings; no new localization keys appear necessary. Option opens truthful unavailable explanation when native probe failed or support absent. On supported builds show key (obscured, suggestions/autocorrect disabled), optional Headscale URL/hostname, ephemeral setting, and ACL guidance. Only explicit Connect starts native enrollment. Register before status probe, use same lease for password/token sign-in, and commit only after gateway auth succeeds. Browser sign-in remains unavailable for the embedded path under current runtime contract; existing normal/direct/browser flow must remain unchanged.

Add operation/route epochs around probe/auth/save and cancellation on back, mode switch, dispose, URL change, and connection-manager owner change. Tests need held enrollment/probe/auth/credential writes; stale callbacks must neither save nor hand off, and cleanup must never affect an unrelated running owner. Injected fake backends are contract evidence, not live registration.

## Limits

No GREEN implementation, analyze result, cancellation/security suite, or requested PNG captures exists yet. No claims of native support or real Tailnet enrollment. No production source, ARB, build, signing, version, preferences, or settings-lane changes. Existing localization generation emitted pre-existing Russian/Ukrainian ICU and Swift Package Manager warnings during pub get; no tracked outputs changed.
