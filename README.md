# SSD Alerts

An AI coding agent stuck in a build loop can write gigabytes to your SSD while free space barely changes. **SSD Alerts** warns you from the macOS menu bar when writes exceed your limit, so you can catch the loop before it runs all night.

**[Download the latest release for macOS (ZIP)](https://github.com/awronski/ssd-alerts/releases/latest/download/SSD-Alerts.zip)** · [Release notes](https://github.com/awronski/ssd-alerts/releases/latest)

macOS 14+ · Apple silicon and Intel. Unzip, move **SSD Alerts** to **Applications**, open it and allow notifications.

> Automatic limits require **1.1.0 or later**. If the download is still v1.0.0, [build from source](#build-from-source).

<p align="center">
  <img src="docs/ssd-alerts.png" width="374" alt="Dashboard showing 78.2 GB written in the last hour, above the 67 GB limit.">
  <img src="docs/automatic-limits.png" width="374" alt="Automatic settings showing the target life slider, five write limits and the last and next recalculation times.">
  <br>
  <em>An hourly alert and its automatic limits, shown with sample data.</em>
</p>

## Set limits for each drive

Click the menu bar icon, select a drive and click the gear. Choose a mode, then **Save limits**.

- **Fixed** (default): enter GB limits for 1 minute, 5 minutes, 1 hour, 24 hours and 7 days. Leave a field blank to disable that alert. For ambiguous entries like `1,500`, choose **1.5 GB** or **1500 GB** before saving.
- **Automatic** (supported NVMe SSDs): set a target of 1–15 more years. The app estimates all five limits from drive capacity, writes and wear. On a new SSD, it starts with a capacity estimate. It recalculates daily and learns as wear changes. The target isn’t a lifespan guarantee.

If a wear reading fails, the last working limits stay active. **Retry** on the dashboard repeats the update. In Settings, it refreshes only the preview. Switching back to Fixed restores your saved values.

## When a limit is crossed

The icon turns orange and macOS sends a notification with a chime. Click it to see the spike, then open **Activity Monitor → Disk** to investigate. Alerts don't stop writes.

SSD Alerts reads drive counters about every 30 seconds. It stores totals locally, not filenames or file contents.

## Build from source

Quit any running copy first. With Xcode 16 or later installed, run from the project directory:

```sh
make check
open "build/SSD Alerts.app"
```

[How Automatic learns](docs/guide.md#how-automatic-learns) · [Technical guide](docs/guide.md) · [MIT license](LICENSE)
