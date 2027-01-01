# Unreleased
- [windows] fix many sites and apps not loading in Tunnel mode while the VPN shows as connected, and IRNet staying on "Detecting…": on computers with another network's DNS servers, Windows waited for those, which the tunnel blocks, and then failed the lookup. Windows asks for permission once after this update, to update IRNet's Tunnel mode helper
- [windows][macOS][linux][android] fix some connections failing in Tunnel mode (on Android, with cloned apps) when the VPN server has IPv6 addresses and your own internet connection has none
- [windows][macOS][linux][android] fix Tunnel mode (on Android, with cloned apps) connecting but loading nothing when one of the VPN server's addresses takes connections and passes nothing on: IRNet now tests each address and uses those that work
- [windows][macOS][linux] fix the VPN staying on "Reconnecting…" in Tunnel mode while its server works: IRNet now connects again

# 2.5.2
- [macOS][linux] fix many sites and apps not loading in Tunnel mode while the VPN shows as connected, when the server has no IPv6. macOS asks for your password once after this update, to update IRNet's Tunnel mode helper
- [macOS][linux] fix sites and apps that skip the VPN not loading in Tunnel mode when your own internet connection has no IPv6
- [macOS][linux] fix sites loading very slowly or not at all in Tunnel mode over a WireGuard server that has no IPv6
- [windows][macOS][linux][android] fix sites taking about 20 seconds to open in Proxy mode (and in Service mode on desktop) over a WireGuard server that has no IPv6
- [windows][macOS][linux][android] fix a WireGuard server given by name, like Cloudflare WARP's, never connecting in Proxy mode, in Service mode on desktop, or in Tunnel mode on most Android phones
- [windows][macOS][linux][android] fix a working WireGuard server that has no IPv6 showing "The VPN isn't answering" while connected and "Timeout" in the delay test, and Auto never switching to it
- [macOS] the kill switch now keeps the network off while macOS asks for your password to set up Tunnel mode
- [windows][macOS][linux][android] fix Data usage stopping with "Local storage unavailable", and Network quality no longer saving its history, after an older IRNet was opened on the same device. Your history is kept, and Retry now works

# 2.5.1
- [windows][macOS][linux][android] add "Iranian extra rules" to the VPN's settings: about 62,000 Iranian websites, every .ir address and 1,700 Iranian IP ranges skip the VPN, with nothing to download
- [windows] fix the VPN showing as connected in Tunnel mode while many sites and apps didn't load, when the server has no IPv6: the tunnel now uses IPv4 only, and IPv6 can't leave outside it

