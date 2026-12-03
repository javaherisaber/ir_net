# FlutterFire, Android only, for IRNet

The Dart (`lib/`) and Android (`android/`) parts of these FlutterFire plugins
(BSD-3-Clause, see each `LICENSE`), copied unchanged:

| Package | Version |
| --- | --- |
| [firebase_core](https://pub.dev/packages/firebase_core/versions/5.1.0) | 5.1.0 |
| [firebase_analytics](https://pub.dev/packages/firebase_analytics/versions/13.0.1) | 13.0.1 |
| [firebase_crashlytics](https://pub.dev/packages/firebase_crashlytics/versions/6.0.1) | 6.0.1 |

The iOS, macOS, Windows and web parts, examples, tests and the Gradle wrapper
are left out. Each `pubspec.yaml` lists only the Android platform, and
`firebase_analytics_web` is dropped. `firebase_core_web` stays a dependency of
`firebase_core`: `_flutterfire_internals` imports it when compiling for the
web. On web it only registers a Dart object; Firebase's JS is injected by
`Firebase.initializeApp`, which never runs there.

## Why

IRNet uses Firebase on Android only (`lib/utils/firebase.dart`). Flutter
builds every plugin into every platform it declares, used or not, and the
pub.dev packages would have:

- made Windows' CMake download the ~700 MB Firebase C++ SDK from
  dl.google.com on every clean build, failing the build when that download
  fails;
- raised iOS's minimum version from 13 to 15;
- shipped unused Firebase frameworks in the macOS and iOS apps.

With these copies, the Windows, Linux, macOS, iOS and web builds are the same
as without Firebase.

## Wiring

- `pubspec.yaml` depends on the three by `path:`, and `dependency_overrides`
  points `firebase_core` here too, since the plugins' platform interfaces and
  `_flutterfire_internals` ask for it from pub.dev.
- `android/app/build.gradle.kts` applies the google-services and Crashlytics
  Gradle plugins only when `android/app/google-services.json` exists
  (git-ignored). Without it the app builds and Firebase stays off.
- `android/build.gradle.kts` builds the plugins against Firebase Android BoM
  **34.19.0** (FlutterFire's `rootProject.ext.FlutterFire.FirebaseSDKVersion`
  override), not the 35.1.0 in `firebase_core/android/gradle.properties`.
  BoM 35's libraries (play-services-measurement 24) carry Kotlin 2.4
  metadata, which IRNet's Kotlin Gradle plugin 2.1.0 can't read. Kotlin 2.3+
  would read it, but makes `kotlinOptions` an error and refuses
  sentry_flutter 9.8's Kotlin language version 1.8. Drop the override once
  the project and its plugins are on Kotlin 2.3+.

## Updating

1. Bump the three versions in a scratch app (`flutter pub add ...`) so pub
   fetches them, keeping them compatible with each other.
2. Replace `lib/`, `android/` (without `android/gradle/wrapper` and
   `android/src/test`) and `LICENSE` here from `~/.pub-cache/hosted/pub.dev/`.
3. Update the versions and dependencies in each `pubspec.yaml` from the new
   upstream pubspec, keeping only the Android platform, and the table above.
4. Check the platform interfaces' versions in `pubspec.lock` moved with them.
5. `flutter build apk --release`, once without and once with a
   `google-services.json`, and `flutter test test/firebase_test.dart`.
