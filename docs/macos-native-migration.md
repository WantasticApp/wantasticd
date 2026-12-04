# macOS: from the TUN daemon to the native app

Status: **approved 2026-12-04** (owner accepted D1–D10 as recommended);
implementation in progress, everything inert until the owner actions in
section 7 are done (section 8 lists what exists). Owner decision being
implemented: one `wantasticd` release changes its macOS update path. Instead
of replacing the daemon binary, it installs the native Wantastic app
(Developer ID, notarized, the "direct" flavour) and hands the device over to
it. From then on the native app updates itself. The Mac App Store flavour
stays separate and never updates itself (App Review 2.4.5).

Team `7R6PNABZ7H` (Wantastic LLC). Developer ID certificates are not on this
Mac yet. The notary key secrets (`MACOS_NOTARY_*`) are in GitHub.

Decisions marked **[owner]** were recommendations (D1–D10 in section 7); the
owner accepted all of them as recommended on 2026-12-04.

---

## 0. What exists today (the facts this design rests on)

**Daemon on macOS** (`install.sh`, `installer/macos/scripts/postinstall`):

| What | Where |
|---|---|
| Binary | `/usr/local/bin/wantasticd` (+ `wantasticd.previous` after an update) |
| System service | `/Library/LaunchDaemons/com.wantastic.wantasticd.plist`, `connect --config … --tray=false`, `KeepAlive`, `AbandonProcessGroup` |
| Menu-bar tray | `/Library/LaunchAgents/com.wantastic.tray.plist` (`wantasticd tray`, per GUI user) |
| State dir (root, 0700) | `/Library/Application Support/Wantastic/` (`auth.PersistentDir()` for euid 0) |
| Logs | `/Library/Logs/Wantastic/wantasticd.log` |
| Opt-out markers | `/Library/Application Support/Wantastic/no-tray` |
| Local API | `127.0.0.1:9034` (port in `/tmp/wantasticd_ipc_port`), **no authentication**, CORS middleware |

**Identity files** in the state dir. All of them must move to the native app
for the Mac to stay the same device:

| File | What it holds | Why it matters |
|---|---|---|
| `config.conf` | active account: WireGuard private key, `device_id`, server, addresses | the hub knows a device by its WireGuard public key |
| `accounts/index.json`, `accounts/<id>.conf`, `accounts/<id>.key` | other accounts; pending (unclaimed) keys | multi-account (`internal/accounts`) |
| `exitnode.json` | exit-node offer/use state | `internal/device/exitnode.go` |
| `device-claim-key.json` | claim key of a Mac waiting for sign-in | `cmd/wantasticd/main.go` |
| `device-public-key`, `serial-number` | `internal/auth/persistence.go` | reported identity |
| `network-speed.json`, `wusp-datamodel.v2.cache` | caches | optional |
| `.device-id` | usually **absent** on a Mac | see below |

**Device ID.** The daemon's `auth.HashedDeviceID()` hashes `machineid.ID()`
(IOPlatformUUID, through `ioreg`). The embedded core (`UseStateDirIdentity`)
cannot run `ioreg` and hashes a random ID kept in `<stateDir>/.device-id`
instead. The hashed ID is used for every claim: first sign-in
(`registerAndDecryptConfig`), claim polling (`WaitClaimConfig`) and adding an
account (`api_accounts.go` `checkAccountClaim`). `config.conf` keeps its own
`device_id`, but a pending account claim or a later "add account" from the
native app would present a **different** device unless the native core gets
the same raw ID. So the handover **must** write `machineid.ID()` into
`<stateDir>/.device-id` (only if absent). `stateDirDeviceID()` then returns
the same raw value, and `HashedDeviceID()` and `ProtectedDeviceID()` give
the same results as in the daemon.

**Daemon updates** (`internal/update`, `internal/agent/agent.go`): one hourly
check of `https://get.wantastic.app/latest` (a single marker for every
platform). Then `wantasticd-darwin-<arch>.tar.gz` is downloaded from the
tag's directory and `self-update.sh` swaps the binary (`launchctl kickstart
-k`, health check, rollback). Skipped when `auto_update` is off or the core
is embedded.

**Native app today** (`apple/project.yml`): `Wantastic` (`app.wantastic.mac`)
plus `WantasticTunnel.appex` (`app.wantastic.mac.tunnel`). Both are
sandboxed, App Group `group.app.wantastic.mac`, NE value
`packet-tunnel-provider`, deployment target macOS 14.0. Signing: Apple
Development for Debug, Apple Distribution for Release (Mac App Store). The
app and the appex share the App Group container: the app's claim key and
the extension's core state are in one directory (`TunnelConfiguration.stateDirectory()`,
`SignIn.isSignedIn(stateDir:)`).

**This Mac**: macOS 27.0.1, Xcode 27.2, xcodegen 2.46.0, SIP on.
Identities: `Apple Development: Kari Ouz (HGTSZ56MSZ)` (OU `7R6PNABZ7H`)
and `Apple Distribution: Wantastic LLC`. No Developer ID.
`/Applications/Wantastic.app` is an `app.wantastic.mac` development build
with the appex (must not be replaced). The daemon is installed here too.

---

## 1. Flavours

### 1.1 What differs

| | App Store ("store") | Direct ("direct") |
|---|---|---|
| Signing | Apple Distribution, MAS profiles | Developer ID Application, **Developer ID** profiles, notarized + stapled |
| Tunnel packaging | app extension (`.appex` in `Contents/PlugIns`) | **system extension** (`.systemextension` in `Contents/Library/SystemExtensions`) |
| NE entitlement value | `packet-tunnel-provider` | `packet-tunnel-provider-systemextension` (Release). Debug, signed Apple Development, uses the value **without** the suffix |
| Extra app entitlement | none | `com.apple.developer.system-extension.install` |
| Tunnel process | runs as the user, with the app | runs as **root**, system-wide, like a launchd daemon. Stays up across logout |
| Shared state | App Group container (same user) | no shared container (see 1.4) |
| App ↔ tunnel channel | `sendProviderMessage` (tunnel running), App Group files | `sendProviderMessage` + an XPC Mach service (`NEMachServiceName`) that works while the tunnel is down |
| Install location | anywhere (MAS puts it in /Applications) | **must be in /Applications**: the system checks this when it activates the extension |
| First-run approvals | VPN configuration | system extension (System Settings, admin), then VPN configuration |
| Updates | App Store only. No updater code linked | Sparkle 2 (section 3) |
| Migration from the daemon | no | yes (section 2) |

Why a system extension: TN3134 lists the macOS packet tunnel **app
extension** as "App Store only". The system extension supports both App
Store and Developer ID. So Developer ID requires the system extension.
(The store flavour could also use a system extension, but its review pack
is written for the appex. Keep the appex there.)

### 1.2 Bundle IDs: separate, not reused

**Decision: the direct flavour gets its own IDs.** Tailscale does the same:
its standalone build is `io.tailscale.ipn.macsys`, its App Store build
`io.tailscale.ipn.macos` (its system extension is visible in
`systemextensionsctl list` on this Mac).

| | Store | Direct |
|---|---|---|
| App | `app.wantastic.mac` | `app.wantastic.mac.direct` |
| Tunnel | `app.wantastic.mac.tunnel` (appex) | `app.wantastic.mac.direct.tunnel` (system extension) |
| App Group | `group.app.wantastic.mac` | `7R6PNABZ7H.app.wantastic.mac.direct` (macOS-style, team-prefixed. DTS: a sandboxed sysex's group must start with the team ID) |
| `NEMachServiceName` | — | `7R6PNABZ7H.app.wantastic.mac.direct.tunnel` (must be an immediate child of the App Group) |
| VPN config `providerBundleIdentifier` | `app.wantastic.mac.tunnel` | `app.wantastic.mac.direct.tunnel` |

Why not reuse `app.wantastic.mac`:

1. **A user can have both.** Two bundles with one ID make Launch Services
   pick one arbitrarily (open, login item, URL handlers). The MAS copy and
   the direct copy are signed by different certificates, so their
   designated requirements differ. Keychain items and TCC grants made by
   one then prompt or fail for the other.
2. **Extension IDs collide.** An extension's ID is prefixed by its app's
   ID. With a reused app ID, the direct system extension and the store
   appex would live under the same prefix, and `NETunnelProviderManager.loadAllFromPreferences()`
   (filtered by app) would show each app the other's VPN configuration,
   whose provider it does not contain.
3. **Profiles.** One App ID would need both an MAS profile with
   `packet-tunnel-provider` and a Developer ID profile with
   `-systemextension`. Mixing them up fails at launch ("a Mac App Store
   profile with a Developer ID app won't work", DTS). Separate IDs make a
   mix-up impossible.
4. **Testing on this Mac.** `/Applications/Wantastic.app` is an
   `app.wantastic.mac` build that must stay. A direct dev build must be
   able to sit beside it.

Cost: two more App IDs, two more profiles (×2 for development), and the
console sees a different app ID per flavour (cosmetic).

**Same file name.** Both flavours are called "Wantastic", and both want
`/Applications/Wantastic.app`. Rules:

- The migration installs the direct app at `/Applications/Wantastic.app`
  **only if that path is free or already holds `app.wantastic.mac.direct`**.
  It never overwrites a bundle with another ID: a MAS copy
  (`Contents/_MASReceipt`), a dev build like the one on this Mac, or
  anything else. In those cases the Mac stays on the daemon and reports
  `migration: blocked_foreign_app` (status, log, tray). What to do with
  "daemon + MAS app" Macs is an **[owner]** decision (D6).
- Debug builds of the direct flavour use the product name `Wantastic
  Direct` (`/Applications/Wantastic Direct.app`), so they never touch the
  store build.
- Each app detects the other (`NSWorkspace.urlForApplication(withBundleIdentifier:)`).
  If the other one's tunnel is connected, it does not connect and says
  why. Two tunnels with overlapping routes must not run at once.

### 1.3 One codebase: how the flavours are built

`apple/project.yml` is shared with the iOS team, who are adding targets now.
Rules: **only add**. Do not touch the existing targets, the top-level
`settings`, or `configs` (a top-level `configs:` block would change every
target's configuration list, the iOS ones too).

As built (after review): the direct targets live in their own spec,
`apple/project-direct.yml` → `WantasticDirect.xcodeproj`, so only that
project resolves Sparkle; `Wantastic.xcodeproj` (App Store app and iOS)
never fetches it. Sparkle is pinned with `exactVersion: "2.10.1"` and the
resolved revision is tracked in `apple/Direct/Package.resolved`; the build
copies it into the generated project and runs with
`-disableAutomaticPackageResolution`, so a release builds exactly that
revision or fails (`apple/RUNNING.md`, `scripts/build-mac-direct.sh`).

The direct entries (outline; the YAML is in `project-direct.yml`):

```yaml
packages:
  Sparkle:                       # project-direct.yml only
    url: https://github.com/sparkle-project/Sparkle
    exactVersion: "2.10.1"

