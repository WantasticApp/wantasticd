# One sign-in: device claim → console session (owner decision I-D2)

Status: proposal for the portal side (ISPApp-TunnelHub), 4 Dec 2026. The
iOS app sends the request below today; until the portal implements it the
app falls back to the console's own sign-in, so nothing breaks.

**Security requirement (review, 4 Dec 2026): the code must come back over
an https link only the real app can receive, never over the
`wantastic://` custom scheme.** The claim link is a URL anyone can build,
including `app_challenge` and `return_to`, and phish ("approve your new
iPhone"). The attacker supplies their own device key and their own PKCE
challenge; any app can register the `wantastic` scheme. If the portal
redirected the victim's approval to `wantastic://claimed`, the attacker's
app would receive the code, and the attacker, holding the matching verifier
and key, would exchange it for a full console session (account deletion,
team management). PKCE only protects the code when the legitimate app made
the challenge. Today the same phish only adds a device. So the portal must
not mint codes for the custom scheme, and the app moves to the https
callback before the hand-off is turned on (see "Next steps").

Goal: approving a new iPhone/iPad in the console (the device claim) also
signs the app's native Console tab in, so the user signs in once. The same
contract works for the Mac app later.

## What the app sends (implemented)

The claim link is opened in `ASWebAuthenticationSession` (Safari's cookies,
not ephemeral) or, as a fallback, in Safari:

```
https://console.wantastic.app/?client=app-ios#desktop?claim_public_key=<key>
    &wantastic_server=<server>&hostname=<iPhone|iPad>
    &return_to=wantastic%3A%2F%2Fclaimed
    &app_state=<random, 43 chars base64url>
    &app_challenge=<base64url(SHA-256(verifier)), no padding>
    &app_challenge_method=S256
```

- `client=app-ios` is the app-session marker (`ISPApp-TunnelHub/docs/app-sessions.md`):
  in the real query string, before `#`.
- The other parameters sit in the claim route's own parameters (the hash
  route the console's claim page already reads).
- The verifier (32 random bytes, base64url) stays in the app's memory. It is
  never in a URL.
- Code: `apple/Sources/WantasticAppModel/ConsoleHandoff.swift`,
  `apple/ios/App/AppModel.swift` (`openSignInSheet`, `webAuthFinished`).

## What the portal must do (to build)

1. **Remember the request.** When the claim page has `return_to`,
   `app_state`, `app_challenge` and `app_challenge_method=S256`, keep them
   with the pending claim. Accept `return_to` only if it is exactly the
   https callback `https://console.wantastic.app/app/claimed` (no open
   redirect). **A `wantastic://` `return_to` (what the app sends today) is
   ignored: no code, the claim page behaves as without the request.**
2. **Ask before minting.** Next to Approve, show an explicit, unticked
   consent line: "Also sign the Wantastic app on this iPhone in to your
   console". Without it, approve the claim only.
3. **After the user approves the claim with that consent** (the existing
   approval call succeeds) and the visitor has a console session, mint a
   **one-time code**: random, at least 128 bits, single use, valid **60
   seconds**, bound to: the tenant and user of that console session, the
   claimed device public key, and the `app_challenge`. Then redirect the
   page to `https://console.wantastic.app/app/claimed?code=<code>&state=<app_state>`.
   `ASWebAuthenticationSession` (iOS 17.4+, `.https(host:path:)` callback)
   catches this URL and closes the sheet. Opened anywhere else, that page
   shows "Return to the Wantastic app" and does nothing with the code; it
   must not log the query. With no accepted `return_to` the claim page
   behaves as today.
4. **Exchange endpoint:** `POST /api/app-handoff/exchange`, JSON body:

   ```json
   {"code": "...", "code_verifier": "...", "device_public_key": "...", "client": "app-ios"}
   ```

   Checks: the code exists, is unused and unexpired (then mark it used,
   even when a later check fails); `base64url(SHA-256(code_verifier))`
   equals the stored challenge; `device_public_key` equals the claimed key.
   On success answer exactly like `/api/session`: `200`, the
   `tenant_session` cookie (`HttpOnly; Secure; SameSite=Lax`, its normal
   lifetime) and `{"tenant_id": "...", "email": "...", "expires_at": "<RFC 3339>"}`.
   Any failure: `400` (bad or used code, wrong verifier or key) with no
   detail; `404` while the feature is off. Rate-limit like `/api/session`
   and check `Origin` the same way.
5. The session created is an ordinary console session for that user (it
   appears in the account's session list with the app's user agent
   `Wantastic/<version> (iOS <version>; native)`), flagged as an app
   session (`client=app-ios`), so purchase calls stay refused. Also flag
   it as a **hand-off session** and ask for the password (and second
   factor) again before destructive operations: account deletion, team
   and role changes, security settings.

## Security notes

- The https callback is what keeps the code with the real app: only an app
  with the associated domain for `console.wantastic.app` receives it in
  `ASWebAuthenticationSession`, and a phished link opened in a browser lands
  on the portal's own page. A custom scheme gives no such guarantee.
- PKCE (RFC 7636, S256) then stops a code that leaks some other way (logs,
  history) from being exchanged without the verifier. It does **not**
  protect a link the attacker built, since the attacker made the challenge.
- The consent line and re-authentication for destructive operations limit
  what a phished approval can do.
- `app_state` binds the callback to the sheet the app opened; the app drops
  any callback whose state differs.
- The device key is never a console credential: the code is minted only
  from a signed-in console session that approved the claim; the key only
  binds the code to that claim.
- No session token ever appears in a URL.

## Next steps (before turning the hand-off on)

- Portal: serve `/.well-known/apple-app-site-association` on
  `console.wantastic.app` with `webcredentials` for
  `7R6PNABZ7H.app.wantastic.ios` (the iOS 27.2 SDK header for
  `ASWebAuthenticationSession.Callback.https(host:path:)`: "The host must be
  associated with the app using associated web credentials domains").
  `applinks` for `/app/claimed` is optional (to verify on device whether it
  is needed for anything).
- Owner: enable Associated Domains on the `app.wantastic.ios` App ID (with
  the other capabilities in `apple/ios/README.md`).
- App: add `com.apple.developer.associated-domains`
  (`webcredentials:console.wantastic.app`),
  send `return_to=https://console.wantastic.app/app/claimed`, use
  `ASWebAuthenticationSession(url:callback: .https(host:path:))` and accept
  only that host and path in `ConsoleHandoff.callback`. Below iOS 17.4, and
  for "Open in Safari", send no hand-off request (to verify on device: a
  same-domain redirect in Safari is expected to stay in Safari rather than
  open the app). Then set
  `HandoffFlow.portalRedirects = true`, so the sheet stays open up to 5 s
  after `claim.wait` returns, for the redirect that follows the approval.

## Fallback (today)

The portal does not redirect yet, so the callback never fires. The claim
still completes through `claim.wait`; the app closes the sheet itself, and
the Console tab shows its own email/password sign-in. If the exchange
answers anything but 200, the app does the same.
