# SSD Alerts guide

## Build from Terminal

Requires macOS 14 or later and Xcode 16 or later with its command-line tools selected. No Xcode project or account is needed for a local build.
Quit the old copy before rebuilding. Opening the bundle again won't replace a running process.

```sh
make check
open "build/SSD Alerts.app"
```

- `make` builds the universal Apple silicon / Intel app with a local ad-hoc signature.
- `make test` runs the checks with synthetic counters. It does not request notification permission or send alerts.
- `make check` runs the tests and builds the app.
- `make test-package` verifies an isolated rebuild over stale resources and a local ZIP round trip. It does not contact Apple.
- `make probe` checks drive discovery and reads live counters twice without writing test data to the drives.

## Use

Allow notifications on first launch. Select a drive and use the gear to enable or adjust its rolling limits in decimal GB. The login item is optional. Click a total to chart the last hour, 24 hours or seven days. Hover to inspect a bar.

When any connected drive exceeds a limit, the menu bar drive turns orange and shows an exclamation mark. New crossings on the same drive in one reading share one local notification and a short two-note chime. Click the notification to inspect the drive. A rule rearms at 90% of its limit or below. The chime respects macOS notification settings, mute and Focus. The icon still works when notifications are silenced.

If macOS rejects a request, the app retries on a later poll while that limit is still exceeded. It waits five minutes between checks when notifications are disabled. Once Notification Center accepts a request, the app doesn't resend it even if macOS suppresses its presentation or sound.

## Measurements and privacy

- One timer reads the macOS block driver's cumulative write counter about every 30 seconds. These are drive-level writes, not remaining SSD life, physical flash wear or per-process measurements. Limits warn; they don't stop writes.
- With a one- or five-minute limit on a readable drive, the app requests timely background execution without preventing system sleep. Timers aren't real-time guarantees.
- Each supported writable physical drive is counted once. Disk images and known rotational drives are excluded. Some USB adapters don't report media type; these devices may appear as generic drives.
- The first reading is a baseline. Short intervals are approximate. After sleep or interruption, a long increment is included only in windows that contain it in full. Grey marks indicate incomplete intervals, not zero writes. The total can include writes that cannot be allocated to a specific bar. A counter reset starts a new baseline.
- Windows use the Mac's clock. A large forward clock change can expire older readings; a backward change discards readings now in the future.
- Settings stay in local preferences. Up to seven days of time and write data per drive are held in memory and checkpointed under `~/Library/Application Support/SSDAlerts/` when changed, normally every 15 minutes, on alert-state changes and at shutdown. Keys use one-way digests rather than raw drive identifiers. Without a unique device identity, settings and data are connection-only.
- No filenames, file contents or process activity are collected. The app does not transmit monitoring data.
- Missing or placeholder media IDs fall back to a usable serial. If two connected drives report the same identity, its digest is remembered and both drives use connection-only settings. Adapters reporting identical plausible IDs cannot always be distinguished if never connected together.

## Notarized distribution

`make notarize` performs a fresh universal build, signs with Developer ID and hardened runtime, submits the app archive to Apple, checks acceptance, staples the ticket and verifies the exported `build/SSD-Alerts.zip`. This command contacts Apple; it does not publish to GitHub.

Set `SIGN_IDENTITY` to a Developer ID Application certificate fingerprint or name and `NOTARY_PROFILE` to a preconfigured `notarytool` Keychain profile in your shell. Keep credentials outside the repository. A distributed Developer ID signature identifies the certificate holder. See [Apple's notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow).