targets:
  WantasticDirect:               # added: application, macOS
    type: application
    sources: [App, Direct/App, ../docs/app-store/PrivacyInfo.xcprivacy]
    dependencies:
      - target: WantasticDirectTunnel   # xcodegen embeds a system-extension
        embed: true                     # in Contents/Library/SystemExtensions
      - package: Sparkle
      - (the same WantasticPackage products as Wantastic)
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: app.wantastic.mac.direct
        SWIFT_ACTIVE_COMPILATION_CONDITIONS: $(inherited) WANTASTIC_DIRECT
      configs:
        Debug:   { PRODUCT_NAME: "Wantastic Direct", CODE_SIGN_IDENTITY: Apple Development,
                   CODE_SIGN_ENTITLEMENTS: Direct/App/Debug.entitlements,
                   PROVISIONING_PROFILE_SPECIFIER: Wantastic Direct Mac Development }
        Release: { PRODUCT_NAME: Wantastic, CODE_SIGN_IDENTITY: Developer ID Application,
                   CODE_SIGN_ENTITLEMENTS: Direct/App/Release.entitlements,
                   PROVISIONING_PROFILE_SPECIFIER: Wantastic Direct Developer ID }
  WantasticDirectTunnel:         # added: system extension, macOS
    type: system-extension
    sources: [TunnelExtension/PacketTunnel.swift, Direct/Tunnel]
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: app.wantastic.mac.direct.tunnel
        PRODUCT_MODULE_NAME: WantasticTunnelExtension
      configs: (Debug/Release entitlements and profiles as above)
```

Notes for the implementer:

- **Compile flags do not reach SwiftPM modules.** `SWIFT_ACTIVE_COMPILATION_CONDITIONS`
  on an Xcode target does not apply to the `WantasticPackage` products
  (`WantasticTunnel`, `WantasticControl`, …). So `#if WANTASTIC_DIRECT`
  only works in target sources (`apple/Direct/**`, `apple/App`). Package
  code gets the difference injected at startup. For example,
  `TunnelConfiguration.stateDirectory` becomes a settable provider: the
  appex keeps the App Group, the sysex sets `/Library/Application Support/Wantastic`.
  Do not add `#if` to package code, and do not edit files the iOS
  extension uses without checking with that team.
- Sysex entry point (`Direct/Tunnel/main.swift`):
  `NEProvider.startSystemExtensionMode()`, then start the `NSXPCListener`
  on the `NEMachServiceName`, then `dispatchMain()`. The principal class is
  the existing `PacketTunnel`. Sysex `Info.plist`: `CFBundlePackageType`
  `SYSX`, `NetworkExtension` → `NEMachServiceName`, `NEProviderClasses` →
  `com.apple.networkextension.packet-tunnel` = `$(PRODUCT_MODULE_NAME).PacketTunnel`.
- **Each direct target has its own `Info.plist`**: `Direct/App/Info.plist`
  for `WantasticDirect` and `Direct/Tunnel/Info.plist` for
  `WantasticDirectTunnel`. xcodegen writes the file named in a target's
  `info: path:` from its `properties`, so a direct target pointing at
  `App/Info.plist` or `TunnelExtension/Info.plist` would overwrite the store
  targets' plists with direct values (and the other way round on the next
  generate). The direct targets therefore exclude `App/Info.plist`,
  `App/Wantastic.entitlements` and the appex's plist from their sources.
- App `Info.plist` adds `NSSystemExtensionUsageDescription` (the approval
  text), `SUFeedURL`, `SUPublicEDKey`, `SUEnableInstallerLauncherService`,
  `SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`.
- Entitlements (Release; Debug is the same minus `-systemextension`):
  - app: sandbox, `network.client`, the direct App Group,
    `networkextension = [packet-tunnel-provider-systemextension]`,
    `system-extension.install`, Sparkle's
    `temporary-exception.mach-lookup.global-name = [app.wantastic.mac.direct-spks, app.wantastic.mac.direct-spki]`.
  - sysex: sandbox, `network.client`, `network.server`, the direct App
    Group, `networkextension = [packet-tunnel-provider-systemextension]`,
    `temporary-exception.files.absolute-path.read-write = ["/Library/Application Support/Wantastic/"]`
    (see 1.4).
  - Xcode does **not** add the `-systemextension` suffix by itself (DTS).
    It must be in the Release entitlements file, and the Developer ID
    profile must allow it.
- Sandbox for the direct **app**: keep it on. It costs Sparkle's two
  mach-lookup exceptions and `SUEnableInstallerLauncherService`. In return
  the two flavours keep one entitlement shape and one tested code path.
  Developer ID would allow dropping it, and that is the fallback if
  Sparkle's sandboxed installer misbehaves. **[owner]** (D4).
