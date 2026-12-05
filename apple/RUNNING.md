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
   The Wantastic logo appears in the menu bar and, on a launch by the user
   (Finder, Dock, Spotlight, `open`), the main window opens on Home
   (MAC_MAIN_WINDOW.md). A login-item launch stays in the menu bar.
   Opening the app again (Dock click, double-click, `open -a Wantastic`) or
   the tray's **Open Wantastic** (⌘O in its menu) brings the window back.
   Closing the window returns the app to menu-bar only (no Dock icon); the
   tunnel is unaffected. ⌘Q in the window asks: quit completely (stops the
   VPN, as the tray's Quit) or keep running in the menu bar.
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

## The main window and its fixtures

The window (Home, Peers, Devices with device pages and tools, Console,
Settings ⌘,) is `Sources/WantasticMacUI`, hosted by `App/MainWindowController.swift`.
The device pages read the hub's stored WUSP snapshot (one `GetDeviceState`
when a page opens, one `SyncDeviceState` on Refresh, no timers). SSH opens a
native terminal window (SwiftTerm 1.11.2 + swift-nio-ssh 0.15.3; Ed25519/ECDSA
host keys, curve25519 key exchange and AES-GCM only); Screen Share opens
`vnc://`, Remote Desktop a `.rdp` file in Microsoft's Windows App.

Xcode builds the SwiftPM build-tool plugins of the terminal dependencies
only after they are trusted; from the command line add
`-skipPackagePluginValidation` to `xcodebuild`.

Debug builds carry UI fixtures (no tunnel, Keychain, console or defaults are
touched). Launch the built binary directly:

```sh
A=/tmp/wantastic-dd-mac/Build/Products/Debug/Wantastic.app/Contents/MacOS/Wantastic
"$A" -UITestFixtures -UITestConnected -UITestLight -UITestSelect home      # prints WANTASTIC_WINDOW_ID=<n>
"$A" -UITestFixtures -UITestConnected -UITestDark -UITestDevice p3 -UITestTab wifi
WANTASTIC_LANG=ar "$A" -AppleLanguages '(ar)' -UITestFixtures -UITestConnected -UITestSelect home
screencapture -l <n> -o shot.png
```

While the screen is locked `screencapture` records black. Then let the
window draw itself: add `-UITestSnapshot <name>.png` (and optionally
`-UITestSnapshotDelay <s>`, `-UITestWindowSize <w>x<h>`); the app writes the
PNG to its container's `tmp` folder, prints `WANTASTIC_SNAPSHOT=<path>` and
quits. Vibrant parts (sidebar selection, toolbar switch, search field) do
not draw this way.

Put `-AppleLanguages` first: a flag without a value (`-UITestFixtures`)
would otherwise take the next argument as its value.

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

### IPv6-only (NAT64) test

App Review runs apps on an IPv6-only network with NAT64/DNS64 (guideline
2.5.5). The hub endpoint is an IPv4 literal, so the core synthesizes its
IPv6 address from the network's NAT64 prefix (`internal/device/nat64.go`).
To test it you need two Macs: one shares its internet as a NAT64 network,
the other runs Wantastic on it.

1. On the sharing Mac (connected by Ethernet, or any second interface):
   System Settings › General › Sharing, then **hold Option and click the ⓘ
   next to Internet Sharing**. With Option held the sheet shows **Create
   NAT64 Network**; turn it on, share the connection to Wi-Fi, set a network
   name and password, and turn Internet Sharing on. [VERIFY the exact place
   of the Option-click on the macOS version you use; on older releases it
   was Option-clicking "Internet Sharing" in the Sharing pane.]
2. On the test Mac, join that Wi-Fi network and check it is IPv6-only:
   `ipconfig getifaddr en0` prints nothing (or only a `169.254.x.x`
   address), and `dig AAAA ipv4only.arpa +short` answers
   `64:ff9b::c000:aa` and `64:ff9b::c000:ab` (DNS64 works).
3. Connect Wantastic. The extension's log shows
   `Hub <ipv4>: IPv6-only network, dialing it through NAT64 64:ff9b::/96 at
   64:ff9b::…` (see "Logs"), the menu shows "Connected", and **Ping all
   peers** answers.
4. Move between the NAT64 network and a normal one with the tunnel up: the
   log shows `Hub endpoint … -> … after the network change` and the tunnel
   reconnects without a manual Disconnect.
5. Check the tray's other features on the NAT64 network too (sign-in,
   console, exit node): reviewers test everything there.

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

## The direct (Developer ID) flavour

`WantasticDirect` is the same app with a system extension instead of the
appex, Sparkle self-update and the move from the wantasticd daemon
(`docs/macos-native-migration.md`). It has its own project,
`project-direct.yml` → `WantasticDirect.xcodeproj` (gitignored), so that
only it resolves Sparkle: `Wantastic.xcodeproj` (the App Store app and iOS)
never fetches it. Sparkle is pinned to one version (`exactVersion`) and one
revision (`Direct/Package.resolved`, tracked). Until the Developer ID
certificates and profiles exist, build it unsigned:

```sh
make -C .. apple-core && xcodegen generate --spec project-direct.yml
mkdir -p WantasticDirect.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
cp Direct/Package.resolved WantasticDirect.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/
xcodebuild build -project WantasticDirect.xcodeproj -scheme WantasticDirect -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath /tmp/wantastic-dd \
  -disableAutomaticPackageResolution -packageAuthorizationProvider netrc CODE_SIGNING_ALLOWED=NO
```

`-disableAutomaticPackageResolution` builds exactly the pinned revision or
fails. `-packageAuthorizationProvider netrc` keeps SwiftPM from reading a
github.com keychain item to download Sparkle's binary (on a Mac with such an
item it otherwise waits on a keychain prompt). To move to another Sparkle
release, change `exactVersion`, resolve once without
`-disableAutomaticPackageResolution`, and commit the new
`Direct/Package.resolved` after review. The Debug app is called
`Wantastic Direct.app`, so it never replaces `/Applications/Wantastic.app`.
Do not copy it to /Applications or activate its extension on a Mac that runs
the daemon: the migration would remove the daemon.
