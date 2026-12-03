# The 5.4 data declaration screen (macOS app)

The screen guideline 5.4 asks for: "a clear declaration of what user data
will be collected and how it will be used on an app screen prior to any user
action to purchase or otherwise use the service". Text from
`ISPApp-TunnelHub/docs/legal/vpn-data-declaration.md` (v0.1, lawyer draft,
English binding), in the tray's five languages (`supportedLanguages` in
`apple/Sources/WantasticTray/Strings.swift`: en, fr, ar, es, de).

Status: **built** (wantasticd `75baa36`), with the v0.1 English text and the
four translations below:

- `apple/Sources/WantasticTray/DataDeclaration.swift`: the window
  (`DataDeclarationWindow`, modes `.firstUse` and `.review`) and the stored
  acceptance (`DataDeclaration`, `currentVersion = 1`).
- `apple/App/AppDelegate.swift`: on launch, until the declaration is
  accepted, only the window exists: no menu-bar item, no claim key, login QR
  code or network request, no VPN configuration. Closing it quits.
- `apple/Sources/WantasticTray/TrayMenu.swift`: About → "Your data and
  Wantastic…" opens it again with Close.
- `apple/Sources/WantasticTray/Catalog.swift`: the `consent.*` keys in all
  five languages (`CatalogParityTests`).

Differences from this spec: no optional "Quit" button (rule 4 allows that),
and the VPN configuration is created on the first Connect or the first
start after sign-in, not right after Continue (rule 1 is still met). The
text still has to change if the owner keeps any flow from "The text does not
yet match what the Mac app does" below; rule 8 has a known gap (see there).
This file stays the spec for later changes.

## Behaviour

1. **First launch, before anything else.** On launch, if the declaration was
   not accepted (see Storage), the app opens this window and does nothing
   else until the user clicks Continue. In particular, before Continue the
   app must not:
   - call `NETunnelProviderManager.saveToPreferences` (so macOS's "add VPN
     configurations" prompt never comes first, and no configuration exists
     that System Settings or on-demand rules could start);
   - show the login QR code or open the sign-in page;
   - make any network request, including the tray's public-IP lookup
     (`trayPublicIPURL`, `https://get.wantastic.app/cdn-cgi/trace`);
   - start the extension or send it any provider message.
   The app sells nothing in-app; if purchases are ever added, this screen
   must also come before the first purchase screen.
2. **Its own window.** A normal titled `NSWindow`, centred, not a menu item,
   alert sheet or tooltip; Wantastic is a menu-bar app, so call
   `NSApp.activate` and bring the window to the front. Title bar: "Wantastic".
3. **Content, in this order:** the heading, the four paragraphs (bold lead-ins
   as shown), then two buttons:
   - **Read the Privacy Policy**: opens
     `https://console.wantastic.app/privacy` in the default browser
     (`NSWorkspace.shared.open`). The window stays open.
   - **Continue**: the default button (Return key). Records acceptance, closes
     the window, then the app continues with its normal start (VPN
     configuration, sign-in).
4. **Declining.** Closing the window (red button, Cmd-W) or Cmd-Q quits the
   app without saving anything. No configuration, no network request. On the
   next launch the screen appears again. (Optional: a third button "Quit";
   the legal draft only names the two buttons above.)
5. **Not scroll-gated.** Do not require scrolling to the end before Continue
   is enabled; Apple asks for a clear declaration, not a forced read. The
   window should be tall enough to show all text without scrolling at the
   default text size in all five languages (German and French are the
   longest).
6. **Reachable again.** Add an item to the tray's About submenu, "Your data
   and Wantastic…", that opens the same window with the policy button and a
   single **Close** button (no acceptance). `compliance-gaps.md` #5 asks for
   this ("for example in Settings → Privacy"; the tray has no Settings, so
   About is the place).
7. **Never in the way of stopping.** Disconnect and Quit always work and never
   show this screen.