- The direct sysex (Go core inside) has **no** self-update in the core.
  `device.Embedded()` already turns the Go updater off. Sparkle updates
  the app, and the app updates the sysex (3.4).

### 1.4 Where the direct flavour keeps its state

The sysex runs as root and the app as the user, so an App Group container
is **not shared**: root's is under `/var/root/Library/Group Containers/…`,
the user's under `~/Library/Group Containers/…` (DTS, "Network Extension
Provider Packaging"). Today's code assumes one shared container, so the
direct flavour needs a deliberate choice:

- **Preferred: the sysex uses `/Library/Application Support/Wantastic/`
  as its state directory**, the daemon's own directory, through a
  sandbox temporary-exception (read-write) entitlement. Developer ID builds
  may carry temporary exceptions. The handover is then not a copy at all:
  the native core opens the files the daemon already uses. Rollback is
  free (the daemon still has them). The device identity cannot get out of
  sync. Fresh direct installs (no daemon ever) create the same directory.
- **Fallback** (if the exception is refused at activation or by
  sandbox/TCC on some macOS version): the sysex uses root's App Group
  container, and imports once (section 2.5, "copy variant").

The app never reads tunnel state from files in the direct flavour. It asks
the sysex over XPC (`NEMachServiceName`, `NSXPCConnection(machServiceName:options: .privileged)`).
The XPC side runs the same `wt_request` ops: `status`, `accounts`,
`claim.wait`, `config.from_claim`, plus `has_config` and the migration ops.
Claims therefore run in the sysex, against the sysex's `.device-id`. The
app's own container keeps only app things (console session, response
cache). The listener checks every peer's code signature (audit token,
requirement: team `7R6PNABZ7H` and identifier `app.wantastic.mac.direct`),
because the Mach service is in the global namespace. Verify in testing
that launchd starts the sysex on demand for its Mach service while no
tunnel runs, as Apple's SimpleFirewall sample relies on.

---

## 2. Migration: daemon → native app

### 2.1 Who migrates

The release with the new updater is called **M** below. M ships through the
normal tarball path: that is how v1.0.100 Macs get the new code. Every
later daemon release keeps the migration code.

A daemon on macOS migrates when **all** of these hold. Each check runs on
every hourly update tick:

