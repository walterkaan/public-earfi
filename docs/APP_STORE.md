# Mac App Store build

The App Store build is a separate, sandboxed variant of RoomCast. The direct
DMG build is unchanged (bundle ID `channel.roomcast.app`, Developer ID,
notarised). Neither build touches the other's files, except that both write to
`dist/RoomCast.app`.

| | Direct DMG | Mac App Store |
|---|---|---|
| Bundle ID | `channel.roomcast.app` | `channel.roomcast.mac` |
| Compile flag | none | `APPSTORE` (`-Xswiftc -DAPPSTORE`) |
| Sandbox | no | yes |
| Check for Updates | yes | removed (the store updates the app) |
| Usage statistics | yes | removed (no toggle, no network reports) |
| Entitlements | `PublicEarFi.entitlements`, `ffmpeg.entitlements`, `mediamtx.entitlements` | `appstore-app.entitlements`, `appstore-helper.entitlements` |

The sandboxed app has app-sandbox, network server and client, audio input, and
user-selected read/write files (poster save panel). FFmpeg and MediaMTX are
signed with app-sandbox and inherit only, so they run inside the app's sandbox.
With the sandbox on, the port-conflict check does not call `lsof`, so a
conflict message may not name the program using a port. BlackHole is optional.

## 1. Local sandbox test (no certificates)

On the Mac:

```bash
cd ~/Developer/roomcast-mac && git fetch && git checkout cursor/appstore-build-d533
APPSTORE=1 PUBLIC_EARFI_VERSION=1.0.0 ./scripts/build-app.sh   # ad-hoc signed, sandboxed
open dist/RoomCast.app
```

Add `SKIP_X86=1` for a faster arm64-only build. Ad-hoc signing still applies
the sandbox entitlements. Settings and logs now live in
`~/Library/Containers/channel.roomcast.mac/`, so this is a fresh start and does
not read the direct app's settings.

Check the sandbox is on: `codesign -d --entitlements :- dist/RoomCast.app`, and
in Activity Monitor turn on View > Columns > Sandbox. RoomCast should say Yes.

Watch for blocked actions while you test:

```bash
log stream --style compact --predicate '(sender == "Sandbox" OR process == "sandboxd" OR eventMessage CONTAINS "deny(") AND eventMessage CONTAINS "RoomCast"'
```

(or Console.app, search `Sandbox` and `deny`).

## 2. Certificates and profile (Apple Developer portal)

At developer.apple.com, Certificates, Identifiers & Profiles:

1. **Certificates**: create **Apple Distribution** (signs the app) and **Mac
   Installer Distribution** (signs the .pkg). Create each from a CSR (Keychain
   Access > Certificate Assistant > Request a Certificate from a CA), download
   it, and double-click to install in the login keychain.
2. **Identifiers**: register macOS App ID `channel.roomcast.mac` (an explicit
   ID, if App Store Connect has not already made it).
3. **Profiles**: create a **Mac App Store Connect** distribution profile for
   `channel.roomcast.mac`, choose the Apple Distribution certificate, download
   the `.provisionprofile`.

Check names with `security find-identity -v`. The installer certificate may be
called `3rd Party Mac Developer Installer: ...` or `Mac Installer Distribution: ...`.

## 3. Signed .pkg

```bash
APPSTORE_PROFILE=~/Downloads/RoomCast_Mac_AppStore.provisionprofile \
PUBLIC_EARFI_VERSION=1.0.0 PUBLIC_EARFI_BUILD=4 \
./scripts/package-appstore.sh
```

Overrides: `APPSTORE_APP_IDENTITY`, `APPSTORE_INSTALLER_IDENTITY`,
`APPSTORE_TEAM_ID`, `APPSTORE_BUNDLE_ID`. The script builds a universal app,
embeds the profile as `Contents/embedded.provisionprofile`, signs helpers then
app, makes `dist/RoomCast-AppStore-<version>.pkg`, and prints the signed
entitlements. It never uploads. Each upload needs a higher
`PUBLIC_EARFI_BUILD` number.

## 4. Validate and upload (you run these)

```bash
xcrun altool --validate-app -f dist/RoomCast-AppStore-1.0.0.pkg -t macos --apiKey KEY_ID --apiIssuer ISSUER_ID
xcrun altool --upload-app   -f dist/RoomCast-AppStore-1.0.0.pkg -t macos --apiKey KEY_ID --apiIssuer ISSUER_ID
```

Or use the Transporter app. The build then shows in App Store Connect and
TestFlight after processing. Nothing is submitted for review until you choose it.

## Also needed in App Store Connect

Privacy answers (the App Store build sends no usage data), the export
compliance question (the app uses encryption only for standard networking;
answer for yourself), screenshots and the description.

## RoomCast Pro (in-app purchases)

The App Store build (`APPSTORE=1`) limits a broadcast to 3 phones listening at
once. RoomCast Pro lifts the limit. The direct (DMG) build has no limit and no
StoreKit code.

Products for `channel.roomcast.mac`:

