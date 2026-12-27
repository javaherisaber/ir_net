# ir_net

Utility for power users that want to see VPN connection details

<img src="screenshot.png" width="626" height="455">

## Features
- Show location of connection in map
- Leak detection on your urls, with the reason a site failed; a failed site is checked once more right after a network or VPN switch
- SysTray icon without the app being open
- Show the flag of the current IP country on the SysTray icon (optional, Windows, macOS & Linux)
- The tray shows "Network error" only when the line is really down (two failed checks in a row, confirmed by the quality monitor), not on a slow moment
- Start by startup
- Ability to minimize and hide from taskbar
- Show details of your ISP; click any connection stat (IP, DNS, country, region, city, ISP) to copy it, or copy them all at once as text
- Backup location services (geojs.io, then ipwho.is) when ip-api.com is down, rate-limited or blocked
- Update status when there is a network change
- Connect through proxy vpn types (eg. ShadowSocks, VMess, ...)
- Auto Connect to Kerio Network
- Kerio Account shows usage and balance. On Windows, macOS, Linux, Android and iOS, **Prefer local network** tries Wi-Fi or Ethernet for Kerio requests and retries on the usual route if the LAN attempt fails. The web app uses the browser’s route.
- Network quality monitor: live ping, jitter, packet loss, real delay (HTTPS) and uptime with a 0–100 score, kept per exit IP so you can compare VPN servers and locations over time
- Outage summary on Network quality for the selected range: number of outages, total time down, longest drop and the hop that most often broke
- Assess connection: one click checks your monitored sites 10 times, then ping, jitter, loss, download and upload, and rates the connection out of 10 with a breakdown (not on Web)
- Speed test with download, upload and latency
- Online call quality: voice and video call MOS estimated from the probes, plus an on-demand call test (400 voice packets and a bandwidth check)
- Export network quality to share with a network admin: a PDF report (key findings, charts, server comparison), the raw data as CSV files in a ZIP, or a text summary. Desktops save to Downloads; Android and iOS open the share sheet
- Internet usage per app, domain and country of destination with time ranges (10 min to all time) on macOS and Linux; per app on Windows (needs an admin prompt) and Android (needs Usage access)
- V2Ray VPN (Xray core) on Windows, macOS, Linux and Android: VLESS (incl. REALITY, XHTTP), VMess, Trojan and WireGuard (`wireguard://` links or `.conf` files) configs and subscriptions (remaining data and time per subscription), import from the clipboard, a QR code (camera on phones, image file anywhere) or other clients' links, real-delay ping and "test all", Tunnel mode (everything through the VPN; admin prompt on desktop) and Proxy mode (system proxy), LAN bypass, Iranian sites and IPs outside the VPN (a downloaded list or the built-in one), pass-through rules with imported geoip/geosite `.dat` files, and a kill switch that turns Wi-Fi and Ethernet off while the VPN is down. iOS imports and lists configs but can't connect yet
- Shortcuts to the system's network screens (network adapters, Wi-Fi, VPN, proxy, firewall, Internet Options, Device Manager, Resource Monitor) on Windows, macOS and Linux
- Update banner: when a new version is on GitHub, install it with one click (downloaded, checked and started for you on Windows, macOS, Linux and Android), or open the release page

## V2Ray VPN: the Xray core
Desktop builds bundle the official Xray core (pinned version, SHA-256 checked). Fetch it before building; the build scripts below do this for you:
```bash
dart run tool/fetch_xray.dart          # this machine's platform (macos, windows, linux or all)
```
It lands in `third_party/xray/` (git-ignored); the macOS Xcode build phase, `windows/CMakeLists.txt` and `linux/CMakeLists.txt` copy it next to the app. Without it the app builds, but the VPN can't connect. Android pulls the core (AndroidLibXrayLite) through Gradle.

The macOS app is not sandboxed: the VPN has to run the core and change the system proxy. Settings and history from earlier, sandboxed versions are copied over on first launch (macOS may ask to allow access to the old data).

## Releases (GitHub Actions)
Every push and pull request to `master` runs analyze and the tests. Pushing a tag that matches the `pubspec.yaml` version (e.g. `2.5.0`) builds the Windows installer, Linux .deb, Android APK and macOS .dmg into a draft GitHub release. See [.github/workflows/README.md](.github/workflows/README.md) for the steps and the secrets it needs.

## Build windows installer
Run the build script which updates the version, builds the app, and compiles the installer:
```powershell
.\build_windows.ps1
```
Output .exe file will be in the `inno/Output` directory.

## Build macos package
1. Fetch the Xray core (see above) and build .app file
```bat
dart run tool/fetch_xray.dart macos
flutter build macos --release
```
3. Put it in a folder named IRNet
2. Create a symbolic link to Applications
```bat
ln -s /Applications Applications
```
3. Open Disk Utils app and go to File -> New Image -> Image from folder
4. Select IRNet folder and press save

## Build linux package
1. Build binaries
```bash
./build_linux.sh
```

Output .deb file will be in the `/outputs` directory

Follow the instructions [here](/linux_build.md) for more details (if needed)

## TODO
- Choose default country and show flag based on that
- Show which app occupied a port
