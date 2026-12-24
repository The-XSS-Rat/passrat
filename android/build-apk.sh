#!/bin/bash
# Makes the signed installer: dist/PassRat-Android.apk. Raise versionCode and versionName in app/build.gradle.kts first.
# The signing key is made once and has to stay the same: Android refuses an update that is signed with another one.
# It is in ~/Library/Application Support/PassRat Release, and its password is in the Mac's Keychain as "PassRat Android signing".
set -euo pipefail
cd "$(dirname "$0")"
folder="$HOME/Library/Application Support/PassRat Release"; key="$folder/android-signing.p12"; item="PassRat Android signing"
if [ "${1:-}" = --make-key ]; then
    [ -e "$key" ] && { echo "There is a key already."; exit 1; }
    PASS=$(openssl rand -hex 32); export PASS
    security add-generic-password -a passrat -s "$item" -w "$PASS"
    mkdir -p "$folder"
    (umask 077; keytool -genkeypair -keystore "$key" -storetype pkcs12 -alias passrat -keyalg RSA -keysize 4096 -validity 20000 -dname "CN=PassRat" -storepass:env PASS)
    echo "Made the signing key."
    exit
fi
[ -e "$key" ] || { echo "The signing key isn't on this Mac. Don't make a new one if the app is on a phone already."; exit 1; }
PASSRAT_ANDROID_KEYSTORE="$key" PASSRAT_ANDROID_PASSWORD="$(security find-generic-password -a passrat -s "$item" -w)"
export PASSRAT_ANDROID_KEYSTORE PASSRAT_ANDROID_PASSWORD
# No daemon, because it would keep the password in memory.
./gradlew --no-daemon :core:test :app:assembleRelease
mkdir -p dist
cp "$HOME/Library/Caches/PassRat Android build/app/outputs/apk/release/app-release.apk" dist/PassRat-Android.apk
shasum -a 256 dist/PassRat-Android.apk
