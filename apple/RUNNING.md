# Building, running and testing Wantastic for macOS

The app is a menu-bar app (`Wantastic.app`, bundle `app.wantastic.mac`)
with the packet tunnel app extension inside it
(`Contents/PlugIns/WantasticTunnel.appex`, bundle `app.wantastic.mac.tunnel`).
The Go core runs in the extension; the app links it too, only for the
sign-in ops `claim.wait` and `config.from_claim`. Both bundles carry the
privacy manifest (`docs/app-store/PrivacyInfo.xcprivacy`, a resource of each
target) and the app's Info.plist has `ITSAppUsesNonExemptEncryption = YES`.

## What you need

- Xcode (27.2 used) selected with `xcode-select`, and `xcodegen`
  (`brew install xcodegen`).
- Go with cgo, for the core.
- In the login keychain: "Apple Development: Kari Ouz (HGTSZ56MSZ)" (Debug)
  and "Apple Distribution: Wantastic LLC (7R6PNABZ7H)" (Release).
- In `~/Library/Developer/Xcode/UserData/Provisioning Profiles`: "Wantastic Mac
  Development", "Wantastic Tunnel Mac Development" (Debug, they list this
  Mac), "Wantastic Mac App Store" and "Wantastic Tunnel Mac App Store"
  (Release). Signing is manual; `project.yml` names the profiles.

## Build

From the repository root:

```sh
make apple-core                       # apple/core/libwantastic.a (arm64 + x86_64)
cd apple
xcodegen generate                     # Wantastic.xcodeproj from project.yml (gitignored)

# Debug (development signing), arm64 only:
xcodebuild -project Wantastic.xcodeproj -scheme Wantastic -configuration Debug \
  -derivedDataPath /tmp/wantastic-dd build
ditto /tmp/wantastic-dd/Build/Products/Debug/Wantastic.app build/Debug/Wantastic.app

# Release archive (Mac App Store signing), universal:
xcodebuild -project Wantastic.xcodeproj -scheme Wantastic -configuration Release \
  -derivedDataPath /tmp/wantastic-dd -archivePath /tmp/wantastic-build/Wantastic.xcarchive archive
```

Rebuild the core with `make apple-core` whenever Go code changes; Xcode does
not track `libwantastic.a`. Remove `/tmp/wantastic-dd` and
`/tmp/wantastic-build` when done; they take about 1 GB.

Package tests (no core needed):

```sh
cd apple && swift test
```

With Xcode selected this finds Swift Testing on its own. With only the
Command Line Tools, use `make -C apple test`, which adds the
`-plugin-path` flag.

## Check the signature

```sh
A=build/Debug/Wantastic.app      # or …/Wantastic.xcarchive/Products/Applications/Wantastic.app
codesign --verify --deep --strict --verbose=2 "$A"
for b in "$A" "$A/Contents/PlugIns/WantasticTunnel.appex"; do
  codesign -dvv "$b" 2>&1 | grep -E 'Identifier|Authority|TeamIdentifier'
  codesign -d --entitlements :- "$b" | plutil -p -
  security cms -D -i "$b/Contents/embedded.provisionprofile" | plutil -extract Name raw -o - -
done
```

Both bundles must show `TeamIdentifier=7R6PNABZ7H`, the App Group
`group.app.wantastic.mac` and `networkextension = [packet-tunnel-provider]`;
the app has `network.client`, the extension `network.client` and
`network.server`. Debug carries `get-task-allow`, Release does not. Both
have `Contents/Resources/PrivacyInfo.xcprivacy`, and
`plutil -p "$A/Contents/Info.plist" | grep ITSAppUsesNonExemptEncryption`
shows `true`.

## Run on this Mac

1. Copy the app to `/Applications` (any folder works for a development
   build; `/Applications` avoids a second copy being registered from
   DerivedData) and open it:
   `ditto build/Debug/Wantastic.app /Applications/Wantastic.app && open /Applications/Wantastic.app`.
   There is no Dock icon and no window: the Wantastic logo appears in the
   menu bar.