8. **New version of the text.** Store the accepted version number. When the
   lawyer changes the text in a way that matters (new data category, new
   recipient), raise `DataDeclaration.currentVersion`; the screen then
   appears once more on the next launch of the **app**. Wording fixes do not
   raise it.
   **Known gap:** after a raise, the user's existing VPN configuration can
   still start the extension without the app: the VPN switch in System
   Settings (and on-demand rules, if they are ever added). The acceptance is
   in the app's own `UserDefaults.standard`, which the extension cannot
   read, so the tunnel can reconnect before the new text was shown. It does
   not matter on first install (no configuration exists before Continue) or
   while `currentVersion` stays 1. Options (open decision in `checklist.md`):
   (a) accept the gap and state it; (b) keep the acceptance in the App Group
   suite (`UserDefaults(suiteName:)`, reason `1C8F.1` instead of `CA92.1`
   in `PrivacyInfo.xcprivacy`) and make the extension's `startTunnel` fail
   with a clear error while the accepted version is below the current one,
   until the app has shown the screen again.
9. **Language.** The same resolution as the tray (`trayLanguage`:
   `WANTASTIC_LANG`, then the user's preferred languages, then English), so
   the screen and the menu always speak the same language. In the four
   translations, show the one-line "English prevails" footer under the
   buttons, in small secondary text.
10. **Arabic.** Lay the window out right to left
    (`userInterfaceLayoutDirection = .rightToLeft` on the content view, text
    alignment `.natural`). Keep "Wantastic", "Ask AI", "IP" and URLs as Latin
    text inside the Arabic sentences; they render left to right inside the
    RTL paragraph without extra marks in the strings below, but check the
    rendering on a real Mac.
11. **Accessibility.** Heading as the window's accessibility title, body text
    selectable and readable by VoiceOver in order, buttons with their visible
    labels, works in light and dark mode and with larger text.

### Storage

- `UserDefaults.standard` of the **app** (not the extension, not the App
  Group): key `dataDeclaration.acceptedVersion` (Int) and
  `dataDeclaration.acceptedAt` (Date). This is what `DataDeclaration.swift`
  does today.
- On first install the extension does not need it: it cannot start before
  the app has saved a configuration, and the app saves one only after
  Continue. After a raise of `currentVersion` it would need it (rule 8,
  known gap).
- This is the only `UserDefaults` use, and the reason `PrivacyInfo.xcprivacy`
  declares `NSPrivacyAccessedAPICategoryUserDefaults` with `CA92.1`. If the
  flag moves to the App Group suite, change that reason to `1C8F.1`.
- Acceptance stays on the Mac. It is not sent to Wantastic. (If the lawyer
  wants a server-side record of consent, that is a new data flow and must be
  added to the label and policy.)

### Strings for the tray catalog

Add the strings to `Catalog.swift` under one prefix, for all five languages
at once (`CatalogParityTests` checks that every language has every key):

| Key | Content |
|---|---|
| `consent.title` | heading |
| `consent.collect` | paragraph 1 (bold lead-in included as its own key `consent.collect.lead`) |
| `consent.traffic` | paragraph 2 (+ `consent.traffic.lead`) |
| `consent.use` | paragraph 3 (+ `consent.use.lead`, the bold first sentence) |
| `consent.askai` | paragraph 4 |
| `consent.policy` | policy button |
| `consent.continue` | continue button |
| `consent.close` | close button (re-opened from About) |
| `consent.translation` | the "English prevails" footer (empty in `en`) |
| `consent.menu` | About submenu item |

## Text, English (binding)

> **Your data and Wantastic**
>
> **We collect:** your account details (email, name, phone number); billing status; device details (name, OS, public keys, private network address); the public IP address you connect from, connection times and traffic amounts; and, for network equipment you choose to manage, device status and telemetry, which can include location.
>
> **How traffic moves:** your devices connect directly when possible. Otherwise our server relays your encrypted traffic. It is decrypted only in memory to forward it, and never inspected, logged or stored.
>
> **We use data only to run, secure and support your private network.** We do not sell, use, or disclose to third parties any data for any other purpose. No ads, no tracking.
>
> Ask AI is optional and asks before sending data.
>
> [Read the Privacy Policy]   [Continue]

129 words with heading and buttons (the legal target is 150 or fewer).
Re-opened from About: [Read the Privacy Policy] [Close]. About menu item:
"Your data and Wantastic…".

## Français

> **Vos données et Wantastic**
>
> **Nous collectons :** les informations de votre compte (adresse e-mail, nom, numéro de téléphone) ; l’état de votre facturation ; les informations de vos appareils (nom, système d’exploitation, clés publiques, adresse sur le réseau privé) ; l’adresse IP publique depuis laquelle vous vous connectez, les heures de connexion et les volumes de trafic ; et, pour les équipements réseau que vous choisissez de gérer, leur état et leur télémétrie, qui peuvent inclure leur position.
>
> **Comment circule le trafic :** vos appareils se connectent directement quand c’est possible. Sinon, notre serveur relaie votre trafic chiffré. Il n’est déchiffré qu’en mémoire, pour être transmis, et n’est jamais inspecté, journalisé ni conservé.
>
> **Nous utilisons les données uniquement pour faire fonctionner, sécuriser et assurer le support de votre réseau privé.** Nous ne vendons, n’utilisons ni ne communiquons à des tiers aucune donnée à d’autres fins. Pas de publicité, pas de pistage.
>
> Ask AI est facultatif et demande votre accord avant d’envoyer des données.
>
> [Lire la politique de confidentialité]   [Continuer]
>
> *Ceci est une traduction ; en cas de différence, la version anglaise prévaut.*

Close: [Fermer]. About menu item: "Vos données et Wantastic…".

## العربية

> **بياناتك وWantastic**
>
> **نجمع:** بيانات حسابك (البريد الإلكتروني، الاسم، رقم الهاتف)؛ وحالة الفوترة؛ وبيانات أجهزتك (الاسم، نظام التشغيل، المفاتيح العامة، العنوان في الشبكة الخاصة)؛ وعنوان IP العام الذي تتصل منه، وأوقات الاتصال وكميات حركة البيانات؛ وبالنسبة لمعدات الشبكة التي تختار إدارتها، حالة الأجهزة وبيانات القياس عن بُعد، والتي قد تتضمن الموقع.
>
> **كيف تنتقل حركة البيانات:** تتصل أجهزتك ببعضها مباشرةً متى أمكن ذلك. وإلا فإن خادمنا يمرّر حركة بياناتك المشفّرة. لا يُفكّ تشفيرها إلا في الذاكرة لتمريرها، ولا تُفحص أو تُسجَّل أو تُخزَّن أبدًا.
>
> **نستخدم البيانات فقط لتشغيل شبكتك الخاصة وتأمينها ودعمها.** لا نبيع أي بيانات، ولا نستخدمها، ولا نكشفها لأطراف ثالثة لأي غرض آخر. لا إعلانات ولا تتبّع.
>
> ميزة Ask AI اختيارية وتطلب إذنك قبل إرسال أي بيانات.
>
> [قراءة سياسة الخصوصية]   [متابعة]
>
> *هذه ترجمة؛ وعند وجود أي اختلاف تسود النسخة الإنجليزية.*

Close: [إغلاق]. About menu item: "بياناتك وWantastic…".

## Español

> **Tus datos y Wantastic**
>
> **Recopilamos:** los datos de tu cuenta (correo electrónico, nombre, número de teléfono); el estado de facturación; los datos de tus dispositivos (nombre, sistema operativo, claves públicas, dirección en la red privada); la dirección IP pública desde la que te conectas, las horas de conexión y la cantidad de tráfico; y, para los equipos de red que decidas administrar, su estado y telemetría, que pueden incluir su ubicación.
>
> **Cómo circula el tráfico:** tus dispositivos se conectan directamente cuando es posible. Si no, nuestro servidor retransmite tu tráfico cifrado. Solo se descifra en memoria para reenviarlo, y nunca se inspecciona, se registra ni se almacena.
>
> **Usamos los datos solo para hacer funcionar, proteger y dar soporte a tu red privada.** No vendemos, usamos ni revelamos a terceros ningún dato para ningún otro fin. Sin anuncios ni rastreo.
>
> Ask AI es opcional y te pide permiso antes de enviar datos.
>
> [Leer la política de privacidad]   [Continuar]
>
> *Esto es una traducción; si hay diferencias, prevalece la versión en inglés.*

Close: [Cerrar]. About menu item: "Tus datos y Wantastic…".

## Deutsch

> **Deine Daten und Wantastic**
>
> **Wir erheben:** deine Kontodaten (E-Mail-Adresse, Name, Telefonnummer); den Abrechnungsstatus; Gerätedaten (Name, Betriebssystem, öffentliche Schlüssel, Adresse im privaten Netzwerk); die öffentliche IP-Adresse, von der aus du dich verbindest, Verbindungszeiten und Datenmengen; und für Netzwerkgeräte, die du verwalten möchtest, deren Status und Telemetrie, die auch den Standort enthalten können.
>
> **So läuft dein Datenverkehr:** Deine Geräte verbinden sich direkt, wenn möglich. Sonst leitet unser Server deinen verschlüsselten Datenverkehr weiter. Er wird nur im Arbeitsspeicher entschlüsselt, um ihn weiterzuleiten, und nie untersucht, protokolliert oder gespeichert.
>
> **Wir nutzen Daten nur, um dein privates Netzwerk zu betreiben, zu schützen und zu unterstützen.** Wir verkaufen, nutzen oder übermitteln an Dritte keine Daten für irgendeinen anderen Zweck. Keine Werbung, kein Tracking.
>
> Ask AI ist optional und fragt, bevor Daten gesendet werden.
>
> [Datenschutzerklärung lesen]   [Weiter]
>
> *Dies ist eine Übersetzung; bei Abweichungen gilt die englische Fassung.*

Close: [Schließen]. About menu item: "Deine Daten und Wantastic…".

Register: the tray uses "vous" in French, "tú" in Spanish and "du" in
German, so the screen does too. All four translations are mine and must be
checked by a native speaker and by the lawyer before release; the English
text is binding.

## The text does not yet match what the Mac app does

`privacy-label.md` (mismatches 1, 2, 5 and 12) found four flows the legal
text does not mention. Each must be **either turned off or added to this
screen** (and to the policy and label) before submission. These are owner
decisions (`checklist.md`, "Open decisions"); the built screen shows the
v0.1 text without any of these clauses:

| Flow | Clause to add if it stays (English) | Words |
|---|---|---|
| Daily automatic speed test against speedtest.net (D11) | in "We collect": "a daily internet speed test through speedtest.net, which sees your public IP address;" | +13 |
| LAN neighbour table, other devices' IP and MAC (D10) | in "We collect": "the addresses of other devices on your local network;" | +9 |
| All DNS lookups go to the hub, then Cloudflare 1.1.1.1 (D13) | in "How traffic moves": "While connected, your DNS lookups go through our server to Cloudflare's public resolver and are not logged." | +17 |
| The hub's location estimate falls back to ipwho.is with the public IP (mismatch 12; a hub flow, not Mac code) | in "We collect", after the public IP: "(its approximate location may be looked up with ipwho.is)" | +9 |

With the first three the text is about 168 words, over the 150 target (about
177 with the fourth), and the speed test, DNS and ipwho.is clauses sit badly
next to "We do not … disclose to third parties any data", which 5.4 requires
the policy to promise. That is the strongest
argument for turning the speed test off in the Mac app and for keeping DNS
inside Wantastic (or sending only tenant names to the hub). Owner decision;
the translations of whichever clauses stay are written once the lawyer has
fixed the English.

Two smaller points for the lawyer:

- "Ask AI is optional and asks before sending data" describes the console,
  which the Mac app opens in the browser. Keep it (same account) or drop it
  from the Mac version; the legal draft prefers keeping it. The built screen
  keeps it (`consent.askai`). Open decision in `checklist.md`.
- "phone number" becomes "phone number (optional)" if compliance gap #2 is
  resolved that way.
