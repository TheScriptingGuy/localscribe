#!/bin/sh
# Patches the android/ project that `flutter create` generated (run it after
# `flutter create`; it cd's to the repo root itself). Shared by the GitHub
# Actions build and the F-Droid recipe so both produce the same APK.
#
#  - jniLibs.useLegacyPackaging: compress the native libraries in the APK.
#    AGP's default for minSdk >= 23 is to store them uncompressed (and page
#    aligned) so they can be mmapped straight from the APK, which makes the
#    APK about twice as big (libonnxruntime.so alone is 22 MB). Legacy
#    packaging compresses them and the installer extracts them instead. AGP
#    then also writes android:extractNativeLibs="true" into the merged
#    manifest, so ci/AndroidManifest.xml does not need to set it.
#  - dependenciesInfo: leave the DEPENDENCY_INFO_BLOCK (an encrypted list of
#    the app's dependencies, readable only by Google) out of the APK signing
#    block. IzzyOnDroid and F-Droid flag it, and it serves nobody here.
set -eu
cd "$(dirname "$0")/.."

if [ -f android/app/build.gradle.kts ]; then
  GRADLE=android/app/build.gradle.kts
elif [ -f android/app/build.gradle ]; then
  GRADLE=android/app/build.gradle
else
  echo "patch_android.sh: no android/app/build.gradle(.kts); run flutter create first" >&2
  exit 1
fi

MARK='// localscribe: patch_android.sh'
# Valid in both the Kotlin and the Groovy DSL.
BLOCK='android {
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }
    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }
}'

if grep -qF "$MARK" "$GRADLE"; then
  echo "patch_android.sh: $GRADLE already patched"
  exit 0
fi

printf '\n%s\n%s\n' "$MARK" "$BLOCK" >> "$GRADLE"
echo "patch_android.sh: patched $GRADLE"
