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
PUBLIC_EARFI_VERSION=1.0.0 PUBLIC_EARFI_BUILD=1 \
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
