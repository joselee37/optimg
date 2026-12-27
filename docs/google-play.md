# Google Play

The Android app is `today.superb.optimg`. The texts and pictures of its page on Google Play are in
`apps/mobile/fastlane/listing/android/`, and its privacy policy is [PRIVACY.md](../PRIVACY.md). Change them here first, then in
Play Console.

## Build a version

Commit first: the version code comes from the number of commits, and Google Play accepts each code only once. The upload key is
read from `KEYSTORE_PATH`, `KEYSTORE_PASSWORD`, `KEY_ALIAS` and `KEY_PASSWORD`. Without `KEYSTORE_PATH`, Gradle doesn't build an
app bundle. An APK gets the debug key, so that everyone can build and install the app.

```sh
cd apps/mobile
(
  set -a
  . ~/secrets/optimg/release.env
  mise exec -- flutter build appbundle --release --build-number "$(($(git rev-list --count HEAD) * 10 + 2))"
)
keytool -printcert -jarfile build/app/outputs/bundle/release/app-release.aab
```

The last command must show the SHA-256 of the upload key:
`4B:C7:36:52:F8:0C:70:C6:52:29:47:F6:CC:27:27:61:02:5F:B2:81:64:F7:C7:0E:91:4D:6D:ED:39:41:C4:8D`.
