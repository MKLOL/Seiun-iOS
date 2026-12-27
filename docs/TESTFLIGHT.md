# Shipping Seiun to TestFlight

## Apple account setup

A fresh install of Seiun has its own sandbox, Keychain and private CloudKit data. Keep the previous app installed until you have verified your content in Seiun. The reader accepts the previous library backup extension and URL scheme. Recordings and videos need separate copies. If a build was uploaded under the previous ID, [Apple requires a new app record](https://developer.apple.com/documentation/xcode/changing-the-bundle-identifier).

Xcode automatic signing has linked `com.ristache.seiun` to `iCloud.com.ristache.seiun`. Use the same paid team for the **Seiun – Japanese Immersion** record in App Store Connect. Deploy the container schema for TestFlight. The [App Store checklist](APP_STORE_CHECKLIST.md) covers rights, listing materials and device acceptance. See Apple’s [app record instructions](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/) and [CloudKit deployment guide](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema).

Configure automatic signing for the team's Xcode account or a team API key with provisioning access. Set `TEAM_ID` in the ignored `.shipenv` file alongside `ship.sh`, or in the shell environment. To upload, configure one of these credential pairs there.

| Upload credential | Settings |
| --- | --- |
| App Store Connect team API key | `ASC_KEY_ID` and `ASC_ISSUER_ID`. Place `AuthKey_<key ID>.p8` in `~/.appstoreconnect/private_keys/`, or set `ASC_KEY_PATH` to the file. |
| Apple Account with an app-specific password in Keychain | `APPLE_ID` and `KEYCHAIN_ITEM`. Create the item with `xcrun altool --store-password-in-keychain-item`. Sign into the team in Xcode for provisioning. |

## Build and upload

Install the project’s build prerequisites from the [README](../README.md#development). The release gate uses a Python environment with the `regex` package. The script uses the active environment or `build/parity-python/bin/python` when present. It runs the server and iOS regression suites before archiving.

Set `HOSHI_IOS_DEVICE_FAMILY="iPhone Duo"` when running `tools/test_ios_parity.py` for the fold,
rotation and playback checks. The default phone run uses a conventional iPhone. The simulator
gate allows up to 30 minutes for the cold build and hosted tests together. UI tests have
their own 30-minute limit. Individual performance assertions retain their shorter limits.

For uploads, `ship.sh` requires all four [sample files](SAMPLE_MEDIA.md), turns on the welcome
media UI checks and verifies the actual archive against the originals. It checks the compiled
comic, glossary and preview and runs sample deletion and restoration on a separate clean install.
To recheck the compiled catalog, run
`python3 tools/test_ios_parity.py --verify-welcome-assets path/to/Seiun.app/Assets.car`.
To exercise the same
examples directly, run `TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA=1 python3 tools/test_ios_parity.py`
from the configured Python environment. A local build-only run can still omit the samples.

### Apple silicon Mac

Test the signed iPad build on a Mac using a [TestFlight group with Mac testing enabled](https://developer.apple.com/help/app-store-connect/test-a-beta-version/test-iphone-and-ipad-apps-on-macs-with-apple-silicon/).
Resize the window, import a file, turn pages with the trackpad, zoom and look up a word.
Play an unrelated local movie, pause and resume, then check both sound and picture after a seek.
Follow the [desktop Anki setup](../README.md#desktop-anki-on-mac) with a disposable profile.
Check Japanese text, the definition and a sound attachment in the saved note. Retry the word with
duplicates disabled, then quit Anki and confirm Seiun reports that the connection is unavailable.

### Hardware acceptance

Use an unlocked, paired development device signed in to iCloud. The Japanese speech test
needs iOS or iPadOS 26 or later, a supported device and space for Apple's Japanese model.
Verify the exact device and the development profiles for Seiun and the UI runner. The Debug
app has Seiun’s normal bundle identifier. Check for an existing installation before replacing it.

Build with the welcome media. Target only the selected device. Set
`TEST_RUNNER_HOSHI_DEVICE_ACCEPTANCE=1` for xcodebuild and use the following Debug tests.

| Scheme | Test filter | Checks |
| --- | --- | --- |
| Hoshi Reader | `-only-testing:HoshiReaderTests/DeviceAcceptanceTests` | Transcribe the bundled audio, then back up a temporary recording to development iCloud, restore to a second temporary folder and verify removal. |
| HoshiReaderUITests | `-only-testing:HoshiReaderUITests/DeviceAcceptanceUITests` | Read along, check background progress and Now Playing controls, then back up and remove a new copy of the sample. |

The opt-in Debug test host bypasses normal shelf startup and sync. The UI test checks for
a separate **Seiun device test** screen with a single local sample and no remote library rows.
The foreground test host keeps the screen awake for up to 15 minutes per launch. It leaves
the reader's Keep Screen On preference and system Auto-Lock settings unchanged. Build both
test bundles before starting. If a rebuild is needed after XCTest exits, bring the installed
Debug test host back to the foreground while compiling with
`xcrun devicectl device process launch --device "$UDID" --environment-variables '{"HOSHI_DEVICE_ACCEPTANCE":"1"}' com.ristache.seiun`.
Only use this on the selected test device with the Debug host installed. The hold ends
when the app exits and cannot unlock an already locked iPad.
Each launch creates a new temporary library and a new recording ID. A failed or interrupted run
may leave that test backup in development iCloud. Do not remove an existing personal recording.
The automated player is muted. Verify audible playback separately. Use TestFlight on two devices
to check production iCloud and cross-device restore.

For a simulator smoke check, use `HoshiReaderUITests/DeviceIsolationUITests` with the bundled
recording. The optional `ExternalWebsiteUITests` group opens a browser on a disposable simulator
when `TEST_RUNNER_HOSHI_TEST_EXTERNAL_LINKS=1` is set.

## Verify iCloud before distribution

[CloudKit Development](https://icloud.developer.apple.com/dashboard/database/teams/XR83Z84FJZ/containers/iCloud.com.ristache.seiun/environments/DEVELOPMENT/types) can infer the schema from writes with a development-signed app. Exercise both reading activity and a recording with a transcript. Saving audio alone omits optional transcript fields. A TestFlight build uses Production and cannot infer missing fields.

Compare the [validated schema](Seiun.ckdb) with the current container export before importing any changes. Import replaces the Development schema. Preserve the system `Users` definition and any newer types or permissions. Seiun reads its private databases by record ID and zone changes. The two app types need no public grants or field indexes. Check the deployment diff, including security roles, before deploying. For the first deployment the preview should add only `ReadingStatisticsDay` and `PodcastRecording`.

Deployment copies definitions. The app creates each private zone on first use. File transfers for books and video use the separate Book Sync server.

## Large library checks

Book Sync uses the existing ZIP format for book archives up to 900 MiB. Larger ZIPs use 32 MiB
objects under `book-parts/v1/` and a versioned `payload.parts.v1` or `epub.parts.v1` manifest.
Clients without that support, including older iOS and Android builds, skip the split archive.
Legacy copying tools must preserve the versioned manifest and its parts. A replacement that
crosses the storage threshold requires a distinct import. Interrupted uploads can leave
unreferenced parts on the server. [Video uploads](IOS_VIDEO.md) have their own namespace.

For the large local tests, run the gate with `TEST_RUNNER_HOSHI_LARGE_BOOK_TEST=1` and
`TEST_RUNNER_HOSHI_LARGE_VIDEO_TEST=1`. The local test server keeps its objects in memory.
Allow several GiB of free memory and disk space. Normal runs exercise smaller fixtures.

## Version and credentials

Both Xcode configurations inherit the app’s marketing version and build number from [Version.xcconfig](../Version.xcconfig). Before the first upload from this checkout, check the latest build number for this version in App Store Connect.

| Command | Result |
| --- | --- |
| `./ship.sh --build-only` | Runs the gate, archives the current build and exports a signed IPA locally. |
| `./ship.sh` | Archives the next build, checks its bundle ID and version, exports it and uploads it. The script records the build number in `Version.xcconfig` after upload succeeds. Commit the updated file. |
| `./ship.sh --validate` | Also runs Apple’s validation before uploading. |
| `./ship.sh --no-bump` | Uploads the build number already in `Version.xcconfig`. Use a number still available in App Store Connect. |

Find the archive in `build/testflight/Seiun.xcarchive` and the signed IPA in `build/testflight/export/`. After Apple processes the upload, add the build to the intended TestFlight group. See [Apple’s upload guide](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/).
