# WiFi/Check

[![Tests](https://github.com/ciretose-code/WiFiCheck/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/ciretose-code/WiFiCheck/actions/workflows/test.yml)
[![Release](https://img.shields.io/github/v/release/ciretose-code/WiFiCheck)](https://github.com/ciretose-code/WiFiCheck/releases/latest)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-blue)
[![License](https://img.shields.io/github/license/ciretose-code/WiFiCheck)](LICENSE)

A macOS app that checks the Wi-Fi you're using now and shows detailed information about the networks your Mac has connected to.

> **New in 2.0:** Live Diagnostics and launching without setup. [Download the latest release](https://github.com/ciretose-code/WiFiCheck/releases/latest).

Live Diagnostics works as soon as you open the app. Wi-Fi history is optional and needs extra access, because it comes from a file macOS protects.

**Requires macOS 26 or later.**

---

## Wi-Fi history

For each known network:

- **SSID**, security type, and hidden/visible status
- **Connection timestamps** — when the network was joined automatically or manually, when it was added, last discovered, last disconnected, and profile update time
- **Disconnect reason**
- **Access points (BSSIDs)** — channel, frequency band, last seen, router IP, and location on a map (when available)
- **Channel history** — past channels the network has been seen on
- **Collocated networks** — other networks seen at the same physical location
- **Network details** — roaming profile, private MAC address, MAC evaluation state, backhaul state, preferred network names
- **Flags** — Personal Hotspot, Temporarily Disabled, Moving, iCloud Sync (System Mode), Privacy Proxy
- **Captive portal** — last login date for networks requiring web authentication
- **Password** — reads from your Keychain with your permission, auto-hides after a configurable timeout

Networks can also be forgotten. Forget removes the entry from known-networks history, the preferred list, and the saved password.
From the app menu, WiFi/Check can also manually compare your installed version against the latest GitHub release.

---

## Live Diagnostics

Choose **Window → Live Diagnostics** (⇧⌘D) to check the Wi-Fi you're using right now:

- **Where's the problem?** — tests Wi-Fi, router, DNS, and internet in turn, then tells you in plain English which one is failing
- **Signal** — live signal, noise, and link rate, so you can walk around and find dead spots
- **Delay and packet loss** — your router and the internet side by side
- **Speed** — download, upload, and how much delay grows when the connection is busy
- **Channel congestion** — who's sharing your channel, and whether another looks quieter
- **Roaming and drops** — access point changes and disconnects as they happen
- **Security** — warns about open, WEP, and original WPA networks, and spots sign-in pages
- **Your history** — whether you've used this access point before, and whether its channel changed

**Location access is optional.** macOS shares the network name and access point only with apps that have it. WiFi/Check never reads your coordinates, and everything except roaming between access points and the history comparison works without it.

**What it sends:** nothing until you open the window. While it's open, WiFi/Check pings your router and 1.1.1.1 (Cloudflare), looks up `captive.apple.com` with your network's DNS server, and loads Apple's Wi-Fi sign-in test page. You can turn off everything except the router ping. The speed test runs only when you click it, uses Apple's `networkQuality`, and can transfer hundreds of megabytes.

---

## Setting up Wi-Fi history (optional)

You don't need any of this for Live Diagnostics. WiFi/Check won't ask for it at launch; choose **Setup…** from the app menu when you want your history.

macOS protects the Wi-Fi preferences file (`com.apple.wifi.known-networks.plist`) under System Integrity Protection. Reading it requires one of two approaches:

**Option 1 — Privileged Helper (recommended)**
Installs a small background daemon that reads the file as root. Requires three one-time steps: entering your admin password, enabling the app in System Settings → Login Items, and giving **WiFiCheck** (the host app, as macOS lists it) access to the file, as described below. Prefer the host app over any nested helper entry so the grant can survive updates.

**Option 2 — Import a file**
Export the plist manually to a private folder (owner-only permissions) and open it in WiFi/Check.

`sudo` alone is not enough: give **Terminal.app** access first, as described below, then quit and reopen it. Run the command in Terminal.app itself — not an IDE/integrated terminal — or `cp` fails with “Operation not permitted.”

```bash
mkdir -p "$HOME/Library/Application Support/WiFiCheck"
sudo cp /Library/Preferences/com.apple.wifi.known-networks.plist "$HOME/Library/Application Support/WiFiCheck/wifi-networks.plist"
sudo chown "$USER" "$HOME/Library/Application Support/WiFiCheck/wifi-networks.plist"
chmod 600 "$HOME/Library/Application Support/WiFiCheck/wifi-networks.plist"
```
Then use **Load File** in Setup (preferred — the app deletes the copy after a successful import) or File → Open. If you open the file another way, delete the copy yourself afterward. No helper required, but data won't update automatically.

### Giving access to the file

The Wi-Fi history file needs **Full Disk Access**, for WiFiCheck (Option 1) or Terminal (Option 2).

**macOS 27.3 or later:**

1. Open **System Settings → Privacy & Security → Full Disk Access**, click **+**, and choose the app.
2. When macOS warns you, click **Bypass System Protections**, then **Turn On Full Disk Access**.
3. Enter your password and click **Modify Settings**.

macOS 27.3 also offers **Choose Folders**, but that doesn't work here. It can only unlock folders, and macOS protects the Wi-Fi history file on its own, not the `/Library/Preferences` folder it's in.

**Earlier versions:** turn on the app in **System Settings → Privacy & Security → Full Disk Access**.

**Don't want to give WiFi/Check full access?** Use Option 2, then remove Terminal from Full Disk Access once you've made the copy. Or skip history: Live Diagnostics works without it.

Apple explains the choices in [If an app asks for Full Disk Access](https://support.apple.com/en-us/149699).

---

## Building

Requires Xcode 26+ and macOS 26.

```bash
git clone https://github.com/ciretose-code/WiFiCheck.git
cd WiFiCheck
cp Config/Local.xcconfig.template Config/Local.xcconfig
# Set DEVELOPMENT_TEAM in Config/Local.xcconfig to your Apple Team ID
open WiFiCheck.xcodeproj
```

`Config/Local.xcconfig` is gitignored so Team IDs stay out of the repo. Build and run the `WiFiCheck` scheme. For testing the privileged helper, install to `/Applications` first:

```bash
./Scripts/install-dev.sh
```

---

## Background

Built as an exercise in SwiftUI and to scratch a personal itch — I wanted visibility into my Mac's full Wi-Fi history.
