# Hush for iPhone and iPad

A native SwiftUI companion to the [Hush CLI](../bws-tui/). Search Bitwarden Secrets Manager, read, copy, pin, add, edit and delete secrets, and make or rename projects, from a phone or tablet. Distribution is through a private, internal TestFlight group.

## Connect

1. Enable a device passcode.
2. Create a Bitwarden Secrets Manager machine account and access token with access to the projects you need. Creating secrets also needs write access.
3. Open Hush, choose the matching US or EU region, and paste the access token. The screen shows where to get one. This is a Secrets Manager access token, not a password-manager master password or API key.
4. Complete device authentication. Hush asks before it uses the token, and saves it in this device's Keychain after sign-in succeeds.

The token does not sync through iCloud or device backups. Locking clears the live session. Forgetting the connection removes its saved credential and does not delete anything in Bitwarden.

## Use

Hush asks for Face ID, Touch ID, or your passcode by itself when you open it or come back to it. It asks once per visit. After a cancelled prompt, or after you lock it yourself, tap Unlock.

Search finds secrets where every word is in the key or the project name, or starts the ID. Project filters and selections use IDs, so equal names do not merge records. Open a row to fetch its value. Values start hidden. The copy button on a row fetches the value and copies it without opening the secret. Copy is local to the device and expires after 30 seconds. Pin a secret to keep it at the top of the list. Hush stores the IDs of pinned secrets on the device, and nothing else about them. Pull down to refresh.

Make a project from the project menu on an iPhone, from the sidebar on an iPad, or while you add or edit a secret. Rename one in the same menu, or swipe it in the sidebar. To delete a project, use the Bitwarden web app.

Add a secret with a key, value, and project. Notes are optional. A definite rejection keeps the draft. If the server's response is uncertain, Hush does not retry the write. Refresh, inspect matching new records, and explicitly acknowledge the result before another create. A matching name is evidence to inspect, not proof of which request created it.

Edit the key, note, project, or value of a secret, from the open secret or from the list. The stored value stays unless you replace it, and the form never shows it. Hush checks for a newer version first. When it finds one, nothing is saved, your changes stay in the form over the newest version, and you decide. Bitwarden does not keep the value you replace. A new value keeps its line breaks and quotes as typed or pasted, and you see it while you type. Hush blocks third-party keyboards. A copy from the value editor follows the same rules as any other copy, and the editor offers no Share, Look Up or Translate.

Delete asks first and names the secret and its project. Bitwarden keeps a deleted secret in its trash for 30 days, and an organization owner or admin can restore it in the web app. An edit or a delete whose result is unknown is never sent again. Hush offers a check that only reads.

## Privacy

The catalog holds metadata only. Values and notes are fetched on demand and are not cached to disk. The app covers its content when inactive and locks in the background. Details, drafts, and an app-owned clipboard entry are cleared when locked. The background lock has three exceptions. An unfinished add or edit stays in memory, and an edit keeps only what you typed, out of reach of every screen, and comes back after the next unlock. Lock, Cancel, a save, Forget, a new token, or the end of the app erases it. A half-typed access token stays in its field, because the connect screen shows nothing from a vault. A copied value stays so you can paste it in another app, and iOS removes it 30 seconds after the copy. Back in the app, Lock clears it again. The app does not clear text another app has since copied.

Pinned secrets are the one thing from the vault that Hush keeps on the device: their Bitwarden IDs, as an app-local preference, without a key, a value or a note. Signing in to another vault, deleting the secret, or Forget token removes them.

Credentials use `WhenPasscodeSetThisDeviceOnly` and user presence. The Rust session and in-flight work use a serial queue. Lock invalidates the session immediately, so a late response cannot unlock it or restore its contents. This reduces retention but does not promise that Swift strings can be securely erased from process memory.

The privacy manifest declares app-local preferences and file metadata used when reading the bundled notices file. The bridge passes `state_file: None` and does not initialize the SDK database. Hush does not enable Rust backtraces or read an SDK state file. Dormant Rust file and diagnostic symbols do not describe an additional app feature. The file metadata declaration applies to files in the app container, not arbitrary library paths.

## Build and test

Use an Apple silicon Mac with Xcode, an iOS simulator runtime, Rust, Python 3, and XcodeGen. The app supports iOS and iPadOS 17 or later. The bridge currently builds arm64 device and simulator slices. It links Apple's system SQLite to satisfy the SDK's rusqlite dependency. Release verification rejects SQLite imports outside the checked iOS 17 set.

```sh
brew install xcodegen
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
cd hush-ios
scripts/build-bridge.sh
xcodegen generate
scripts/test.sh
```

`project.yml` is the project source. Generated Xcode projects, build output, profiles, certificates, and archives stay out of Git. `test.sh` runs the app's tests on one available iPhone and one available iPad simulator. From the repository root, `bun run check:hush-ios-bridge` runs Rust formatting, tests, and Clippy.

## TestFlight

Use [App Store Connect CLI](https://github.com/rorkai/App-Store-Connect-CLI) for Apple account operations and upload. API authentication and Apple web-session authentication are separate. New app records use `asc web apps create`. Build uploads use an App Store Connect API key. Keep credentials outside the checkout.

Before archiving, install an Apple Distribution identity and an App Store profile for `studio.aoj.hush`. Set these environment variables from the verified signing configuration.

| Variable | Value |
| --- | --- |
| `HUSH_TEAM_ID` | Apple developer team ID |
| `HUSH_PROFILE_NAME` | Installed App Store profile name |
| `HUSH_SIGNING_KEYCHAIN` | Keychain holding the distribution private key |
| `HUSH_BUILD_NUMBER` | Unused positive build number |

```sh
scripts/archive.sh
asc builds upload --app "$ASC_APP_ID" \
  --ipa ".build/export-${HUSH_BUILD_NUMBER}/Hush.ipa" --wait
```

The archive script exports for internal TestFlight only. After Apple processes the upload, attach it to the intended internal group and verify that the build is available to its tester. An uploaded file alone is not a usable TestFlight build. Do not submit an App Store release.

The app contains standard encryption through the Bitwarden SDK as well as transport encryption. This internal TestFlight build is not distributed on the French App Store. Apple requires no documentation for that combination and directs apps without required documentation to declare the exemption in Info.plist. The project sets `ITSAppUsesNonExemptEncryption` to `false` on that basis, not on a claim that it uses only operating-system encryption. Reassess this setting if distribution or cryptography changes. See [Apple's documentation table](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption) and [Info.plist guidance](https://developer.apple.com/help/app-store-connect/manage-app-information/determine-and-upload-app-encryption-documentation).

## Structure and licenses

- `Sources/App` owns SwiftUI screens and navigation.
- `Sources/Core` owns session state, credential storage, clipboard lifetime, and the C boundary adapter. Its [API contract](Sources/Core/API.md) describes the view interface.
- `Bridge` pins the official Bitwarden Rust SDK and exposes four C functions. See the [wire contract](Bridge/contract.md).
- `Tests` covers core behavior and user journeys.

Hush's source license does not replace the SDK or dependency licenses. The Bitwarden SDK has its own [SDK license](https://github.com/bitwarden/sdk-sm/blob/main/LICENSE). This build is for personal use with Bitwarden and internal TestFlight distribution. Bundled dependency notices are in `Resources/ThirdPartyNotices.txt`. Run `python3 scripts/notices.py` after changing `Bridge/Cargo.lock` to refresh them from the locked dependency sources.
