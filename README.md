# menustat

A small macOS menu bar app for keeping an eye on CPU and network activity.

The dropdown also shows GPU utilization and used / physical memory in GiB below
Cores and Net. Memory includes app, wired, and compressed pages, excluding
reclaimable cache. On multi-GPU Macs the busiest GPU is shown; drivers without
utilization counters show Unavailable. These metrics sample once per second only
while the dropdown is open, using its existing timer and releasing their kernel
handles when it closes.

![menustat screenshot](docs/screenshot.png)

Build and run with Apple's Command Line Tools; the Xcode app is optional:

```sh
bash build.sh
open build/menustat.app
```

The script produces an optimized app for this Mac's architecture, with a local
ad-hoc signature and a macOS 27 minimum. Set `MENUSTAT_SIGN_IDENTITY` to an installed
Apple Development or Developer ID Application identity for a stable helper identity
across builds. If that identity is in a specific keychain, set `MENUSTAT_SIGN_KEYCHAIN`
to its path. Each build gets a new bundle version so macOS recognizes helper updates.
Quit an already-running copy before launching the new build. You can also build the project with Xcode.

Run sampling regression tests and an optimized compile/link check with `bash tests/run.sh`.
Use `RUN_LIVE=1 bash tests/run.sh` to also exercise live CPU/network sampling and menu lifecycle
in a logged-in macOS GUI session. This also checks sampler CPU use, app CPU with
the menu open/closed, and child cleanup. Leave the mouse/keyboard idle during the native
menu-tracking check; it opens the dropdown twice and checks that updates don't close it.

Network totals count Ethernet/Wi-Fi, FireWire, and cellular link traffic. VPN tunnel,
bridge, VLAN, and bond counters are excluded so the same bytes aren't counted twice.
Totals include protocol overhead and all traffic; the dropdown shows the busiest
processes' TCP/UDP/QUIC traffic. **Other processes** accounts for activity outside the
top five; **Unattributed / link** shows the positive remainder between link traffic
and all reported processes (overhead, kernel traffic, or unavailable flows).
The dropdown aligns link and process sampling intervals. It uses one managed
`nettop` stream because ordinary in-process NetworkStatistics subscriptions miss
userland flows, including QUIC, on current macOS. Snapshot framing adds about one
second of display latency (roughly two seconds for the first rates). The menu bar
uses its own live sampling interval, so brief bursts can still differ. VPNs and
proxies may cause process totals to exceed physical link totals. Process totals
retain traffic from connections that closed between samples;
when their peer is no longer available it appears under Unknown peer.
Recently active network processes remain listed for three seconds after activity
stops, showing zero rates while idle. Active processes take priority in the top five.

**Remote Hosts**, below Top Network, shows active and recent remote IPs aggregated
across processes, with live throughput and a second line of rolling **24h download
and upload totals** for each host. **All hosts · 24h** includes peers outside the
visible list and Unknown peer. Recent hosts survive menu
openings until newer active peers displace them, with stable row positions and
zero rates while idle. Display history is bounded to 64 peers for the running app.
The popup is wider to give resolved names more room.

Accounting continues while the popup is closed, using the same single sampler.
Totals accumulate raw byte deltas once per sample, with one-minute resolution
over the last 24 hours. Sparse minute buckets retain at most 512 hosts and expire
automatically, without another timer or per-packet records. If the host limit is
exceeded, per-host totals show **≥** because older records may have been evicted;
the all-hosts total remains retained. History is atomically checkpointed every
five minutes and on normal quit to
`~/Library/Application Support/menustat/remote-traffic-24h.bin`. A crash can lose
up to five minutes since the last checkpoint. Totals cover captured traffic while
menustat is running; traffic before installation or while it is quit is unavailable.

Names prefer domains macOS already associates with connections, collected by the
existing signed, approved background helper. This listens for connection events
rather than polling sockets or capturing packets. Updates are coalesced, duplicate
names are suppressed, and the helper sleeps with one pending XPC reply when idle.
It releases its observer when the app disconnects. Both the helper and app caches
are capped at 512 addresses; no per-packet history is kept.

Reverse DNS remains a fallback and runs continuously with the popup closed.
The shared cache survives menu openings, retaining observed connection names for
24 hours, successful PTR lookups for one hour, and failed lookups for five minutes.
Duplicate DNS lookups share work, with at most two running and eight outstanding;
there is no DNS polling timer. A late PTR reply cannot overwrite a connection
domain. Shared IPs show a recently observed domain, which is a useful hint rather
than exact per-site attribution. IP addresses remain visible where neither source
supplies a name. The helper needs to be enabled in Login Items & Extensions;
`menustat --network-names` prints its current name mappings for a short diagnostic.
These are remote peers, not an HTTP
hostname or DNS-query log: shared hosting, proxies, and unconnected UDP sockets
can limit attribution (shown as Unknown peer). Rates use bytes per second,
with K/M representing KiB/s and MiB/s. CPU/GPU process discovery and detailed
network sorting only run while the menu is open. Closing and reopening the menu
reuses the existing sampler. The `nettop` child exits with the app, including on
crashes and force quits; unexpected sampler exits retry with bounded backoff.

**Mouse Button Navigation** translates standard mouse button 4 (back) and button 5
(forward) presses based on the frontmost app:

- Safari / Safari Technology Preview: Command-[ / Command-] (back / forward).
- Finder: Command-[ / Command-] (back / forward through folder history).
- Kitty: Command-Shift-[ / Command-Shift-] (previous / next tab).

