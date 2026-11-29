# Changelog

All notable changes to Calma are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- **Using Significant Energy** now ranks apps by Energy Impact, computed with the same energy model as Activity Monitor (processor time weighted by priority, wakeups and disk reads, using the weights macOS ships for your Mac), instead of raw processor use. An app has to average Energy Impact 30 over five minutes, rather than 10% of a core over two, so short bursts and moderately busy apps no longer show up when macOS's own list is empty. A new **Energy sensitivity** setting in Settings › Appearance picks the bar: Low (60), Medium (30) or High (15). Rows show the Energy Impact figure instead of a CPU percentage.

### Fixed

- Calma no longer keeps refreshing every 5 seconds after its settings window or popover has closed. It now watches whether a window is really on screen, so it drops back to refreshing every 30 seconds, and it only redraws when the battery status has changed.
- The Power Flow diagram stops animating when the settings window is closed or covered. It used to keep redrawing 30 times a second after the window was closed on the Dashboard, using around 11% of a processor core until Calma was quit.
- Calma no longer reads the battery a second time on every refresh while the helper is running; the helper's status already includes it. The app reads the battery itself only without a helper, or with a helper from an older version.
- Calma's refresh and helper check-in timers now allow a little slack (10%), so macOS can run them alongside other apps' wakeups instead of waking the processor just for Calma.

## [0.2.0-rc.5] - 2026-11-30

### Added

