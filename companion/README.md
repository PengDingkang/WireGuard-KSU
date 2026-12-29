# Optional status companion

The app shows the tunnel status as a notification. It is part of the module ZIP,
but it is only installed by `wgksu notification enable`, which is off by default.
`wgksu notification disable` and uninstalling the module remove it again. wgksu
only accepts requests from the exact APK it installed.

## Building

`build-apk.sh` uses the Android SDK selected by `ANDROID_SDK_DIR`,
`ANDROID_SDK_ROOT`, or `ANDROID_HOME` (in that order), and chooses the newest
installed platform and build-tools. `ANDROID_JAR` and `ANDROID_BUILD_TOOLS`
override those paths; CI uses them to pin API 35 and build-tools 35.0.0. To
package the module without an Android SDK, set `WGKSU_SKIP_COMPANION=1`; that ZIP
has no notifications.

The generated APK is not tracked. Updates need the same private signing key every
time, so a build without one fails. `ALLOW_TEST_APK_SIGNING=1` uses a temporary
key instead; pull request builds do this, and their ZIPs must not be published.
Configure these repository Actions secrets for releases:

* `APKSIGNER_KEYSTORE_BASE64`: base64 of the release JKS/PKCS12 keystore.
* `APKSIGNER_KEYSTORE_PASSWORD`: the keystore and key password.

The signing key alias must be `wgksu`. Keep a secure backup of the key; losing
it prevents in-place updates. The release workflow fails early if these secrets
are missing. Do not add the keystore, password, or generated APK to Git.

The package ID is `io.github.pengdingkang.wgstatus`.