# 2.5.0
- [windows][macOS][linux][android] share your VPN with your other devices from the new Share tab: they go online through this device over the same Wi-Fi or network, or over a hotspot IRNet can turn on for you on Android. In IRNet on the other device, scan the QR code or type the 6-digit code; devices without IRNet, iPhones included, use the WireGuard app. You choose whether they go offline or stay online when your VPN is off
- [windows][macOS][linux][android] "Only these apps use the VPN": the apps you choose go through the VPN and everything else uses your normal connection
- [windows][macOS][linux][android][iOS] add an "Assess connection" button to Network quality: it checks your monitored sites 10 times, measures ping, jitter and loss, runs a speed test, then rates the connection out of 10 (Excellent to Bad) with a breakdown of each part. You can cancel it at any time (#7)
- [windows][macOS][linux][android] install updates from the update banner with one click: IRNet downloads this platform's installer from the GitHub release, with progress and a cancel, checks its SHA-256 (or size) and starts it. Windows installs silently and restarts IRNet, macOS opens the disk image, Linux opens the .deb in the package installer and Android opens the system installer. "Release page" stays as a link, and iOS, the web and releases without a matching file keep only the link (#11)
- [windows][macOS][linux][android] Network quality: the History card sums up the outages in the selected range: how many, the time down, the longest drop and the hop that most often broke
- [windows][macOS][linux] add a System network settings card to Connection that opens the system's own screens: network adapters, Wi-Fi, VPN, proxy, firewall and more (on Linux, only the tools that are installed and work on your desktop)
- [all] click any connection stat to copy it: Country, Region, City and Network on Connection details, and the IP, DNS, country, place and ISP on the Home "Connected from" tile. "Copy all" copies all the connection stats as lines of text (#10)
- [all] when ip-api.com is down, rate-limited or blocked, the country and location now come from geojs.io, then ipwho.is, so the flag, tray icon, VPN state and quality server grouping keep working. An unreachable ipify no longer blanks the location
- [web] the location lookup now works when the app is served over HTTPS (ip-api.com is plain HTTP only, so the HTTPS services are used)
- [windows][macOS][linux][android] fix your real IP showing for a few seconds when you changed a VPN setting (apps that skip the VPN, only these apps, rules, bypass LAN, fragment, the mode) or switched servers while connected: the VPN now stays up until the new settings are in use, and goes on as before when they don't work
- [android] fix the VPN staying on "Reconnecting…" while traffic went direct after Android stopped its process: IRNet now restarts it and says why
- [android] fix a working VPN showing "The VPN isn't answering" and reconnecting after you switched configs or restarted the app
- [android] fix the VPN disconnected alert staying in the notifications once the VPN is back
- [windows][macOS][linux][android] fix a VPN setting changed while connecting not being used until the next connect
- [android] fix the Quick Settings tile connecting with settings you had changed since
- [windows] fix Tunnel mode and the kill switch failing with "The tunnel task did not answer"
- [all] fix Connection showing an old IP, country and ISP after you went offline or switched the VPN or network
- [windows][macOS][linux] fix one slow or timed-out check on a busy line turning the tray icon to "Network error": it now shows only after two failures in a row, when the network quality monitor also sees nothing get through, and the country icon comes back as soon as a check gets through (#3)
- [all] stop pinging Google every 5 s after a failed check: on desktops the rechecks back off to every 20 s and stop once a check gets through or the network is gone. Phones and the web don't recheck
- [windows] fix the tray icon missing when IRNet starts before the taskbar or Explorer restarts
- [all] Site leaks: fix removing every site leaving a blank site behind that couldn't be removed and flagged a leak in the tray (#9)
- [all] Site leaks: an entry with ";" in it is refused instead of being saved as several sites, and removing a site no longer opens the next site's Details
- [all] Site leaks: removing a failed site clears "Leaked" from the tray right away, the other sites keep their results, and a new site is checked as soon as it's added
- [all] Site leaks checks a failed site once more right after a network or VPN switch before calling it unreachable, so switching no longer flags a false leak
- [linux] fix the microphone and speaker check not working in the .deb: the audio libraries it needs weren't packaged, or needed a newer Linux
- [windows] a refused connection now says so in Site leaks, Services and the speed test instead of "Connection failed"
- [all] fix crashes when the network drops or changes during a check

# 2.4.0
- [all] Connection shield no longer reads your device's location: it only checks whether location services are on, and the "Use device location" option is gone
- [all] add a "How to fix" panel to Connection shield findings marked Review or Exposed, with why it matters, steps for your platform and connection mode, and buttons for the fixes the device can do
- [windows][macOS][linux][android][iOS] sign in to Kerio and read the balance over Wi-Fi or Ethernet first, falling back to the usual route when the local network isn't available, with a "Prefer local network" switch

# 2.3.1
- [all] stop checking Claude in Site leaks: the well-known services are now Gemini, ChatGPT and Firebase & Google services

# 2.3.0
- [windows][macOS][linux][android] click a weak point on Network quality's history chart to see its score, ping, jitter and loss, and whether the Wi-Fi or LAN, the line abroad or the VPN was to blame at that moment
- [windows][macOS][linux][android] name the hop to blame for the weakest periods in the quality report PDF, and add it to the exported history.csv with a new path.csv
- [all] pick how often your IP and the monitored sites are re-checked: every 10, 20, 30 or 60 seconds
- [macOS] show the country flag in the menu bar
- [macOS][linux] launch on startup (macOS 13 or later)
- [windows][macOS][linux][android] fix the VPN staying off after it dropped or stopped answering: IRNet now keeps reconnecting until it's back and shows "Reconnecting…", and the kill switch doesn't cut the network meanwhile

# 2.2.1
- [windows][macOS][linux] fix a sidebar item keeping a gray highlight after you clicked another one

# 2.2.0
- [windows][macOS][linux][android] add a "Where it breaks" card to Network quality that tells whether the Wi-Fi or LAN, the internet line or the VPN is to blame when the connection is down or poor, with IRNet's VPN or any other VPN app
- [android] fix Call quality saying "No microphone found" and never asking for the microphone

# 2.1.0
- [all] add a Call quality section that checks your microphone, speaker and camera before a call: the microphone's level, a test chime, record and play back to hear yourself as others will, the speaker to microphone delay, and a camera preview with its frame rate and delay, with nothing recorded or sent
- [all] add a call monitor to keep running during a Zoom, Google Meet, Teams, WhatsApp or Telegram call, with delay, jitter, lost packets and dropouts second by second and a score for the last 30 seconds and the whole call
- [all] move the online calls card and the call test from Network quality to Call quality
- [all] check Gemini, Claude, ChatGPT and Google services in Site leaks, and tell when one refuses your connection as coming from Iran
- [all] add a Contact section with email, Telegram and GitHub links, in the sidebar on desktop and at the bottom of Home on phones
- [windows][macOS][linux][android] remember whether Data usage includes or excludes VPN transport traffic
- [windows][macOS][linux] open the window with less empty space under the Overview
- [macOS] open the window from the Dock icon after it was closed, and bring it to the front from the menu bar icon
- [android] send crash reports and usage events (screens opened, VPN connects and disconnects, speed tests and config imports, never server names or addresses) to Firebase

# 2.0.0
- [windows][macOS][linux][android] add a V2Ray VPN: VLESS (incl. REALITY and XHTTP), VMess, Trojan and WireGuard configs and subscriptions, imported from the clipboard, a QR code, a WireGuard .conf or other clients' links, and shared as a QR code, link or .conf
- [windows][macOS][linux][android] connect in Tunnel or Proxy mode (Tunnel by default on desktop, with no password after a one-time setup), plus a Service mode on desktop that only opens local HTTP and SOCKS5 proxies you can copy
- [windows][macOS][linux][android] VPN kill switch, Auto per group (least-ping failover), fragment, "Iranian sites go direct", per-app split tunnelling, connect at launch and auto reconnect
- [all] real-delay ping and "test all" for VPN configs, timed as a real round trip
- [iOS] import and list VPN configs (connecting isn't supported yet)
- [all] system notifications for VPN drops, expiring subscriptions and a low Kerio balance
- [all] add a Connection shield that checks which public address UDP and HTTPS leave from, with an optional device location check, manual checks and a 24-hour history of exit countries
- [all] rebuild the speed test on speedtest.net's servers (Cloudflare as fallback) through IRNet's proxy, with a server picker, speedometer, recent results and ping on the Home tile
- [all] show a banner when a newer version is on GitHub, with a "Check for updates" switch in Settings
- [all] show DNS servers and local interfaces on every platform, and the public IP and DNS on the "Connected from" tile
- [all] redesign the connection details: click any row to copy its value
- [all] rename "Leak detection" to "Site leaks" and say why a site failed, with its reply time
- [all] rename "Kerio balance" to "Kerio control" with Kerio's shield icon
- [all] network quality shows "Measuring" until it has enough probes for a verdict, and compares servers by subnet instead of every exit IP
- [all] measure network quality through the VPN's proxy as one round trip per probe
- [all] show My configs first on the VPN screen
- [windows][macOS][linux] add "Stop on sleep" to disconnect the VPN and pause checks while the computer sleeps
- [windows][macOS][linux] go back to Overview from every section, with mouse Back and Forward
- [windows][macOS][linux] open the window tall enough for the whole Overview
- [windows][macOS][linux] show VPN traffic (Xray and others) in the Apps breakdown of data usage
- [macOS] the app is no longer sandboxed (needed by the VPN); settings and history move over on first launch
- [macOS] post notifications as IRNet, bring the window to the front from the menu bar icon and hide the title bar
- [android] keep Home, VPN and Quality in the bottom bar, swipe between tabs, and go back to Home on Back
- [android] live IP notification with Disconnect and Exit, a dinosaur status icon when offline, and an "IRNet VPN" Quick Settings tile
- [android] carry DNS and UDP through the VPN, and bring Samsung's cloned apps (Dual Messenger) into it
- [android] log in to Kerio as soon as Wi-Fi connects, even in the background
- [android] read data usage from the phone's own record and show each app's icon
- [linux] fix the package not starting on systems missing its runtime libraries, and send native crashes to Sentry
- [web] run in a browser, skipping native-only features

# 1.6.0
- [all] add a network quality monitor: ping, jitter, packet loss, real delay and uptime with a 0–100 score, kept per exit IP to compare VPN servers and locations
- [all] estimate voice and video call quality and add an on-demand call test
- [all] export network quality as a PDF report, CSV files in a ZIP or a text summary
- [all] copy a screenshot of the network quality cards to the clipboard
- [all] list the five most recent servers in the quality comparison
- [all] leave system sleep and the reconnect after waking out of network quality
- [macOS][linux][windows][android] show internet usage per app, plus per domain and destination country on macOS and Linux
- [windows][linux] optionally show the flag of the current IP country as the system tray icon
- [all] show the current country flag in the connection card and the header chip
- [all] show app version at the overview title
- [all] fix Kerio requests being sent before credentials are saved
- [iOS] fix the build with CocoaPods and raise the minimum to iOS 13

# 1.5.0
- [all] redesign ui with a modern dark theme

# 1.4.3
- [all] integrate Sentry for error tracking
- [all] use HEAD request for ping and leak detection
- [desktop] refresh content when system awakes from sleep

# 1.4.2
- [all] fix an issue in kerio balance not visible and needs pressing auto checkbox
- [all] refresh kerio balance every 20 seconds in the background
- [all] allow saving kerio credentials when empty input is entered (to reset values)
- [all] verify leaked sites infinitely in the background

# 1.4.1
- [macOS] keep background process when pressing close button

# 1.4.0
- [linux] support linux

# 1.3.0
- [macOS] support macOS

# 1.2.3
- [windows] update app icon

# 1.2.2
- Add Kerio balance views
- Show notification when Kerio balance is less than 1 GB

# 1.2.1
- Open kerio control page in the browser by clicking on end icon

# 1.2.0
- Integrate Kerio-Control login page
- Show leaks on system tray by default

# 1.1.0
- Add speed test box
- Set a fixed height and width when starting the app
- Update window title

# 1.0
First official release