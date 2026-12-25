# Changelog

## v1.0.4

- The lock now works in any order: switch it on while location is off, turn location on later, and the satellites come by themselves. Before, it stayed on "Searching satellites" until you locked again.
- If the GPS receiver goes silent, GPS Locker asks for it again on its own.
- With location off, the notification, the tile and the WebUI say "Location is off" and no longer show old satellites.
- Lock after boot: waits for the first unlock of the phone and checks that the lock is really on. Before, it did not start when the phone was still locked.
- Uninstall really cleans up: the companion app, the battery and HyperOS exemptions and the navigation app entries are removed after the reboot. Before, everything stayed.
- Navigation apps: an app you switch off now always leaves the system list, and entries added by you or other tools are never removed.
- HyperOS / MIUI: the list of apps locked in recents and the Millet list are left alone if they cannot be read.
- Lock, unlock, A-GPS refresh, cold reset and the switches report an error when the system refuses.
- A mistake in `config.conf` or in `navapps set` can no longer stop the module.
- Missing location permission: a notification says so and opens the right settings page.
- Updating the module: HyperOS blocks location and notifications again after an update of the companion app. The installer now waits for that, allows them again and turns a running lock back on.
- Location blocked by HyperOS is no longer shown as a good lock: locking from the WebUI, the Action button or the command line allows it again, and the notification says "The system blocks location" if it stays blocked.
- An older position handed out before any satellite is heard no longer counts as the first fix.
- Help: new parts about location being off, switching the module off and the uninstall.

## v1.0.3

- Help: the contents and the links to other sections no longer add steps to the phone's Back. One Back leaves the help page, however many sections you opened.

## v1.0.2

- WebUI: loads nothing from the internet any more (no Google web font).
- WebUI and help: the GitHub link opens in your browser instead of inside the WebUI, where a website could reach the root manager.
- Help: every command sits in a box with a COPY button, tables read well on a phone, and a back-to-top arrow shows once you scroll down.

## v1.0.1

- WebUI: opens fast again on a quick reopen. The status no longer shows "off" for a few seconds, and the version, navigation apps and "lock after boot" switch no longer stay empty.

## v1.0.0

First release.

- Keeps the GPS receiver locked on its satellites while you switch between navigation apps.
- Quick Settings tile with the live satellite count.
- Live notification: satellites in the fix, accuracy, L5 satellites, count per system.
- WebUI: lock button, live stats, sky plot, signal bars, A-GPS refresh, cold reset, navigation
  apps, lock after boot, help.
- Action button toggles the lock.
- Navigation apps keep getting positions in the background (throttling exemption).
- HyperOS / MIUI: "Clear all" in recents no longer stops the lock.
- Detects when HyperOS / MIUI blocks location or notifications and opens the settings page that
  fixes it.
