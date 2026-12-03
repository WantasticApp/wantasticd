# Mac App Store screenshots

## What Apple accepts (macOS)

| Item | Rule |
|---|---|
| Sizes (pixels) | One of **1280 × 800**, **1440 × 900**, **2560 × 1600**, **2880 × 1800** (all 16:10). Use **2880 × 1800**: it is a Retina capture of a 1440 × 900 desktop and stays sharp everywhere. All screenshots of one set should be the same size. |
| Count | 1 to 10 per localization. The first 1 to 3 are what people see in search and on the product page; put the strongest first. |
| Format | PNG or JPEG, RGB, flattened, no transparency. |
| Content (guideline 2.3.3) | Must show the app in use. Not only a title card, sign-in page or splash screen. Captions and a plain background are allowed as long as the app UI is the subject and nothing is misleading. |
| App preview video (optional) | Up to 3, 15 to 30 seconds. For Mac I believe the accepted size is 1920 × 1080; check the current App Store Connect spec before making one. Not needed for 1.0. |
| Localizations | Optional. Without localized screenshots every storefront shows the English set. The tray speaks fr, ar, es, de; localized sets can come later. |

Check the current list in App Store Connect Help → "Screenshot
specifications" on the day; Apple adds sizes from time to time.

## How to capture

- A Mac with a Retina display set to **"looks like 1440 × 900"** (System
  Settings → Displays). On a MacBook with a different default, pick that
  scaled size, or use an external display at that mode.
- macOS in **light** mode for the main set (an optional dark set later), a
  plain wallpaper, no other menu-bar icons (hide them with the stock
  Control Centre settings), no notifications (Do Not Disturb on), Dock
  hidden.
- Full-screen capture: Shift-Cmd-3, or Shift-Cmd-5 → "Capture Entire
  Screen". A menu stays open during Shift-Cmd-3. The file is 2880 × 1800.
- A tray menu is small on a full desktop. Either keep the full desktop and
  add a short caption above, or place the full-size capture on a 2880 × 1800
  canvas with the menu area enlarged. Never redraw or fake UI.
- **Demo data only.** Use a dedicated demo account (it can be the App Review
  one) with made-up device names and documentation addresses. Public IPs from
  RFC 5737 ranges (`203.0.113.x`, `198.51.100.x`) where the UI shows a
  public IP. No real customer, hostname, email or IP in any shot.
- Capture from the **App Store build** (TestFlight), not a debug build, so
  the version and look match what reviewers install.

## Shot list (English set)

Order matters: 1 to 3 carry the listing.

| # | Shot | Menu state | Caption (optional, short) |
|---|---|---|---|
| 1 | Tray menu open, **Connected** | Header "● Connected", IP row, traffic, latency, "Peers: 3 direct, 1 relay", peer list visible | "Your devices, one private network" |
| 2 | **Exit node** submenu | "Connected through home-mac" in the header; exit submenu open with "home-mac" checked and "Don't use an exit node" below | "Use your own devices as exit nodes" |
| 3 | **Peer details** | One peer's submenu open: overlay address, path (direct), handshake age; click-to-copy visible | "See how every device is connected" |
| 4 | **Ping all peers** | "Ping: 4/4 peers answered · avg 18 ms" shown | "Check every device in one click" |
| 5 | **Share this Mac** | "Share this device's local network" and "Allow this device as exit node" both on | "Reach your home or office LAN" |
| 6 | **Several accounts** | Accounts submenu with two accounts, one active | "Switch between networks" |
| 7 | **Data declaration window** | The 5.4 screen (`vpn-consent-screen.md`) over the desktop | "Clear about your data" |

Optional 8: the sign-in QR menu ("Scan to log in"), only after the others,
never first (2.3.3).

Not to show: the console in a browser (it is not the app), Ask AI, billing,
plan names or prices (`listing.md`, 3.1.3), Wi-Fi or router telemetry (not in
the Mac app).

## Before capturing

- The consent screen (shot 7) and every row above must exist in the build.
  The window for shot 7 is built (`DataDeclaration.swift`, `75baa36`);
  capture it after its text is final (`vpn-consent-screen.md`, open
  decisions in `checklist.md`).
- Device names: use neutral ones (`home-mac`, `office-server`, `nas`,
  `raspberrypi`), not Apple product names as device names.
- Re-capture if the tray layout changes before submission.