| Product ID | Type |
| --- | --- |
| `RoomCastMac_Monthly` | auto-renewable subscription |
| `RoomCastMac_Yearly` | auto-renewable subscription (same group) |
| `RoomCast_Mac_Pro_lifetime` | non-consumable |

Owning any of the three means Pro, unless the transaction is revoked or the
subscription has expired. The app checks `Transaction.currentEntitlements` at
launch, hourly, and on every `Transaction.updates` event. Settings > General >
RoomCast Pro (and the Upgrade button under "Listening now" on the main window) opens the paywall, which
also has Restore Purchases.

How the limit works: the app's listener page server (the one on the public
port) asks before it passes a phone's WebRTC offer to MediaMTX. Past the limit it
answers 400, and the phone's page shows "This broadcast is full…". MediaMTX
never sees that phone. Buying or restoring Pro lifts the limit at once, with no
restart; phones that were refused reconnect by themselves within about 8 seconds.
Phones already connected are never kicked.

### Testing

`RoomCast.storekit` in the repo root holds the three products with placeholder
prices. A SwiftPM app has no Xcode scheme, so the StoreKit configuration cannot
be attached to a run. Test one of these ways:

- **Xcode:** File > Open the package folder, edit the `RoomCast` scheme, set
  Options > StoreKit Configuration to `RoomCast.storekit`, and run an
  `APPSTORE=1` build from Xcode (add `-DAPPSTORE` under Other Swift Flags, or
  open the package with that flag). Use Debug > StoreKit > Manage Transactions
  to expire or refund.
- **Sandbox tester (works with the built app):** in App Store Connect > Users and
  Access > Sandbox, create a tester. Build with `APPSTORE=1` and sign with the
  development or distribution certificate and the Mac App Store profile (so the
  app has the in-app purchase capability). Sign in to the tester under System
  Settings > Developer > Sandbox account (or when the purchase sheet asks). Sandbox
  subscriptions renew every few minutes: monthly about 5 minutes, yearly about
  1 hour, and they stop after a handful of renewals, which tests expiry.
- **TestFlight** builds use the sandbox too, once the products are attached to the
  build in App Store Connect.

Quick check: connect 4 phones to a free build. The 4th shows "This broadcast is
full…" and the Mac shows red "Someone couldn't join…" under the Upgrade button.
Buy with the sandbox tester and the 4th phone connects.

Every admission decision goes to the app log with the source "admission", for
example "cap=3 active=2 pending=0 -> admit" and "cap=3 active=3 pending=0 ->
refuse". At Start the log says whether admission is wired and gives the cap and
isPro with the entitlements StoreKit verified and their environment (Xcode,
Sandbox, Production). A sandbox or Xcode purchase made while testing stays
owned: "cap=none" with "isPro=true entitlements: RoomCast_Mac_Pro_lifetime
[Sandbox]" means the limit is lifted on purpose. To test the free limit again,
clear the tester's purchase history (App Store Connect > Users and Access >
Sandbox > the tester > Clear Purchase History) or delete the transaction in
Xcode's Manage Transactions, then restart the app.

`AdmissionEndToEndTests` (opt-in, runs on Linux too) serves the real listener
page with a cap of 3 next to a real MediaMTX; see the comment in that file.

### App Store Connect checklist

- Paid Apps Agreement accepted, with banking and tax info.
- Subscription group (e.g. "RoomCast Pro") containing Monthly and Yearly; yearly
  ranked above monthly. Give the group and each product a display name and
  description, a price, and review screenshot (the paywall).
- Lifetime non-consumable with name, description, price and review screenshot.
- Attach the products to the app version when submitting.
- Terms of Use and Privacy Policy links (the paywall links to
  roomcast.channel/terms and roomcast.channel/privacy). Put the privacy URL in the
  app record and mention the terms link in the description or use the standard
  Apple EULA.


## Submission prep (12 Dec 2026)

- The "Support RoomCast" section (Ko-fi, Patreon, Buy Me a Coffee) is removed
  from both builds.
- Info.plist has `ITSAppUsesNonExemptEncryption` = false (only standard
  WebRTC/DTLS/HTTPS encryption) and `NSHumanReadableCopyright` "© 2026 Walter
  Kaan". `LSApplicationCategoryType` stays `public.app-category.utilities`.
- `scripts/build-app.sh` copies `Sources/PublicEarFi/Resources/PrivacyInfo.xcprivacy`
  to `Contents/Resources`. It declares no tracking, no tracking domains, no
  collected data, UserDefaults (CA92.1) and file timestamps (C617.1, for
  `attributesOfItem` in the log rotation, inside the app container). The Swift
  code uses no uptime, disk-space, boot-time or keyboard APIs. The bundled
  FFmpeg and MediaMTX are command-line helpers, not frameworks or SDKs.
- The next upload is build 4 (build 3 was the last upload): pass `PUBLIC_EARFI_BUILD=4`. Without it the
  scripts default to build 1, which App Store Connect would reject.
