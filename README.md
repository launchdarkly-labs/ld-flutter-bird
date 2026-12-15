# Flappy LD — LaunchDarkly Flutter SDK demo

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)

> **LaunchDarkly Labs**
> This repository is maintained by **LaunchDarkly Labs**. While we try to keep it up to date, it is **not** officially supported by LaunchDarkly. For officially supported SDKs and tools, visit [launchdarkly.com](https://launchdarkly.com/?utm_source=github&utm_medium=sample_repo&utm_campaign=devrel&utm_term=growth&utm_content=ld_flutter_bird).

Tap to flap. Everything about the game is driven by LaunchDarkly flags.

Run: `cp env.example.json env.local.json`, fill in your environment's mobile key (iOS/Android/macOS) and
client-side ID (web) from LaunchDarkly → Account settings → Projects → Environments, then
`flutter run -d macos --dart-define-from-file=env.local.json` (or `chrome`, an iOS/Android device).
`env.local.json` is git-ignored; use a second file (e.g. `env.test.json`) to point at another environment.

LD project: `flutter-flappy-demo` (Production + Test). Re-provision with `LD_API_TOKEN=... python3 tools/setup_ld.py`.

| SDK feature | Where |
|---|---|
| bool / number / string / JSON variations | `ld_service.dart` `refresh()` (gravity, pipe-gap, game-speed, bird-skin, game-theme, enable-powerups, show-debug-hud) |
| `*VariationDetail` + evaluation reasons | debug HUD (flag `show-debug-hud`) |
| Streaming real-time updates (`flagChanges`) | toggle a flag in the dashboard, game changes live |
| `dataSourceStatusChanges` | HUD line "SDK: valid · streaming" |
| Multi-context (user + device), anonymous context, all-attributes-private | `_buildContext()` |
| `AutoEnvAttributes.enabled` | `LDConfig` |
| `identify()` at runtime | Settings → Player: Guest / Alice / Bea demo users, or **Custom** (your own leaderboard name; Beta switch → beta rule → blue bird, hard gap; iOS device rule → Night theme). Only Custom scores hit the leaderboard |
| Targeting rules, fallthrough | set up by `tools/setup_ld.py` |
| `track()` custom events + metric values | `flap`, `game-start`, `game-over`, `score` (metrics created for Experimentation) |
| `flush()`, flush interval | settings sheet / `EventsConfig` |
| `offline`, polling vs streaming, allAttributesPrivate | settings sheet |
| Evaluation `Hook` | `EvalLogHook` |
| Flag cache persistence (`PersistenceConfig`) | `LDConfig` |
| `allFlags()` | settings sheet |
Note: pubspec pins connectivity_plus ^6.1.0 (7.x needs a newer Xcode SDK).

## Leaderboard server (`server/`)

```
cd server && npm install && npm test
LD_SDK_KEY=sdk-... CORS_ORIGINS=https://bird.imadethis.site npm start   # :8787
flutter run -d macos --dart-define=LEADERBOARD_URL=http://localhost:8787
```
(Android emulator: `http://10.0.2.2:8787`.) Env: `PORT`, `HOST`, `DATA_FILE`, `SERVER_SECRET` (>=32 chars; auto-generated otherwise), `TRUST_PROXY=1` behind Cloudflare, `LD_SDK_KEY`, `KILLSWITCH=1` (force off locally).

**Security model** — a client-side game can't be *proven*, so the server makes cheating costly and impersonation impossible:
players claim a unique name and get a random secret (stored only as a SHA-256 hash); each run is *started* on the server and gets an HMAC-signed, single-use token with the server's own start time; on finish the score is checked against server-measured elapsed time (pipes 250px apart, speed ≤ `MAX_GAME_SPEED`) and flap count; plus strict validation, 2KB body cap, per-IP/per-player rate limits, CORS allow-list, security headers, constant-time comparisons. Not covered: a determined cheater who plays "slowly" with a bot. Server-side replay verification would be the next step.

**Kill switch** — flag `leaderboard-killswitch` (`true` = off; created by `tools/setup_ld.py`). The app hides/stops the leaderboard when it's on, and the server independently returns `503 {"error":"leaderboard_disabled"}` + `Retry-After: 30` on every `/v1` route. To see the server enforce it against a misbehaving client: flip the flag on, then in Settings enable **Simulate client ignoring kill switch** and play — the app keeps calling, the server keeps refusing (shown in the leaderboard sheet), nothing is recorded. Covered in `server.test.js`.

## License

**Apache License 2.0** — see the [`LICENSE`](LICENSE) file.
