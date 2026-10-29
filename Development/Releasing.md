# Release Ears

## Version and source identity

Choose **Ears → About Ears**, or **About Ears** from the menu-bar icon menu,
to see the installed app's version, build number, and source revision, for example
`0.2.2 (5, abc1234)`.

`Resources/Info.plist` is the source of truth: `CFBundleShortVersionString`
is the release version (currently `0.2.2`), and `CFBundleVersion` is the build
number (currently `5`). Update the release version for a new release and
increment the build number for each distributed build, including rebuilds of
the same release. Commit those changes before building. The packaging script
copies this metadata into the app before signing; never edit a signed app's plist.

The build script also stamps the full Git commit hash into `EarsSourceRevision`.
About shows its first seven characters, with `-dirty` when tracked changes or
untracked files were present at build time (ignored build output does not count).
A dirty revision identifies the base commit but cannot reproduce the uncommitted
changes; distribute clean, committed builds. Source archives without Git metadata
record `unknown` and omit the revision from About. The hash is kept separate from
Apple's numeric version/build fields. A checksum of the final distribution ZIP,
if needed, is a separate artifact checksum rather than a source version.

Running the unpackaged Swift executable shows “Development” because it has no
app bundle version metadata.

## Signing and notarization

Create a **Developer ID Application** certificate through Xcode's account settings.
The certificate and its private key must be available in your local Keychain.
Developer ID builds enable Hardened Runtime, secure timestamping, and audio-input
access. The optional Google keychain access group is included only when Google
Sign-In is configured.

For the one-time notarization login, generate an app-specific password at
[Apple Account](https://account.apple.com/) under **Sign-In and Security → App-Specific Passwords**.
Run the following in Terminal, replacing the email and team ID with your own:

```sh
xcrun notarytool store-credentials ears-notary \
  --apple-id "YOUR_APPLE_ACCOUNT_EMAIL" \
  --team-id "YOUR_TEAM_ID"
```

Enter the app-specific password at the secure prompt. The command validates and
stores it in Keychain; do not put the password in the repository or command arguments.

To build, sign, notarize, staple Apple's ticket, and create the distribution ZIP:

```sh
CODE_SIGN_IDENTITY="Developer ID Application: Your Name (YOUR_TEAM_ID)" \
NOTARY_PROFILE="ears-notary" \
./Scripts/release-app.sh
```

Share `dist/Ears-notarized.zip` only after the command succeeds. It contains the
stapled app and is created after signature, ticket, and Gatekeeper verification.
Each changed build needs its own notarization. The last successful ZIP remains
in place if a later release fails; it is not the failed build.
The submission status and ID are saved to `dist/notarization-result.plist`.
If rejected, retrieve Apple's diagnostic log with
`xcrun notarytool log SUBMISSION_ID --keychain-profile ears-notary`.
Before sharing a first signed release, check model loading, microphone/system
capture, and transcript editing/export on a fresh account or another Mac.

## Release acceptance


- Build with `Scripts/release-app.sh` using the Developer ID certificate and notary Keychain profile described above. Share only after notarization, ticket validation, and Gatekeeper assessment succeed.
- Share the release ZIP, not your Application Support folder, preferences, or repository. Models download separately on the recipient's Mac.
- Coaching, Claude settings, and pre-call context controls are hidden unless the recipient explicitly sets `EarsCoachingEnabled`. Your local preference is not part of the app bundle.
- Release builds are signed with Developer ID and notarized. macOS may still ask to confirm opening a downloaded app; an unidentified-developer or damaged-app warning needs investigation. Managed Macs may restrict installation.
- Test first launch in a fresh macOS user account: no installed models or permissions, download and verify models, grant permissions, record, stop, reopen the saved transcript, and export. Confirm no coaching controls appear.
- Do a short call in the tester's usual meeting app, checking that both microphone and remote speech appear in the saved transcript. Test headphones first, then laptop speakers if needed.


Tag the clean, committed source used to build the app. Upload the stapled ZIP and its SHA-256 checksum to GitHub Releases. Use a prerelease for builds awaiting verification on another Mac.

The current release workflow is for direct Developer ID distribution. Mac App Store submission is a separate workflow requiring App Sandbox and App Review; publishing the source does not replace those requirements.