- **Time remaining** in the menu bar popover and `calma status`: time until empty on battery (macOS's own estimate), and time until the battery reaches your charge limit while charging, or your drain target while draining. macOS's "time to full" always means 100%, so Calma works out the time to its own target from the battery's capacity and current. Turn it off in Settings › Appearance.
- **Using Significant Energy** in the menu bar popover, like the macOS battery menu: apps (with their helper processes) that averaged more than 10% of a processor core over the last two minutes. Click one to bring it to the front. Turn it off in Settings › Appearance. macOS builds its list with private interfaces, so Calma's is an approximation based on processor use.

## [0.2.0-rc.4] - 2026-11-30

### Added

- **Reinstall…** in Settings › Advanced › Helper replaces the helper with the copy bundled in the app, keeping your settings. When the installed helper is from a different Calma version, the button becomes **Update Helper…** and the version row flags the mismatch.

### Fixed

- The Power Flow diagram no longer shows the battery as "charging" for a while after charging has stopped. The battery's averaged current lags behind, so Calma now treats the battery as idle once macOS reports it isn't charging and the instantaneous current is zero.
- The adapter-to-battery loop in the Power Flow diagram now leaves the adapter below the band to the system instead of being drawn on top of it.

## [0.2.0-rc.3] - 2026-11-30

### Fixed

- The Power Flow diagram on Intel Macs now shows the real adapter input and system load. Intel publishes no power telemetry in the registry, so the diagram showed the system at 0.0 W and the adapter supplying only the battery's trickle current. Calma now reads the adapter input from the SMC (`PD0R`), and shows "–" instead of 0.0 W when a Mac reports no measurement at all.

## [0.2.0-rc.2] - 2026-11-30

### Fixed

- The battery percentage now matches the one macOS shows in the menu bar. On Intel, Calma computed its own value from the registry, which could read a point or two lower (for example 54% while macOS showed 56%).
- Calma no longer says "Charging" when the battery isn't taking charge, for example when an Intel Mac's BCLM ceiling has already stopped it. It shows "Holding at N%" instead.
- Auto Drain on Intel judges "over the limit" by the battery's own state of charge, which is what the BCLM ceiling enforces, so it no longer drains straight after the hardware stops charging.

## [0.2.0-rc.1] - 2026-11-30

### Added

- `Scripts/install.sh`: one-line Terminal install that verifies the release checksum and clears the quarantine flag, so Gatekeeper's "Apple could not verify" dialog never appears.
- `.githooks/pre-push` and `Scripts/setup-hooks.sh`: refuse direct pushes to `main`, so work goes to `dev` first.
- **Drain to…**, **Auto Drain** and **Recalibrate** on Intel Macs that have no `CH0I` key (for example MacBookPro13,2), using the `DisableInflow` power-management assertion instead of an SMC write.
- A note in Charge settings explaining why draining is disabled on Macs that can't do it.

### Fixed

- A Mac is still treated as plugged in while its adapter is switched off for draining on Intel, where the battery reports `ExternalConnected = No`.
- The update check orders pre-release versions correctly, so `0.2.0` is offered to anyone running `0.2.0-rc.1`.
- `Scripts/install-daemon.sh` waits for the old helper to unload before loading the new one, avoiding "Bootstrap failed: 5: Input/output error".

## [0.1.1] - 2026-09-18

### Added

- `docs/INSTALL.md`: first-launch guide covering Gatekeeper's "Apple could not verify" dialog.

### Fixed

- First-launch instructions everywhere now use System Settings → Privacy & Security → Open Anyway. Apple removed the right-click → Open shortcut for non-notarized apps in macOS 15.
- Charging controls no longer send commands the helper refuses in monitoring mode, which showed a red "Something went wrong" banner.

## [0.1.0] - 2026-09-17

First public pre-release.

### Added

- **Charge Limit** from 20% to 100%, enforced by the `calmad` LaunchDaemon so it keeps working while the app is closed and across user switches.
- **Drain to…** and **Auto Drain**, which run from the battery while plugged in on Macs that support disabling the adapter.
- **Drift Range**, to resume charging only after the level drops a set amount below the limit.
- **Heat Guard**, which pauses charging above a temperature threshold using 5-minute pause/resume windows.
- **Recalibrate**, a guided 100% → 10% → 100% → 1-hour hold cycle that persists across restarts.
- **True Percentage**, which uses the battery controller's raw state of charge.
- **Full Charge** (one-shot 100%, reverts on unplug) and **Pause Charging**.
- **Pause on Sleep**, **Stay Awake to Limit** and **Keep Limit After Quit**.
- **Schedule** with once/daily/weekdays/weekly/biweekly/monthly repeats, run-if-missed and task history.
- **MagSafe Light** control (system / status colours / off, optional blink while draining).
- **Power Flow**, a live diagram of adapter, battery and system power.
- Low Power Mode and High Power Mode toggles.
- Menu bar icon states for charging, paused, draining, on battery and paused for heat.
- The `calma` command-line tool and the `calma://` URL scheme for Shortcuts.
- A read-only `calma probe` SMC diagnostic.
- Safety: key write allowlist, admin-only IPC, first-run SMC probe record, write log, heartbeat watchdog, Emergency Reset.
- Hardware backends for Intel (`BCLM`), older Apple Silicon firmware (`CH0B`/`CH0C`/`CH0I`) and macOS 15–26 firmware (`CHTE`/`CHIE`).
- Monitoring mode on macOS 27 firmware, where no documented charge-control key exists.
- English localisation and a partial Hindi localisation.
- VoiceOver labels, keyboard navigation and reduced motion support.
- Documentation, a landing page, CI, and release and Pages workflows.

[Unreleased]: https://github.com/Milanpatel35/calma/compare/v0.2.0-rc.5...HEAD
[0.2.0-rc.5]: https://github.com/Milanpatel35/calma/compare/v0.2.0-rc.4...v0.2.0-rc.5
[0.2.0-rc.4]: https://github.com/Milanpatel35/calma/compare/v0.2.0-rc.3...v0.2.0-rc.4
[0.2.0-rc.3]: https://github.com/Milanpatel35/calma/compare/v0.2.0-rc.2...v0.2.0-rc.3
[0.2.0-rc.2]: https://github.com/Milanpatel35/calma/compare/v0.2.0-rc.1...v0.2.0-rc.2
[0.2.0-rc.1]: https://github.com/Milanpatel35/calma/compare/v0.1.1...v0.2.0-rc.1
[0.1.1]: https://github.com/Milanpatel35/calma/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/Milanpatel35/calma/releases/tag/v0.1.0