In Safari, hold Command and scroll the wheel up for the previous tab or down for
the next tab. Physical wheel direction stays the same with Natural Scrolling on.
Smooth scrolling is limited to one tab change per 150 ms; momentum does not switch
tabs. Ordinary scrolling and other apps' Command-scroll remain unchanged.

Other apps receive their normal mouse events. Each press navigates once, and the
middle button is unchanged. Kitty uses its standard tab shortcuts; custom
overrides of those shortcuts also affect this feature.

The feature defaults to enabled but waits for Accessibility permission. From the
menubar dropdown, choose **Mouse Button Navigation → Allow Accessibility…**, then
allow menustat in System Settings. Switch apps or reopen the dropdown to
activate the listener. The submenu shows whether it is ready and offers a
persistent **Enabled** toggle. There is no extra helper process or polling timer.
Keep the app at a stable path (preferably `/Applications/menustat.app`) before
granting permission. Ad-hoc signed rebuilds may need fresh permission; an Apple
signing identity set through `MENUSTAT_SIGN_IDENTITY` gives the app a stable identity.
If the signing identity changes, Accessibility and Input Monitoring can both
look enabled while applying only to the old build. The build script warns when
a new build fails the installed app's signing requirement. Keep the same Apple
Development or Developer ID Application identity for updates. Apple Distribution
can prevent the local fan helper from launching. After an intentional identity
change, remove stale entries from both lists, add the installed app again,
enable it, and restart menustat.
This assumes the mouse sends standard side-button events (Quartz buttons 3/4);
vendor-specific mappings may need adjustment.

Two battery rows above **Fan Control** show the **Keychron K3 Max** and
**DeathAdder V3 HyperSpeed** over USB or their 2.4 GHz receivers. Each row labels the
current transport. The mouse uses read-only Razer battery/charging queries,
preferring direct USB while its receiver is also plugged in. It refreshes at
launch, on USB device connection changes, when the dropdown opens, and every
30 seconds while open. No battery polling runs while the dropdown is closed.
Sleeping or unavailable mice show Unavailable, rather than a false 0%.
Failed mouse queries retry every two seconds while the dropdown is open, to
recover promptly when the wireless link reconnects after removing USB.
macOS requires **Input Monitoring** permission to open the Razer receiver's mouse
HID interface, including for battery queries. When access is missing the row
shows **Needs permission** and offers **Allow Input Monitoring for Mouse Battery…**.
Select that action, enable menustat in **System Settings → Privacy & Security →
Input Monitoring**, then quit and reopen the app. The battery reader only exchanges
feature reports; it does not subscribe to mouse movement or keystrokes.

Stock Keychron Link firmware does not expose the K3 Max percentage over 2.4 GHz;
its row shows **Not reported**. Custom K3 Max firmware can push the
[Keyboard Companion A4 battery report](https://github.com/OutersGIT/k10he-battery-firmware/blob/main/patches/0001-k10he-battery-raw-hid.patch)
through the receiver's existing vendor raw-HID interface. Port the patch to the
K3 Max target on Keychron's `2025q3` branch; the linked prebuilt K10 HE firmware
is for a different keyboard. menustat passively accepts 32-byte reports containing
`A4 percent mV_lo mV_hi charging transport`, with percentage 0–100, charging
0 (battery), 1 (charging), or 2 (full), and transport `01` (USB), `02` (Bluetooth),
or `04` (2.4 GHz). USB queries target the K3 Max (`3434:0A30`) every three seconds
while the dropdown is open; replies use the same parser. The receiver
(`3434:D030`) is read passively, with firmware reports every two seconds.
Invalid reports are ignored; a reading
expires after 90 seconds without an update. Hover either row for details.
Only the vendor telemetry interface is listened to; keystrokes are not read.
`menustat --peripheral-batteries` listens for three seconds and prints both readings
as JSON, for checking the connection after flashing.
When launched from a terminal this diagnostic can inherit the terminal's Input
Monitoring approval. Its success does not confirm the installed GUI app's access;
the dropdown reports the app's permission state. Battery status transitions also
appear in the macOS log under subsystem `com.tauon.menustat`, category
`batteries`.

The **Fan Control** submenu above Quit offers **Auto**, **Medium**, and **Max**.
Auto hands control back to macOS; Medium targets the midpoint of each fan's
reported minimum/maximum RPM, and Max targets its reported maximum. The submenu
shows External when another app controls the fans. Avoid using two fan controllers
at once. Fanless Macs and unsupported SMC layouts show Unavailable.

Manual fan control requires one-time administrator approval in **System Settings →
General → Login Items & Extensions**. Keep the app in `/Applications` and select a
preset to register its helper through `SMAppService`. The helper accepts only the
three presets and authenticates the app's code signature. It returns to Auto on
quit, disconnection, a 10-second expired connection lease, or serious thermal pressure.
Sleep returns to Auto; presets do not persist across app restarts. The helper is
packaged by both the command-line and Xcode builds. Fan-control builds should use
an Apple development or Developer ID signature: macOS pins ad-hoc helpers to a
specific build, so changing them can require fresh approval. Public distribution
of the privileged service requires Developer ID signing and notarization.

Read fan RPMs without changing settings:

```sh
/Applications/menustat.app/Contents/MacOS/menustat --fan-status
/Applications/menustat.app/Contents/MacOS/menustat --fan-service-status
```

After approving the helper, `--fan-test` runs a hardware check from Auto through
Medium and Max, verifies the measured RPMs, and restores Auto. `--fan-register`
registers the service or restarts it after installing an updated build.

Fan access uses the private AppleSMC protocol; firmware compatibility may change.
The Apple Silicon mode/unlock behavior is documented in
[macos-smc-fan's hardware research](https://github.com/agoodkind/macos-smc-fan/blob/main/docs/research.md).