2. First launch shows the data declaration window ("Your data and
   Wantastic", guideline 5.4) and nothing else: no menu-bar item, no claim
   key, no network request, no VPN configuration. **Continue** records the
   acceptance and starts the app; closing the window (or Command-Q) quits
   without saving anything, and the window comes back next launch. It is
   shown again once after `DataDeclaration.currentVersion` is raised.
   About › "Your data and Wantastic…" opens it again (with Close).
3. Launching never asks to add the VPN configuration; it only loads one
   that exists. The system asks **"Wantastic" Would Like to Add VPN
   Configurations** on the first start after sign-in, or the first Connect
   on a Mac that has none (for example after it was removed in System
   Settings). Choose Allow and enter your password or use Touch ID. If you
   decline, the menu shows "Allow the VPN configuration: click Connect to be
   asked again", and Connect asks again.
4. If macOS asks whether Wantastic may access data from other apps (the
   App Group container), allow it.

### Local network access

On macOS 15 and later, local network privacy blocks traffic to devices on
the Mac's own network until the user allows it. Wantastic needs it for
direct (P2P) connections to devices on the same LAN and for asking the
router to open a port (NAT-PMP, UPnP). The text of the request is
`NSLocalNetworkUsageDescription` in both Info.plists (`project.yml`).

To check:

1. `plutil -p /Applications/Wantastic.app/Contents/Info.plist | grep NSLocalNetworkUsageDescription`
   (and the same for `Contents/PlugIns/WantasticTunnel.appex/Contents/Info.plist`)
   prints the text.
2. Connect, with another Wantastic device on the same LAN. The first
   same-LAN punch or router port-mapping request makes macOS ask
   **"Wantastic" would like to find and connect to devices on your local
   network**; choose Allow. Nothing is asked at install, only at the first
   local network access.
3. System Settings › Privacy & Security › Local Network lists **Wantastic**
   with its switch on. If it is off, turn it on and choose Disconnect and
   Connect again.
4. More › Copy diagnostics: the same-LAN peer shows `"path": "direct"`
   with a LAN endpoint (for example `192.168.1.x:port`), and the log has
   `Router port mapping:` when the router supports NAT-PMP or UPnP.

### Firewall stealth mode

More shows **Firewall stealth mode is on: pings to this Mac get no reply**
when the macOS firewall's stealth mode is on (System Settings
› Network › Firewall › Options). Pings from other devices then time out
while connections still work. The app only reads the state, in the
sandbox, and shows the notice only on a reliable signal:
`/Library/Preferences/com.apple.alf.plist` (`globalstate` and
`stealthenabled`), which exists up to macOS 14. On macOS 15 and later that
file is gone and the notice stays hidden. The `net.inet.tcp.blackhole` and
`net.inet.udp.blackhole` sysctls are not used: they can be set without
stealth mode, so they would show a wrong notice. `socketfilterfw` is not run
either: from the sandbox it reports the firewall as off. To check stealth
mode by hand, run
`/usr/libexec/ApplicationFirewall/socketfilterfw --getstealthmode` in
Terminal.

To start over: quit the app, remove "Wantastic" in System Settings › VPN,
and remove the App Group container
`~/Library/Group Containers/group.app.wantastic.mac` (it holds the account
configuration and the device key, so this signs the Mac out). To see the
data declaration again, also run
`defaults delete app.wantastic.mac dataDeclaration.acceptedVersion`.

## Sign in

With no account configuration in the App Group container
(`config.conf`), the app does what the daemon's tray does on a desktop that
is not signed in:

- The menu shows **○ Not signed in**, a QR code (**Scan to log in**) and
  **Log in in browser…**, in the tray's languages (English, French, Arabic,
  Spanish, German).
- **Log in in browser…** (or a click on the QR code) opens the console's
  approval page in the default browser:
  `https://console.wantastic.app/#desktop?claim_public_key=…&wantastic_server=…&hostname=…`.
  Scanning the QR code with the phone app works too.
- Approve the device in the console. The app is already waiting for the
  approval (the core's `claim.wait`, a minute at a time, again until
  approved), builds the account configuration (`config.from_claim`) and
  starts the tunnel with it as the `config` start option. The core saves it
  as `config.conf`; later starts (Connect, on-demand, after a reboot) use the
  saved one.

The device key is `device-claim-key.json` in the App Group container (mode
0600 from creation, the daemon's format), kept across launches so a relaunch
before or after approval picks up the same claim. A key file that cannot be
read as a key (cut off, empty keys) is moved aside to
`device-claim-key.json.bad` and a new key is made, so the Mac can still sign
in. The configuration from sign-in is passed to the tunnel's start only until
the core has saved `config.conf` (or the tunnel was seen up); later starts
use the saved one, so an account switched to in the tray stays.

The device identity both the app's claim and the extension's core present
is a random ID in `.device-id` in the App Group container (no `ioreg`; the
daemon keeps its machine-ID identity, so the daemon and the app on one Mac
are two devices).

## Test

- The menu's switch connects and disconnects; System Settings › VPN shows
  "Wantastic" connected.
- **Ping** and the peers submenu exercise the core through
  `sendProviderMessage`.
- `ifconfig | grep -A3 utun` shows the tunnel's address; `scutil --nc list`
  shows the configuration and its state.
- **Quit** stops the tunnel before the app exits.

## Logs

The extension (subsystem `app.wantastic.mac.tunnel`):

```sh
log stream --level debug --predicate 'subsystem == "app.wantastic.mac.tunnel"'
```

The app (sign-in, claim waits) and both together:

```sh
log stream --level debug --predicate 'subsystem == "app.wantastic.mac"'
log stream --level debug --predicate 'subsystem BEGINSWITH "app.wantastic.mac"'
```

The system's side of the tunnel (configuration, start and stop, extension
launch failures):

```sh
log stream --predicate 'subsystem == "com.apple.networkextension" OR process == "nesessionmanager"'
```

The Go core writes its own log in the App Group container:

```sh
tail -f ~/Library/Group\ Containers/group.app.wantastic.mac/wantastic-core.log
```

Past entries: `log show --last 10m --predicate 'subsystem BEGINSWITH "app.wantastic.mac"'`.
