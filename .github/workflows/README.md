# GitHub Actions

## check.yml

Runs on every push to `master` and every pull request into it (and by hand
from the Actions tab): `flutter pub get`, `flutter analyze` on Linux, and
`flutter test` on Linux, Windows and macOS (some tests only run on Windows or
macOS). No secrets needed.

## release.yml

Builds the release files and puts them on a **draft** GitHub release:

| File | Built on | How |
| --- | --- | --- |
| `IRNet_windows_setup_<version>.exe` | windows-latest | `build_windows.ps1` (Inno Setup is installed with choco if the runner lacks it) |
| `IRNet_linux_setup_<version>.deb` | ubuntu-22.04 | `build_linux.sh` (built on the oldest Ubuntu it should run on) |
| `IRNet_android_<version>.apk` | ubuntu-latest | `flutter build apk --release` |
| `IRNet_macos_<version>.dmg` | macos-latest | `flutter build macos --release` + `hdiutil`, ad-hoc signed |

The Xray core is fetched by `dart run tool/fetch_xray.dart <platform>` (the
build scripts do it on Windows and Linux).

### Making a release

1. Set `version:` in `pubspec.yaml` and move the "Unreleased" notes in
   `CHANGELOG.md` under a `# <version>` heading.
2. Push a tag with that version: `git tag 2.5.0 && git push origin 2.5.0`
   (`v2.5.0` works too). A tag that doesn't match `pubspec.yaml` stops the run.
3. When all four builds pass, a draft release for the tag is made with the
   files and the notes from that version's section of `CHANGELOG.md`.
4. Check the draft on the Releases page and publish it. Drafts are not seen
   by the app's update check.

To build without a release, run "Release" from the Actions tab with the tag
left empty; the files are on the run's page. Give a tag there to make the
draft too (the tag is created at the run's commit when you publish).

If a release for the tag already exists, the run adds the files to it
instead of making a new one.

### Secrets

All optional. Add them under Settings > Secrets and variables > Actions.

| Secret | What it is | Without it |
| --- | --- | --- |
| `ANDROID_KEYSTORE_BASE64` | The release keystore (`.jks`), base64: `base64 -w0 upload-keystore.jks` | The APK is signed with a throwaway debug key, can't update an installed IRNet, and is **not** attached to the release (it stays on the run's page as `..._debug-signed.apk`, and the job summary says so) |
| `ANDROID_KEYSTORE_PASSWORD` | `storePassword` from your `android/key.properties` | as above |
| `ANDROID_KEY_ALIAS` | `keyAlias` | as above |
| `ANDROID_KEY_PASSWORD` | `keyPassword` | as above |
| `GOOGLE_SERVICES_JSON` | The whole `android/app/google-services.json` from the Firebase console | Firebase (Analytics + Crashlytics) is off in the APK |
| `SENTRY_AUTH_TOKEN` | A Sentry auth token for org `buildtoapp` (the `auth_token` in your local `sentry.properties`) | Debug symbols aren't uploaded, so native crashes in Sentry have no symbols. Reports still arrive |

The four Android secrets are written to `android/key.properties` and
`android/app/release.jks` only for the build, the way
`android/app/build.gradle.kts` reads them locally, and deleted after it.

Not covered: iOS (needs an Apple account and a real bundle id), a Developer
ID signed and notarized macOS app, and code-signing the Windows installer.
