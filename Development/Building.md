# Build Ears

Apple-silicon Mac, macOS 15 or newer, and full Xcode 16 or newer are required.
The standalone Command Line Tools do not include the SwiftUI compiler plugins.

1. Install Xcode from the Mac App Store, launch it once, and accept its license.
2. Select it: `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`. The build script finds Xcode on its own, but selecting it also lets `swift build` and `swift test` run directly.
3. From this directory, run `./Scripts/build-app.sh`.
4. Open `dist/Ears.app`.
5. Follow **Set up Ears** to download the local models and allow microphone access. macOS checks System Audio Recording permission when capture starts. The same controls are in Settings; **Verify or Repair Models…** remains available after installation.

The model download is the only required network-backed operation for recording. Local exports remain offline. Ears can also keep Markdown transcript copies in a user-selected folder, including a folder synced by Google Drive for desktop. Google Docs transmits transcript content only after explicit selection and Google consent.

The default build uses ordinary hash-bound ad-hoc signing. Rebuilding changes this identity and may require granting macOS privacy permissions again. For a stable certificate-bound development identity, set `CODE_SIGN_IDENTITY` to an installed development certificate's name when building. The build never creates certificates or changes the TCC database.

## Optional Google Docs configuration

Google Docs export uses Google Sign-In 9.x with only the `drive.file` scope. Configure an iOS-type OAuth client for bundle identifier `com.jonathan.ears`, then package an Apple-signed build without storing credentials in the repository:

```sh
GOOGLE_CLIENT_ID="…apps.googleusercontent.com" \
GOOGLE_REVERSED_CLIENT_ID="com.googleusercontent.apps.…" \
APPLE_TEAM_ID="…" \
CODE_SIGN_IDENTITY="Apple Development: …" \
./Scripts/build-app.sh
```

The build script injects the client ID and reversed callback scheme into the packaged app and signs it with the Keychain access group required for persistent macOS sign-in. A normal local build omits Google configuration and shows an actionable message in Settings.

If the Apple account’s App Identifier Prefix differs from its Team ID, also set `APP_IDENTIFIER_PREFIX` to the prefix shown in the Apple Developer portal.