1. `runtime.GOOS == darwin`, macOS ≥ 14.0 (the app's deployment target).
   On macOS 12–13 nothing changes: the daemon keeps updating itself from
   the darwin tarballs, which therefore **keep being published**.
2. `auto_update` is on, and the opt-out marker
   `/Library/Application Support/Wantastic/no-native` is absent (same
   pattern as `no-tray`; for admins and CLI-only Macs).
3. The rollout file `https://get.wantastic.app/mac/migration.json` exists,
   has a valid EdDSA signature (3.2), says `enabled`, and this device's
   bucket (`HashedDeviceID` → 0–99) is below `percent`. **No file means
   off**, so M is inert until the owner publishes it. The signed
   `issued_at` must be present, not more than a day ahead, not older than
   60 days, and not older than the newest `issued_at` this daemon accepted
   before (kept in `state.json` as `rollout_issued_at`, saved even when the
   file says off). A replayed older `enabled: true` therefore cannot undo a
   later kill switch, and a file nobody renews expires to off: while a
   rollout runs, the owner re-runs `mac-migration.yml` at least every 60
   days.
4. `/Applications/Wantastic.app` is absent or is `app.wantastic.mac.direct`
   (1.2).
5. The state machine (2.3) is not `deferred` or `done`, and not in back-off.

`sudo wantasticd migrate --now` skips check 3 (test Macs, support), but not
the others. `wantasticd migrate --status` prints the state. `/latest` is
not involved, so Linux, Windows and older daemons never see any of this.

Each tick does at most one thing: a normal daemon update **or** a migration
step. The daemon keeps updating itself while a migration is pending, so
fixes still reach it.

### 2.2 Download and verify (Go, root)

The daemon is a small Sparkle-feed client. It uses the **same feed, archive
and signing key** as the native self-update (section 3), so there is one
artifact and one key:

1. GET `https://get.wantastic.app/mac/appcast.xml`. Verify the feed
   signature (`SURequireSignedFeed` format). Take the newest item on the
   default channel whose `sparkle:minimumSystemVersion` ≤ this macOS.
2. Download the enclosure (`Wantastic-macos-<version>.zip`, ≤ 256 MiB,
   the same bound as today) into `/Library/Application Support/Wantastic/migration/download/`.
3. Verify `sparkle:edSignature` (Ed25519 over the archive bytes) with the
   public key built into the daemon (`crypto/ed25519`). Check the length.
4. `ditto -x -k` into a root-only staging directory on the same Data
   volume as /Applications: `<state dir>/migration/staging-<rand>/` (0700).
   Not in `/Applications`, which admins can write: an admin could swap a
   staging directory there between the checks and the chown (a hard link
   to a root-owned file would then be chowned to the user). The state
   directory and `migration/` must be real directories owned by root and
   not group- or other-writable, or the install stops. The chown (step 1
   of 2.4) also runs here and refuses any regular file with more than one
   link. The final rename into `/Applications` fails on EXDEV rather than
   copy.
5. Check the staged bundle, all of it, before anything is installed:
   - `codesign --verify --deep --strict` on the app **and** on
     `Contents/Library/SystemExtensions/app.wantastic.mac.direct.tunnel.systemextension`.
   - `codesign --verify -R '=anchor apple generic and identifier "app.wantastic.mac.direct" and certificate leaf[subject.OU] = "7R6PNABZ7H" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]'`
     (Developer ID Application, our team, our ID). Same check for the
     sysex with its identifier. The leading `=` marks the argument as
     requirement **text** (without it codesign reads a file path). It must
     be a separate argument after `-R`: the attached shell form
     `-R='=anchor …'` reaches codesign as `-R==anchor …` and fails with
     "unexpected token: =" (checked on macOS 27). The daemon passes `-R`
     and `=<text>` as two argv elements. Exit status 3 with "failed to
     satisfy" is a rejection; any other failure is an error, never a pass.
   - `spctl --assess --type execute -vv` must say `accepted` and
     `source=Notarized Developer ID` (the ticket is stapled, so this works
     offline).
   - `CFBundleShortVersionString` and `CFBundleVersion` match the appcast
     item. `LSMinimumSystemVersion` ≤ this macOS.
6. Any failure: delete the staging and download directories, log it, back
   off (1 h, 4 h, 24 h), stay on the daemon.

An app already at `/Applications/Wantastic.app` is used as it is (no
download) only when it passes the same identity checks as step 5 (both
signatures, our team's Developer ID requirement, notarization; its version
may be newer than the item, as after a Sparkle update). Its Info.plist alone
is never trusted: one that does not verify is replaced by a verified
download.

The daemon downloaded the archive itself, so it carries no quarantine
attribute. Gatekeeper therefore does not assess it at first launch, which
is why step 5 does that check explicitly.

### 2.3 State machine

Persisted in `/Library/Application Support/Wantastic/migration/state.json`
(root-owned, 0644, no secrets, so the tray and the app can read it). It
lives on disk because the daemon restarts (self-updates, reboots) during a
migration.

```
idle → downloading → installed → waiting_user → ready → released → committed → done
                                      │            │        │
                                      │            │        └─ lease expired / abort → ready (daemon tunnel back up)
                                      │            └─ app reports failure → waiting_user
                                      └─ N days without approval → deferred (daemon keeps running, polite re-prompts)
any state → blocked_* (foreign app, no GUI user, macOS too old): stays on daemon, re-checked daily
```

### 2.4 The handover, step by step

The key rule: **one WireGuard key, one live tunnel.** The daemon and the
native core use the same key. If both run, the hub sees the peer jump
between two endpoints (the known peer-IP-jumping class), so the two never
overlap.

1. **Install** (`installed`). First check for a logged-in GUI user (the
   console user, `stat -f %u /dev/console`, not root and not the login
   window). No console user (headless Mac, login window):
   `blocked_no_gui_user`, nothing is downloaded or installed, retried
   hourly. The install needs the user anyway (ownership below, approvals
   in step 3), so checking here keeps an app nobody can approve off
   headless Macs. Then rename the staged bundle into place:
   `<state dir>/migration/staging-<rand>/Wantastic.app` →
   `/Applications/Wantastic.app`. This is one `rename(2)` on one volume, so
   the path never holds half an app. Owner: the console user, group
   `admin`, modes as `ditto` left them (what a Finder drag-install gives).
   With that ownership Sparkle can later update without an admin prompt.
   Root-owned would make every update ask for a password. Write `.device-id`
   (`machineid.ID()`) into the state dir if absent (section 0). Create the
   handover token: `migration/token`, 32 random bytes, root 0600.
2. **Open the app for the user** (`waiting_user`). The running Go tray (a
   user process) runs `open -b app.wantastic.mac.direct --args --migrate`.
   Without a tray (`no-tray`), the daemon runs `launchctl asuser <console
   uid> /usr/bin/open -b … --args --migrate`. The daemon never opens UI
   itself. (The console-user check is in step 1, before anything is
   installed.)
3. **The app in migration mode**. It shows one window, "Wantastic is
   moving to the new app", with what will happen and what the user must
   approve, and does not add its menu-bar item yet (two icons would
   confuse). The Go tray adds a row "Finish moving to the new Wantastic
   app…" that reopens this window.
   1. `OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: "app.wantastic.mac.direct.tunnel")`.
      macOS 14 shows "System Extension Blocked" with Allow in Privacy &
      Security. macOS 15 and later: System Settings → General → Login
      Items & Extensions → Network Extensions (toggle). Both need an
      administrator. A standard user sees "ask an administrator to
      approve". The delegate handles `needsUserApproval`, `willCompleteAfterReboot`
      (window: "restart to finish", the daemon stays) and errors.
   2. Over XPC: `migrate.check`. The sysex opens the state dir and
      validates `config.conf` and `accounts/` exactly as the core would
      (`config` parse, index parse, keys decode). It then returns the
      handover token, read from `migration/token`, only to a peer that
      passes the code-signature check (1.4). The token never travels
      over the unauthenticated local API in the other direction.
   3. Create and save the `NETunnelProviderManager`
      (`providerBundleIdentifier = app.wantastic.mac.direct.tunnel`, on-demand
      **off** for now). The user sees "Wantastic would like to add VPN
      configurations" and must allow it.
   4. `POST 127.0.0.1:<ipc port>/api/migration/ready` with header
      `X-Wantastic-Migration: <token>`. → `ready`.
4. **Release** (`released`). The app calls `/api/migration/release`. The
   daemon stops its WireGuard device and DNS/route changes but stays
   alive: launchd job loaded, API up. It takes a **lease of 180 s**. Account
   changes on the daemon API are refused from now on (`409 migrating`), so
   the files cannot change under the native core.
5. **Native start.** The app starts the tunnel (no start options: the core
   reads `config.conf` from the state dir). It waits for the core's
   `status` to report the hub handshake and the overlay address.
6. **Commit** (`committed`). The app calls `/api/migration/commit`. The
   daemon does **not** take the app's word for it. Before committing it
   checks, as root:
   - `systemextensionsctl list` shows `7R6PNABZ7H app.wantastic.mac.direct.tunnel … [activated enabled]`
     (the output format is not an API: a parse failure is not a pass);
   - `scutil --nc list` shows the Wantastic configuration `Connected`;
   - end to end: 3 pings to the hub's overlay address succeed. With its
     own device down, those can only go through the native tunnel.
   All pass → write `committed`, then start the finish script (step 7).
   Any fail → treat it as an abort.
7. **Finish** (`done`). An embedded `migrate-finish.sh`, started detached
   like `self-update.sh` (own session, output to a file; the plist already
   has `AbandonProcessGroup`). It is idempotent, so a crash part-way is
   safe to repeat:
   1. `launchctl bootout gui/<uid>/com.wantastic.tray` for each GUI
      session, then `rm /Library/LaunchAgents/com.wantastic.tray.plist`.
   2. `rm /Library/LaunchDaemons/com.wantastic.wantasticd.plist`, then
      `launchctl bootout system/com.wantastic.wantasticd` (this ends the
      daemon; the script survives).
   3. Remove `/usr/local/bin/wantasticd` and `.previous`, then
      `pkgutil --forget app.wantastic.wantasticd`. Whether to leave a CLI
      shim is **[owner]** (D7).
   4. **Keep** `/Library/Application Support/Wantastic/`: it is now the
      sysex's state. Remove only `no-tray`, `migration/token`,
      `migration/download/`, and `/tmp/wantasticd_ipc_port`. Keep the
      logs.
   5. `state.json` → `done`. The app then leaves migration mode, shows
      its tray, registers its login item (`SMAppService.mainApp`), and
      turns on-demand on if the daemon had been always-on.
   If launchd restarts a daemon whose state is `committed` (crash between
   steps), the daemon does **not** bring its tunnel up. It runs the finish
   script again.

**Abort and lease expiry.** If the lease runs out without a commit, if
`/api/migration/abort` is called, if `release` fails, if the commit checks
fail, or if the daemon restarts while `released`: the daemon rolls back,
always in this order (one key, one live tunnel):
1. it marks the state `rolling_back` (still `released`: its Connect stays
   refused, a commit is refused, and the system extension refuses to start
   the native tunnel);
2. it stops the direct app's VPN service itself, as root
   (`scutil --nc stop <id>` for each `[VPN:app.wantastic.mac.direct]`
   service, never the store app's), and waits up to 20 s until
   `scutil --nc list` reports it `Disconnected` (or `Invalid`, or no such
   service);
3. only then it saves the aborted state;
4. and only then brings its own tunnel back.

When step 2 cannot confirm the stop, the daemon's tunnel stays down and the
rollback is retried every 30 s (at daemon start: the daemon waits without a
tunnel and rechecks every 15 s). The state returns to `ready`. The app
stops the native tunnel if it started it. After 3 failed attempts the
state becomes `waiting_user` with back-off and the error shows in the
window. The lease runs in the daemon, so a crashed or quit app can never
leave the Mac without a tunnel for more than 180 s.

**Local API safety.** The API has no authentication and allows CORS. All
`/api/migration/*` endpoints need the token. They refuse any request that
carries an `Origin` header (a browser page) and allow one `release` per 10
minutes. A forged `commit` gets nowhere, because the daemon verifies
independently. `/api/status` gains a read-only `migration` object (state,
since, last error) for the tray and `wantasticd status`.

### 2.5 Identity handover details

- **Shared-directory variant (preferred).** Nothing is copied. The only
  write is `.device-id` (step 1). The daemon owns the files until
  `released`. While released, nothing may change them (account API
  refused). After `committed` the sysex owns them. Rollback (abort) needs
  no copying.
- **Copy variant (fallback, only if the file exception is unusable).** The
  sysex's `migrate.import` copies the identity files listed in section 0
  from the daemon's directory into its own container:
  1. Refuse if the container already has a `config.conf` that is not from
     a previous import of this same manifest. A native install that is
     already signed in is never overwritten; this is reported to the user.
  2. Copy into `<container>/.import-<rand>/` (0600, `fsync` each file,
     then the directory), validate as in 2.4 step 3.2, and write `.device-id`.
  3. Rename each file into place with `config.conf` **last**, because its
     presence is what "signed in" means to the core. Then write
     `migrated-from-daemon.json` (manifest hash, time, daemon version).
  4. A leftover `.import-*` directory without the marker is deleted and
     the import redone. The daemon keeps its originals until `done`, then
     deletes the key files. The rollback window is the time before `done`.

### 2.6 When the user does not approve: deferral and polite re-prompts

Nothing irreversible happens before `released`. Until then the daemon is
the live tunnel and the installed app is inert: no VPN configuration, no
login item. So "rollback" here only means the daemon stays in charge.

- Re-prompt schedule while `waiting_user`: the Go tray reopens the
  migration window on days 0, 1, 3, 7 and 14, only while a user is logged
  in and the Mac has been idle for under 5 minutes (they are at it). It
  posts at most one notification per prompt. The tray row is always there.
- After **N = 14 days** **[owner]**: `deferred`. No more automatic windows.
  A passive tray row stays, and a reminder notification comes every 30
  days. The app stays installed **[owner]** (D5: or the daemon removes the
  app it installed when the sysex was never activated).
- The user moved the app to the Trash: `deferred` at once. It is not
  reinstalled for 30 days, then offered once more. Repeated refusal =
  `deferred` for good (the `migrate --now` command still works).
- The user declined the VPN configuration or the system extension: the
  same schedule as `waiting_user`.
- The sysex was approved but the native tunnel fails to start: abort
  (2.4), the daemon stays, and the error goes into the window and to
  `wantasticd status` for support.

### 2.7 Daemon code changes (outline)

- `internal/update/native_darwin.go` (+ `native_other.go` stub): appcast
  parse (`encoding/xml`), Ed25519 feed and archive checks, download,
  `ditto`, `codesign`/`spctl` checks, install by rename.
- `internal/update/migration_darwin.go` (+ stub): state machine, rollout
  bucket, token, `.device-id` seed, lease, the embedded `migrate-finish.sh`.
- `internal/agent/agent.go` `runUpdateChecker`: on darwin, a migration step
  before `CheckAndUpdate`. `api.go`: `/api/migration/*` and the `migration`
  status object. `api_accounts.go`: refuse changes while released.
- `cmd/wantasticd`: `migrate [--now|--status|--abort]`.
- `pkg/runner` tray: the row, the window reopen and the notification.
- Linux and Windows: build-tag stubs only. `go test -tags nosystray ./...`
  on Linux (CGO off) and the Windows workflow must still pass unchanged.
  `self-update.sh` is not touched.

---

## 3. Native self-update (direct flavour)

### 3.1 Mechanism: Sparkle 2 **[owner]**

**Recommendation: Sparkle 2** (`SPUStandardUpdaterController`, SwiftPM),
linked only into `WantasticDirect`. The store target never links it.

Why not a lean updater of our own: Sparkle already handles EdDSA
verification, Developer ID team checks between old and new build,
installing while the app runs and relaunching it, privilege escalation when
the bundle is not writable, phased rollout, channels, critical updates,
delta updates and the sandboxed-app installer service. Our own version
would re-implement most of that, and its bugs would strand Macs on a version
that cannot update. Its only advantage is fewer moving parts. The daemon's
migration code (2.2) is already "our own Sparkle client" for the one-time
install, and it reads Sparkle's feed, so nothing is duplicated.

Settings: `SUFeedURL = https://get.wantastic.app/mac/appcast.xml`,
`SUPublicEDKey`, `SURequireSignedFeed = YES`, `SUVerifyUpdateBeforeExtraction = YES`,
`SUEnableInstallerLauncherService = YES` (sandboxed app),
`SUEnableAutomaticChecks = YES`, `SUAutomaticallyUpdate = YES`, check
interval 6 h. No Sparkle UI in normal use. "Check for Updates…" sits in the
tray's About section.

**When to install.** Sparkle installs automatic updates on quit, and a
menu-bar app rarely quits. Use `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`
to install at a quiet moment: tunnel idle (no traffic for 10 minutes) or
between 02:00 and 05:00 local time, and at the latest 24 h after download.
Critical updates install at once. The tunnel drops for a few seconds while
the sysex is replaced (3.4).

### 3.2 Feed, signing, hosting

- Archive: `Wantastic-macos-<version>.zip`, made with `ditto -c -k
  --sequesterRsrc --keepParent Wantastic.app` from the **stapled** app
  (Sparkle's recommended format, symlinks kept). No `.pkg` for updates: a
  pkg needs admin, and a zip installs as the user.
- Hosting: the same R2 bucket behind `get.wantastic.app`. Versioned copies
  at `<tag>/Wantastic-macos-<version>.zip` (immutable). `mac/appcast.xml`
  and `mac/migration.json` are the only mutable files. Both are short-cached
  (Cache-Control `max-age=300`, or a Cloudflare cache rule; action A5). The
  daemon's `?v=` cache-busting trick cannot be used for a fixed feed URL.
- Signing, two layers:
  1. **Developer ID + notarization + staple** on the app and the sysex.
     Gatekeeper and Sparkle's same-team check rely on it.
  2. **EdDSA (Ed25519)**: `sparkle:edSignature` on each archive, a signed
     appcast (`SURequireSignedFeed`), and the same key signs
     `migration.json`. Private key: GitHub secret `SPARKLE_ED_PRIVATE_KEY`
     plus an offline backup. Public key: `SUPublicEDKey` in the app and a
     constant in the daemon. Losing the private key means no app can be
     updated again, so the offline backup is mandatory.
- The appcast keeps the last 10 items. The release job downloads the
  current one, adds the new item, re-signs and uploads (3.3 and section 4).
  Delta updates: later; they need the previous archives on the runner.

### 3.3 Channels and staged rollout

- **Phased rollout**: `sparkle:phasedRolloutInterval` = 21600 (6 h × 7
  groups ≈ 42 h to everyone) on normal releases. Critical fixes:
  `sparkle:criticalUpdate` and no phasing.
- **Beta channel** for test Macs (the "test builds on the test Macs first"
  rule): items with `<sparkle:channel>beta</sparkle:channel>`. The app's
  `allowedChannels(for:)` returns `["beta"]` when
  `defaults write app.wantastic.mac.direct WantasticUpdateChannel beta` is
  set. Test builds use a CFBundleVersion below the coming release (4.2), so
  test Macs move on to the release by themselves.
- **Migration rollout** is separate (`mac/migration.json`, 2.1): it decides
  which daemons install the app, while Sparkle phasing decides which apps
  update.
- **Bad release**: Sparkle never downgrades. Roll forward: publish a new
  version (it may be the old code) with a higher CFBundleVersion and
  `criticalUpdate`. Also remove the bad item from the appcast at once, so
  the daemon's migration step stops picking it.

### 3.4 The system extension updates with the app

Sparkle replaces only the bundle in /Applications. The running sysex is a
copy the system made at activation. So:

- The app submits `OSSystemExtensionRequest.activationRequest` **on every
  launch** (idempotent). In `request(_:actionForReplacingExtension:withExtension:)`
  it returns `.replace` when the bundled version differs from the
  installed one, in either direction, so a rollback build also replaces.
  It returns `.cancel` when they are equal.
- Both `CFBundleShortVersionString` and `CFBundleVersion` of the sysex
  change on every release (forum reports: replacement is unreliable when
  only one changes). The version scheme in 4.2 guarantees it.
- The same team and same identifier replace without a new user approval.
  The system stops the old sysex, so the tunnel drops. With on-demand on,
  the system reconnects. Otherwise the app reconnects after
  `didFinishWithResult`. Handle `willCompleteAfterReboot`: tray row
  "Restart to finish updating", tunnel stays on the old sysex.
- Removing the app removes its system extension (the system does this).
  Verify that every macOS version we support asks before doing so.

---

## 4. Release pipeline and versions

### 4.1 `release.yml` changes

New jobs. Every one is **inert** until switched on with repository
variables. Today's jobs are unchanged.

1. **`build-mac-direct`** (`needs: create-release`, macOS runner with Xcode,
   `if: vars.MACOS_SIGNING == 'apple' && vars.MACOS_NATIVE == 'on'`):
   1. `make apple-core` (universal `libwantastic.a`), `brew install xcodegen`,
      `cd apple && xcodegen generate`.
   2. Keychain with the Developer ID Application identity (the existing
      `MACOS_APP_CERT_P12`). Install the two Developer ID profiles from
      `MACOS_DIRECT_APP_PROFILE` and `MACOS_DIRECT_TUNNEL_PROFILE`.
   3. `xcodebuild archive -scheme WantasticDirect -configuration Release
      MARKETING_VERSION=<X.Y.Z> CURRENT_PROJECT_VERSION=<int>`, then
      `xcodebuild -exportArchive` with `method: developer-id`, manual
      signing and the profile map.
   4. Checks (fail the job on any miss): `codesign -d --entitlements -` on
      the app and the sysex shows `packet-tunnel-provider-systemextension`
      and `system-extension.install`; `codesign --verify --deep --strict`;
      the sysex is inside `Contents/Library/SystemExtensions`; the Go core
      in it links only system libraries (as `build-darwin.sh` checks).
   5. Notarize: `ditto` zip → `notarytool submit --wait` (the existing
      `MACOS_NOTARY_*`), then `stapler staple Wantastic.app`, then zip
      again (the shipped zip holds the stapled app). Then `spctl -a -vv -t
      exec` must say `Notarized Developer ID`.
   6. DMG for the website: `Wantastic.dmg` (APFS, lzfse), signed,
      notarized and stapled.
   7. Sparkle: `sign_update` with `SPARKLE_ED_PRIVATE_KEY` (from stdin,
      never written to disk) gives the appcast item. Fetch the live
      appcast, add the item (with the `beta` channel for pre-releases),
      keep 10 items, sign the feed.
   8. Upload artifact `dist-mac-direct`.
2. **`build-mac-appstore`** (`if: vars.MACOS_NATIVE == 'on'`): archives the
   `Wantastic` scheme as a build check of the store flavour. The upload to
   App Store Connect is a separate step behind `vars.MACOS_APPSTORE_UPLOAD
   == 'on'`, with its own API key (App Manager role, not the notary key)
   and the store profiles as secrets. Until then the store upload stays
   manual from Xcode, as `docs/app-store/checklist.md` describes.
3. **`publish-mac-direct`** (`needs: [publish, build-mac-direct]`). It is
   separate from `publish` on purpose: a failed Mac build must **never**
   block Linux, Windows or the daemon, and the daemon's `/latest` behaves as
   today. Order:
   1. `<tag>/Wantastic-macos-<v>.zip` and `<tag>/Wantastic.dmg` (versioned,
      immutable). Then, if the tag is the newest, `latest/Wantastic.dmg`.
   2. Last: `mac/appcast.xml`, only if the tag is still the newest (the
      same check as today). Native apps and migrating daemons read only
      this file, and it is written after everything it points at is live.
   `mac/migration.json` is **not** written by releases. The owner changes
   the rollout with a small `workflow_dispatch` workflow
   (`mac-migration.yml`: inputs `enabled`, `percent`; it signs the file
   with the same key and uploads it).
4. **Unchanged**: `quality`, `build`, `build-darwin` (+ Intel fallback;
   still builds `wantasticd-darwin-*.tar.gz` and `wantastic-macos.pkg`),
   `windows`, `publish`. `build-darwin` already runs `go test
   ./internal/update/... ./internal/agent/...` on macOS, which covers the
   new darwin-only Go code.

Alternative **[owner]** (D3): a separate workflow on `mac-v*` tags (like
`android-v*`), so a Mac-only fix does not make every Linux and Windows
agent update. Its cost: a core fix needs two tags, and the native app and
the daemon can drift apart. Recommendation: build on `v*` tags in
`release.yml` (one tag, one version, the core always the same in both). Add
`mac-v*` later only if Mac-only releases turn out to be frequent.

### 4.2 Version scheme

One tag `vX.Y.Z` names everything:

| | Value for `v1.0.105` |
|---|---|
| daemon | `v1.0.105+<sha>` (as today) |
| `CFBundleShortVersionString` (app, sysex, store and direct) | `1.0.105` |
| `CFBundleVersion` (app and sysex) | `((X·1000 + Y)·1000 + Z)·100 + B` = `100010599` |

`B` = 99 for the release, 01–98 for test builds of the **coming** version.
Test build 3 of 1.0.105 is `100010503`. It is lower than the release, so
beta Macs update to the release when it ships. CFBundleVersion is a plain
integer: Sparkle compares it as `sparkle:version`, the App Store requires
it to grow per upload, and it is under 2³¹ until X = 21. CI passes both
values to `xcodebuild` (project.yml's `1.0.0`/`1` stay as the local
default). A second store upload of the same tag is not possible; that
needs a new patch tag.

---

## 5. Failure modes and tests

### 5.1 Failure modes

| # | What goes wrong | What happens |
|---|---|---|
| F1 | macOS 12/13 | Never migrates. Daemon updates from tarballs, which stay in every release |
| F2 | No GUI user (headless Mac mini, exit node) | `blocked_no_gui_user`. Daemon keeps running and updating. MDM can pre-approve (D9) |
| F3 | Standard (non-admin) user | Cannot approve the system extension. Window says "ask an administrator". Normal re-prompt schedule |
| F4 | User ignores or declines | 2.6. Daemon stays. Nothing irreversible |
| F5 | Download cut, disk full, bad signature, wrong team, not notarized | Staging deleted, back-off. `/Applications` untouched (one rename, after all checks) |
| F6 | `/Applications/Wantastic.app` is the MAS app or another bundle | `blocked_foreign_app`. Never overwritten |
| F7 | User moves the app out of /Applications | Activation fails (the system requires /Applications). The app asks to move itself back. Daemon unaffected |
| F8 | Native tunnel does not come up after `released` | Lease (180 s) or abort brings the daemon back, after the daemon stopped the native VPN service and saw it Disconnected (2.4, abort). Hub sees a short gap, never two endpoints |
| F9 | Power loss or crash mid-handover | `state.json` on disk. Daemon restarts in `released` → back up. In `committed` → reruns the idempotent finish script and keeps its tunnel down |
| F10 | `willCompleteAfterReboot` | Daemon stays live until after the reboot. The migration continues after it |
| F11 | File exception refused on some macOS | Copy variant (2.5). Found in testing, not in the field: the app checks `migrate.check` before `ready` |
| F12 | Both tunnels up (bug) | Prevented by release-before-start, the daemon's account-API lock and the apps' cross-detection (1.2). Test T9 guards it |
| F13 | Local process abuses `/api/migration/*` | Needs the root-only token. Browsers refused (Origin). `release` rate-limited. `commit` checked independently |
| F14 | Bad native release | Roll forward (3.3). Remove the item from the appcast so migrations stop picking it |
| F15 | Sparkle key lost | No update possible. Offline backup mandatory (action A4) |
| F16 | Sysex replacement on update stalls | Tunnel stays on the old sysex. Tray row. Retried on the next launch |
| F17 | Mac with daemon **and** MAS app | Not migrated. Owner decision (D6) |
| F18 | CDN serves an old appcast | Short cache on `mac/*` (action A5). Daemon and Sparkle both only move to a version higher than their own |
| F19 | After migration, `install.sh` or the old `wantastic-macos.pkg` is run again and would start a second tunnel with the same WireGuard key | `install.sh` and pkgs built from now on (the pkg runs `install.sh --binary`) stop before installing. A pkg built before release M ships an older daemon without this guard: that daemon runs its tunnel until its first self-update brings the guard (at most an hour); `migrate-finish.sh` is not rerun for it. From M on, the daemon refuses to bring its tunnel up while `migration/state.json` says `released`, or says `committed` or `done` unless the native tunnel is positively gone: `systemextensionsctl list` readable and without our extension `[activated enabled]`, and `scutil --nc list` readable and without a direct VPN service up (`committed`: it reruns the finish script; `released` after a restart: the rollback of 2.4, native tunnel stopped first). A tool error is not evidence, so it keeps holding. The app bundle on disk is not used for this decision (the extension runs apart from it). It stays alive without a tunnel, so launchd does not respawn it in a loop. A missing or unreadable `state.json` fails open on the daemon side; the system extension fails closed instead: it refuses to start its tunnel while the daemon's LaunchDaemon plist exists (or cannot be checked) unless the state is `released` (not rolling back), `committed` or `done` (`ExtensionStartGuard`). `install.sh --uninstall` is not blocked. The embedded core never runs this check |

### 5.2 Tests

**Possible on this Mac now (no Developer ID, nothing installed or
activated):**

- T1, Go unit tests (`internal/update`, darwin + stubs): eligibility
  (macOS version, markers, `auto_update`, the bucket), appcast parsing,
  Ed25519 feed and archive checks with a test key, item selection by
  `minimumSystemVersion` and channel, the 256 MiB bound. All against
  `httptest`, as `download_test.go` does today.
- T2, codesign requirement checks: an ad-hoc signed fixture app (and one
  signed `Apple Development`) must be **rejected** by the Developer ID
  requirement and `spctl`. This proves the check, not the happy path.
- T3, install by rename: into a temp "Applications" directory (the path
  injected in tests), with a foreign-bundle fixture (must not be touched),
  a full disk and a staging dir left by a kill.
- T4, state machine: lease expiry, abort, crash-resume from each persisted
  state, the attempt counter and back-off, deferral at N days with an
  injected clock.
- T5, identity: `HashedDeviceID()` and `ProtectedDeviceID("wantastic")` in
  daemon mode with a fake `machineid` equal the state-dir mode after the
  `.device-id` seed (needs a seam for `machineid.ID()`).
- T6, the local API: no token → 403, `Origin` present → 403, release rate
  limit, account changes refused while released.
- T7, `migrate-finish.sh` with fake `launchctl`, `pkgutil` and
  `systemextensionsctl` on `PATH` (as `self_update_integration_test.go`
  does): idempotent and keeps the state dir.
- T8, copy-variant import (if built): atomic order, `config.conf` last,
  crash at each step, refusal when already signed in.
- T9, no double tunnel: a fake hub (the embedcore tests already run one)
  that fails the test if one key handshakes from two sockets during a
  simulated handover.
- T10, Sparkle feed tooling: generate and sign an appcast for an ad-hoc
  test app with a test key and check it with Sparkle's tools. An
  end-to-end Sparkle update between two ad-hoc builds may work. If
  Sparkle's code-signing comparison refuses ad-hoc builds, that part
  waits for Developer ID.
- T11, xcodegen and build: generate the project with the two new targets
  and build `WantasticDirect` **Debug** unsigned
  (`CODE_SIGNING_ALLOWED=NO`) to check that the targets compile and the
  sysex lands in `Contents/Library/SystemExtensions`. Follow the low-RAM
  rules: one build at a time, `-derivedDataPath /tmp/wantastic-dd-mig`,
  then delete it.

**Needs an owner action first, possible on this Mac:**

- T12, development activation: with **development** profiles for the
  direct IDs (System Extension + Network Extensions capabilities, this Mac
  registered), a Debug `Wantastic Direct.app` signed Apple Development in
  `/Applications` should activate its sysex on this Mac with SIP on. DTS:
  Apple Development signing works without developer mode. Verify this. It
  installs a real system extension here, so the lead decides. It never
  touches `/Applications/Wantastic.app`. A full migration **must not** run
  on this Mac: the daemon is installed here and would be removed.

**Needs Developer ID (certificates, Developer ID profiles, notarization):**

- T13, notarization and stapling in CI; `spctl` says `Notarized Developer ID`.
- T14, activation of the Developer ID sysex on a **clean** Mac or VM (DTS:
  Developer ID system extensions must be notarized). macOS 14, 15 and the
  current one: approval UI, VPN prompt, standard-user refusal.
- T15, the full migration on the test Macs (`sudo wantasticd migrate
  --now`): same device in the console (same public key, same `device_id`,
  same accounts, exit-node state kept); abort and lease expiry by pulling
  the network; the reboot path; a second account added after migration
  joins the same device.
- T16, Sparkle update between two Developer ID builds, including the sysex
  replacement and the tunnel coming back; a phased item; the beta channel;
  a critical item.
- T17, MDM pre-approval profile (D9) on a managed test Mac, if the owner
  wants managed fleets covered.

---

## 6. Rollout order

1. Owner actions A1–A5 done. `MACOS_SIGNING=apple`, `MACOS_NATIVE=on`.
2. Release **M**: daemon with the migration code (inert: no
   `migration.json`), the direct app built, notarized and published with
   the **beta** channel only. Field daemons update to M as usual.
3. Test Macs: beta channel on, T13–T16, then `sudo wantasticd migrate --now`
   on each. Report to the owner, and wait for the owner's go.
4. The next release puts the app on the default channel. The owner
   publishes `migration.json` at 5 %, then 25 %, 50 % and 100 %, watching
   `migration` states in daemon status and the hub's device list. Kill
   switch: `enabled: false` (daemons that have not released yet stop at
   the next tick).
5. Website: "Download for Mac" moves to `latest/Wantastic.dmg` (macOS 14
   and later). The `wantastic-macos.pkg` and `install.sh` stay for macOS
   12–13, headless Macs and the CLI **[owner]** (D10). Update
   `docs/downloads.md` then.

---

## 7. Owner actions and decisions

### Actions

- **A1** **Developer ID certificates** (Account Holder only):
   *Developer ID Application* and *Developer ID Installer*, G2 Sub-CA, as
   `docs/apple-signing-setup.md` steps 2/4b/6/7 describe. Fill the
   existing secrets `MACOS_APP_CERT_P12`, `MACOS_INSTALLER_CERT_P12`,
   `MACOS_CERT_PASSWORD`, and set `MACOS_SIGNING=apple`.
- **A2** **Identifiers** on developer.apple.com (Account Holder or Admin):
   - App ID `app.wantastic.mac.direct` with **System Extension**,
     **Network Extensions** and **App Groups**.
   - App ID `app.wantastic.mac.direct.tunnel` with **Network Extensions**
     and **App Groups**.
   - App Group `7R6PNABZ7H.app.wantastic.mac.direct`. Team-prefixed groups
     may not need registering on macOS. If the portal will not take it,
     report back and do not improvise another name.
   - The Network Extensions capability needs no special request to Apple
     today (it is a checkbox on the App ID). Confirm this when the boxes
     are ticked: if the portal asks for a request or shows the
     `-systemextension` values as unavailable in the Developer ID profile,
     stop and report.
- **A3** **Provisioning profiles** (after A1 and A2):
   - Developer ID: `Wantastic Direct Developer ID` (`app.wantastic.mac.direct`)
     and `Wantastic Direct Tunnel Developer ID` (`app.wantastic.mac.direct.tunnel`).
     Download each and check it lists the `-systemextension` values
     (`security cms -D -i <file> | grep -A3 networkextension`). Store them
     as secrets `MACOS_DIRECT_APP_PROFILE` and `MACOS_DIRECT_TUNNEL_PROFILE`
     (base64).
   - Development (for T12): `Wantastic Direct Mac Development` and
     `Wantastic Direct Tunnel Mac Development`, Apple Development
     certificate, this Mac.
- **A4** **Sparkle key**: run Sparkle's `generate_keys` once on this Mac. Store
   the private key as secret `SPARKLE_ED_PRIVATE_KEY` plus an offline,
   encrypted backup (losing it ends all updates). Send the lead the public
   key (not secret) for `SUPublicEDKey` and the daemon constant.
- **A5** **R2 / Cloudflare**: allow the `mac/` prefix in the bucket; give
   `mac/appcast.xml` and `mac/migration.json` a short cache (≤ 5 minutes)
   or a bypass rule. Repository variable `MACOS_NATIVE=on` when ready.
- **A6** **App Store upload from CI** (optional): an App Store Connect API key
   with App Manager role and the store profiles as secrets, plus
   `MACOS_APPSTORE_UPLOAD=on`. Otherwise keep uploading from Xcode.

### Decisions (recommendation first)

- **D1** Sparkle 2 for self-update (vs our own updater). Rec.: Sparkle (3.1).
- **D2** Separate bundle IDs as in 1.2. Rec.: yes.
- **D3** Native builds on `v*` tags in `release.yml` (vs a `mac-v*`
  workflow). Rec.: `v*` (4.1).
- **D4** Direct app sandboxed. Rec.: yes, fallback no (1.3).
- **D5** N = 14 days before `deferred`. The app stays installed when never
  approved (vs removed). Rec.: 14 days, keep (2.6).
- **D6** Macs with the daemon **and** the MAS app: rec. leave them on the
  daemon and show a tray note that offers to remove one. Alternative: hand
  the MAS app nothing and remove the daemon after the MAS app is signed in
  (the Mac then becomes a new device).
- **D7** After `done`: remove `/usr/local/bin/wantasticd` (rec.), or leave a
  shim that prints "Wantastic now runs in the Wantastic app".
- **D8** Phased rollout 6 h × 7 groups for normal releases. Rec.: yes.
- **D9** Managed fleets: publish an MDM profile (System Extensions payload:
  team `7R6PNABZ7H`, `app.wantastic.mac.direct.tunnel`; VPN payload for the
  provider) so approvals are skipped. Rec.: document it, later.
- **D10** New Mac installs on macOS 14 and later: the website DMG only; keep
  `install.sh`/pkg as the daemon for 12–13, headless and CLI. Rec.: yes.

---

## Sources

- TN3134, Network Extension provider deployment (packet tunnel: app
  extension "App Store only"; system extension for both channels):
  https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment
- Installing system extensions and drivers (location `Contents/Library/SystemExtensions`,
  the app must be in an Applications directory, replacement delegate,
  removal when the app is deleted):
  https://developer.apple.com/documentation/systemextensions/installing-system-extensions-and-drivers
- DTS, "Network Extension Provider Packaging" (sysex runs as root;
  different App Group containers; `NEMachServiceName`, `.privileged`;
  `-systemextension` values for Developer ID; profiles must match the
  channel): https://developer.apple.com/forums/thread/800887
- `NEMachServiceName` must be a child of a team-prefixed App Group:
  https://developer.apple.com/forums/thread/719935
- Sandbox needed for virtually all NE system extensions; Developer ID may
  use temporary exceptions: https://developer.apple.com/forums/thread/784800
- Developer ID system extensions must be notarized; Xcode does not add the
  `-systemextension` suffix: https://developer.apple.com/forums/thread/820254
- `system-extension.install` is restricted and needs the embedded profile:
  https://developer.apple.com/forums/thread/793731
- Sysex updates: bump both version strings:
  https://developer.apple.com/forums/thread/779395,
  https://developer.apple.com/forums/thread/659512
- Sparkle publishing (appcast elements, EdDSA, phased rollout, channels,
  archive formats): https://sparkle-project.org/documentation/publishing/
- Sparkle in sandboxed apps (`SUEnableInstallerLauncherService`,
  mach-lookup exceptions): https://sparkle-project.org/documentation/sandboxing/

---

## 8. Implementation status (2026-12-04)

Off by default, twice over: the daemon carries no Sparkle public key yet
(`update.NativeAppPublicEDKey` is empty, so even `migrate --now` refuses),
and with a key nothing happens until a signed `mac/migration.json` includes
the device. The release jobs need `MACOS_SIGNING=apple` and
`MACOS_NATIVE=on`.

**Turning the daemon side on (the ldflags switch).** The daemon's key is a
link-time value, deliberately not wired into any build yet. When the owner
has created the Sparkle key (A4) and decides to turn the migration on, the
darwin daemon builds alone (`build-darwin` and its Intel fallback in
`release.yml`, `scripts/build-darwin*.sh`) add

```sh
-ldflags "... -X wantastic-agent/internal/update.NativeAppPublicEDKey=$SPARKLE_PUBLIC_ED_KEY"
```

with `SPARKLE_PUBLIC_ED_KEY` the repository variable (the public key, not a
secret). Linux and Windows builds must not get it (they have no migrator,
so it would be inert, but keep the builds identical to today). That change
is a reviewed build-script change of its own, not part of this work. After
it, nothing happens until `mac-migration.yml` publishes a signed
`mac/migration.json` that includes the device; `wantasticd migrate --now`
then works on test Macs. Check a build with
`strings wantasticd | grep <first characters of the key>`.

| Part | Where | State |
|---|---|---|
| Appcast client (signed feed, EdDSA archive check, item selection), rollout file, bucket, version scheme | `internal/update/native_feed.go`, `native_rollout.go` | done, unit tests (all platforms) |
| State machine (back-off, reprompts 0/1/3/7/14 days, deferral at 14 days, lease, release limit, 3 attempts) | `internal/update/migration_state.go` | done, unit tests |
| Download, verify (codesign, Developer ID requirement, spctl), install by rename, chown, `.device-id` seed, token, open the app, handover API, independent commit checks, finish script, startup hold (F9, F19) | `internal/update/native_darwin.go`, `migrate-finish.sh` | done; tests with fakes, real codesign/spctl against fixtures (ad-hoc dry run), finish script in a temp root |
| Agent wiring: migration step before the update, `/api/migration/*`, status object, Connect and account changes refused while held | `internal/agent/migration.go` | done; only the darwin root daemon sets a migration |
| `wantasticd migrate --status / --now [--beta] / --abort`; tunnel hold at daemon start | `cmd/wantasticd/migrate_*.go` | done |
| `install.sh` stops on a migrated Mac (F19) | `install.sh` | done, test |
| `state.check` core op (read-only check of a state directory, for `migrate.check`) | `internal/embedcore/ops_statecheck.go` | done, test |
| Direct targets (app + system extension, own Info.plists and entitlements), Sparkle package pinned to 2.10.1 | `apple/project-direct.yml` (own project), `apple/Direct/`, `apple/Direct/Package.resolved` | build Debug unsigned; store and iOS projects no longer reference Sparkle |
| Review fixes: rollback stops and confirms the native VPN down before the daemon reconnects; on-demand after `done` when the daemon was always-on; root-only staging; installed app fully verified; live appcast verified before re-signing; extension start guard (fail closed); `ready` no longer a dead end; rollout `issued_at` freshness and floor; quiet-time install from VPN status | `internal/update/native_darwin.go`, `native_rollout.go`, `tools/macfeed`, `apple/Sources/WantasticDirectKit/TwoTunnelGuard.swift`, `apple/Direct/` | unit tests (fakes); untested on hardware |
| System extension: `startSystemExtensionMode`, state dir override, XPC service with peer code requirement | `apple/Direct/Tunnel/` | compiles; untested on a real activation (T12+) |
| App: activation every launch with replacement policy, Sparkle updater (off without a key), migration window and flow, XPC claims | `apple/Direct/App/`, `apple/Sources/WantasticDirectKit/` | flow, policies and copy-variant import unit-tested; UI untested |
| Release: `build-mac-direct`, `build-mac-appstore`, `publish-mac-direct`; `mac-migration.yml`; `scripts/build-mac-direct.sh`; `tools/macfeed` | `.github/workflows/`, `scripts/`, `tools/macfeed/` | written, never run (needs the secrets) |

The sandboxed app cannot read `migration/state.json` (the state directory
is root 0700): it reads the state from the daemon's `/api/status` and, once
activated, from the system extension (`migrate.state` over XPC).

Not done yet: the Go tray's "Finish moving…" row and reprompt notification
(the daemon opens the app with `launchctl asuser … open` instead), the
"both apps installed" cross-detection (1.2), the tray note for daemon +
App Store Macs (D6), the copy-variant import wired into the system extension
(the code and tests exist in `WantasticDirectKit`), and `docs/downloads.md`.
