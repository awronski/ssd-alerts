# SSD Alerts guide

## Build from Terminal

Requires macOS 14 or later and Xcode 16 or later with its command-line tools selected. The macOS SDK must include `NVMeSMARTLibExternal.h`; the build fails rather than silently disabling Automatic. No Xcode project or account is needed for a local build.
Quit the old copy before rebuilding. Opening the bundle again won't replace a running process.

```sh
make check
open "build/SSD Alerts.app"
```

- `make` builds the universal Apple silicon / Intel app with a local ad-hoc signature.
- `make test` runs the checks with synthetic counters. It does not request notification permission or send alerts.
- `make check` runs the tests and builds the app.
- `make test-package` verifies an isolated rebuild over stale resources and a local ZIP round trip. It does not contact Apple.
- `make probe` reads live write counters twice and checks two consecutive SMART reads on each drive that advertises NVMe SMART. It reports when there is no supported drive to test. It does not generate test writes.

## Use

Allow notifications on first launch. Select a drive, open the gear and choose a mode. The login item is optional. Click a total to chart the last hour, 24 hours or seven days. Hover to inspect a bar.

- **Fixed** (default): enter rolling limits in decimal GB. Leave a field blank to disable that alert. Clearing all fields keeps the charts running. Existing installations keep their limits. For an ambiguous entry such as `1,500`, select the intended amount before saving. Unchanged saved values need no confirmation.
- **Automatic**: choose 1–15 more years and click **Save limits**. The app manages all five thresholds. Switching back to Fixed restores your saved values, including blanks. Cancel does not change modes.

When any connected drive exceeds a limit, the menu bar drive turns orange and shows an exclamation mark. New crossings on the same drive in one reading share one local notification and a short two-note chime. Click the notification to inspect the drive. A rule rearms at 90% of its limit or below. The chime respects macOS notification settings, mute and Focus. The icon still works when notifications are silenced.

If macOS rejects a request, the app retries on a later poll while that limit is still exceeded. It waits five minutes between checks when notifications are disabled. Once Notification Center accepts a request, the app doesn't resend it even if macOS suppresses its presentation or sound.

## How Automatic learns

Automatic reads the drive's NVMe SMART lifetime host writes and percentage used together on preview, at startup or reconnection, and once a day while running. Moving the slider doesn't query the SSD. Wear estimates endurance used, not disk space occupied. A target is a planning horizon, not a guarantee or a measured failure date.

- **Starting estimate:** 300 TB of writes per TB of capacity. A new drive or one reporting less than 3% wear starts here. If the drive reports wear but no lifetime writes yet, the app uses capacity and wear only.
- **Learning:** from 3% wear, blend lifetime writes with five percentage points of the starting estimate. Keep the first write count seen at each of the last four distinct wear levels, so an unchanged gauge cannot inflate endurance. Initially cap the blend at twice the starting estimate. Once readings span at least three percentage points, also check the recent writes per wear point (allowing one point of rounding error) and cap the result at three times the starting estimate.
- **Long limits:** reserve 25% of the estimated remaining allowance, divide the rest by the target years and 365.25 days, and round the daily and seven-day limits down. Recent activity alone never raises these two limits.
- The 1-minute, 5-minute and hourly suggestions start at 5%, 10% and 25% of the daily allowance (minimums of 1, 2 and 5 GB, capped at the daily limit). With at least ten complete active windows, recent writes can raise each up to twice its starting value before rounding. The calculator uses 1.5 times the 90th percentile of non-overlapping windows from the last hour for minute rules and the last day for the hourly rule.
- **Updates:** a quiet check with fewer than ten active windows retains the previous burst tuning if the daily and weekly budgets are unchanged. Cuts immediately check the latest sample for new alerts without reading the drive again. Automatic increases are limited to 10% once per week and paused while an alert is active or any limit is at least 90% used. Explicitly changing the target years sets a new starting point.

If a SMART read fails, the last working limits stay active. In Settings, **Retry** refreshes the preview. **Save limits** applies a successful recovery for the same target with the normal adjustment safeguards. On the dashboard, **Retry** repeats a failed update using the saved target. Neither adds background polling. A temperature-only warning can be retried once the temperature is normal.

If wear briefly drops while the write counter keeps increasing, the app holds the current rules and checks again before discarding the trend. After a reset, Automatic waits for a fresh three-percentage-point interval. To use a capacity estimate while it relearns, choose **Restart learning** in Settings, then **Save limits**. Cancel leaves the old trend intact. This never clears write history or saved Fixed limits.

Missing wear data, SMART health warnings, reported media errors or wear at or above 100% prevent new automatic estimates. Use Fixed if Automatic is unavailable. Reaching 100% does not prove a drive has failed; a health warning warrants backing up and checking the drive. This is not a general drive-health monitor.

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
