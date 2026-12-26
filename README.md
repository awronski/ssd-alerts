# SSD Alerts

An AI coding agent stuck in a build loop can write gigabytes to your SSD while free space barely changes. **SSD Alerts** warns you from the macOS menu bar when writes exceed your limit, so you can catch the loop before it runs all night.

<p align="center">
  <img src="docs/ssd-alerts.png" width="394" alt="SSD Alerts showing a spike in writes: 58.2 GB written in the last hour, above a 50 GB limit.">
  <br>
  <em>Example alert with simulated writes.</em>
</p>

## How it works

- Pick a drive and set limits for **1 minute, 5 minutes, 1 hour, 24 hours, or 7 days**.
- When a limit is crossed, the icon turns orange and macOS sends a notification with a chime.
- Click the alert to see the spike, then open **Activity Monitor → Disk** to investigate.

SSD Alerts checks drive counters about every 30 seconds. It tracks write totals, not filenames or file contents. All data stays on your Mac. Alerts don’t block writes.

## Build and run

Requires macOS 14+ and Xcode 16+. From the project directory:

```sh
make check
open "build/SSD Alerts.app"
```

Allow notifications when prompted. Click the menu bar icon, then the gear to adjust your limits.

[Technical guide](docs/guide.md) · [MIT license](LICENSE)
