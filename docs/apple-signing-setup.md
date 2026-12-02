# Apple signing setup (Wantastic LLC)

What to create in the Apple Developer account so that:

- `wantasticd` downloads (the `.pkg` outside the App Store) are signed with
  Developer ID and notarized by the release workflow, and
- the Mac App Store app (`apple/`) and its packet-tunnel extension can be
  signed and uploaded.

Everything here is created under the **Wantastic LLC** team, never a
personal team. Do the steps on this Mac, signed in as karim@wantastic.app.

| Step | Creates | Who can do it |
|---|---|---|
| 1 | Team ID | anyone on the team |
| 2 | Developer ID Application + Developer ID Installer certificates | **Account Holder only** |
| 3 | Apple Distribution + Mac Installer Distribution certificates | Account Holder or Admin |
| 4 | App IDs and the App Group | Account Holder or Admin |
| 5 | Notary API key (.p8) | Account Holder or Admin |
| 6 | Export the Developer ID certificates to .p12 | whoever created them, on this Mac |
| 7 | Hand-over | you, then the lead |

Never paste a private key, `.p12`, `.p8` or password into a chat. Step 7
says how to hand them over.

## 1. Sign in and find the team ID

1. Install Xcode from the App Store and open it once.
2. **Xcode → Settings → Accounts → +** → Apple ID → karim@wantastic.app.
3. Select the account. In the team list, pick **Wantastic LLC**. Its role
   must be *Account Holder* or *Admin*; a personal "Karim … (Personal
   Team)" entry is not usable for distribution.
4. The team ID is the 10-character code shown at
   developer.apple.com → **Account → Membership details → Team ID**.
   Write it down; it is not secret.

## 2. Developer ID certificates (for the wantasticd pkg)

These are only for software distributed outside the App Store. Only the
**Account Holder** can create them.

1. **Xcode → Settings → Accounts →** select Wantastic LLC →
   **Manage Certificates… → +**.
2. Add **Developer ID Application**.
3. Add **Developer ID Installer**.
4. Check they arrived with their private keys: open **Keychain Access →
   login → My Certificates**. You should see
   `Developer ID Application: Wantastic LLC (TEAMID)` and
   `Developer ID Installer: Wantastic LLC (TEAMID)`, each with a key under
   it (click the ▸).

Apple allows only a few Developer ID certificates per team. Create each
once and keep the exported `.p12` (step 6) safe; don't create new ones on
every machine.

## 3. App Store certificates (for the Mac app)

Same screen, **Manage Certificates… → +**:

1. **Apple Distribution** (signs the app and the extension).
2. **Mac Installer Distribution** (signs the package uploaded to the
   App Store; may be listed as "Mac Installer Distribution" or under the
   **+** menu's "Mac" section).

Xcode can also create these on demand during the first archive. Creating
them now avoids surprises.

## 4. App IDs and the App Group

On developer.apple.com → **Certificates, Identifiers & Profiles**:

**App Group** (Identifiers → **+** → App Groups):

| Description | Identifier |
|---|---|
| Wantastic shared | `group.app.wantastic.mac` |

**App IDs** (Identifiers → **+** → App IDs → App, *Explicit* Bundle ID):

| Description | Bundle ID | Capabilities to tick |
|---|---|---|
| Wantastic | `app.wantastic.mac` | **Network Extensions**, **App Groups** |
| Wantastic Tunnel | `app.wantastic.mac.tunnel` | **Network Extensions**, **App Groups** |

After saving each App ID, open it again, click **Configure** next to App
Groups and select `group.app.wantastic.mac`.

Want different identifiers? Tell the lead before creating them; the code
uses these.

Provisioning profiles are not needed by hand: Xcode's automatic signing
creates them for these App IDs on the first build. iOS App IDs come later,
with the iOS app.

## 5. Notary API key (.p8)

Used by the release workflow to notarize the pkg.

1. appstoreconnect.apple.com → **Users and Access → Integrations →
   App Store Connect API → Team Keys**. (The first time, click
   **Request Access** and accept.)
2. **Generate API Key** (or **+**). Name: `wantasticd notary`.
   Access: **Developer**.
3. **Download** the key. The file is `AuthKey_XXXXXXXXXX.p8`. Apple lets
   you download it **only once**.
4. Note the **Key ID** (shown in the table) and the **Issuer ID** (shown
   above the table).

## 6. Export the Developer ID certificates

In **Keychain Access → login → My Certificates**:

1. Right-click **Developer ID Application: Wantastic LLC (…)** →
   **Export…** → format **Personal Information Exchange (.p12)** → save as
   `developer-id-application.p12`.
2. Same for **Developer ID Installer: Wantastic LLC (…)** →
   `developer-id-installer.p12`.
3. Use **the same strong password** for both (the workflow takes one
   password for both files). Keep the password in your password manager.

## 7. Hand-over

1. Make a folder outside every repository, e.g.
   `~/Desktop/wantastic-signing/`, and put in it:
   - `developer-id-application.p12`
   - `developer-id-installer.p12`
   - `AuthKey_XXXXXXXXXX.p8`
2. Tell the lead: the folder path, the **team ID**, the notary **Key ID**
   and **Issuer ID** (none of these four are secret).
3. Set the one secret value yourself, so it never appears in a chat. In
   Claude Code, type:

   ```
   ! gh secret set MACOS_CERT_PASSWORD -R WantasticApp/wantasticd
   ```

   and enter the `.p12` password at the prompt.

The lead then runs, from the folder, without printing anything:

```
R=WantasticApp/wantasticd
base64 -i developer-id-application.p12 | gh secret set MACOS_APP_CERT_P12 -R $R
base64 -i developer-id-installer.p12   | gh secret set MACOS_INSTALLER_CERT_P12 -R $R
base64 -i AuthKey_*.p8                 | gh secret set MACOS_NOTARY_KEY_P8 -R $R
gh secret set MACOS_NOTARY_KEY_ID -R $R -b <key id>
gh secret set MACOS_NOTARY_ISSUER -R $R -b <issuer id>
gh variable set MACOS_SIGNING -R $R -b apple
```

`MACOS_SIGNING=apple` switches signing on in `.github/workflows/release.yml`.
From then on a release fails rather than shipping unsigned. After the
first signed release is verified (`codesign -dv` shows
`Authority=Developer ID Application: Wantastic LLC`, and
`spctl -a -vv -t install wantastic-macos.pkg` says *accepted, Notarized
Developer ID*), move the folder to an encrypted backup and delete it from
the Desktop.

The App Store certificates (step 3) stay in this Mac's keychain; Xcode
uses them directly and nothing is uploaded to GitHub.

## Checklist

- [ ] Xcode installed, signed in, Wantastic LLC team selected
- [ ] Team ID noted
- [ ] Developer ID Application + Installer created (Account Holder)
- [ ] Apple Distribution + Mac Installer Distribution created
- [ ] App Group `group.app.wantastic.mac`
- [ ] App IDs `app.wantastic.mac` and `app.wantastic.mac.tunnel` with
      Network Extensions + App Groups
- [ ] Notary key downloaded; Key ID and Issuer ID noted
- [ ] Two `.p12` files exported with one password
- [ ] Files in `~/Desktop/wantastic-signing/`; password set with
      `gh secret set`
