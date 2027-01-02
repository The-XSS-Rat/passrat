# PassRat for Android

Version 0.2.0, for Android 12 and newer. The phone joins with a serial key made on the Mac and gets only the logins, sign-in codes and projects you choose. It copies or shows them after a fingerprint, face or the phone's PIN. It can't add, change or delete anything, and doesn't show files. The same rules as the iPhone app.

## Mailbox

The **Mailbox** tab shows the mails of the Mac's sign-up inbox, newest first: sender, recipient, date, subject, text, the addresses of links and the names of attachments. It is all plain text. No link can be tapped, nothing is loaded from a mail, and attachments don't come along.

- New mails arrive while PassRat is open, also when the Mac is off. The newest come first. The phone keeps the newest 100, encrypted. A mail whose encrypted copy is over 300,000 bytes is left out. A mail deleted on the Mac, or older than 30 days, goes from the phone at the next sync.
- While the inbox is on, every phone you approved gets the mails that arrive from then on. On the Mac you turn it off for one phone under **Devices** > **Edit** > **Sign-up inbox**. It then gets no new mails, and the ones it has go at the next sync.
- Whoever can read this inbox can reset the accounts registered with it. Opening PassRat takes a fingerprint, face or PIN; reading a mail asks nothing more.

## Install

1. Open `PassRat-Android.apk` on the phone. Android asks once to allow installing from the browser or file app you opened it with.
2. In PassRat on the Mac, open **Devices** and click **New Serial Key…**. Choose what the phone may use.
3. In PassRat on the phone, tap **Scan QR Code**, or paste the serial key and tap **Join**. Click **Allow…** on the Mac when both show the same number.

A new version is installed over the old one, and what was on the phone stays. The app doesn't update itself.

- It fetches changes while the app is open. PassRat on the Mac has to be open to send them.
- If you lose the phone, remove it under **Devices** on the Mac. It deletes everything the next time PassRat opens there with internet. Change the passwords that were on it too.
- Turning off the phone's screen lock ends its key for good. Erase PassRat there and join again.
- From 2027 Google wants apps from outside its store to come from a registered developer. Without that, a phone needs a one-time "advanced flow" in its settings, or an install with a cable. A free limited distribution account covers up to 50 devices.

## How it is made

- `core/` has the joining, syncing and opening, without anything of Android in it. It follows `Member.swift`, `Pairing.swift` and `SHARED-FORMAT-REPLY.md`; change them together.
- `app/` has the screens and the keys. Values are sealed to a P-256 key in the phone's security chip, which the chip refuses to use unless the person approved in the last 10 seconds. What is shared is in one file, encrypted with another key from the chip. The mails are in a folder, one file each, as they were fetched: encrypted for the chip's sync key, which needs no approval. Next to them is a list of the names that aren't fetched again. The file and the folder are left out of backups.
- The clipboard is emptied after 45 seconds by a short foreground service, because Android pauses an app soon after another one is opened. It also empties what was copied after that, since an app can't look at the clipboard from the background.

## Build

Needs JDK 21 and the Android SDK with `platforms/android-37.2` and `build-tools/37.0.0`. Put `sdk.dir=…` in `local.properties`.

    JAVA_HOME=… ./build-apk.sh

That runs the tests and makes `dist/PassRat-Android.apk`. Raise `versionCode` and `versionName` in `app/build.gradle.kts` first.

The signing key is `~/Library/Application Support/PassRat Release/android-signing.p12`, with its password in the Mac's Keychain as "PassRat Android signing". Android refuses an update that is signed with another key, so keep both.

## Test

`./gradlew :core:test` uses the Mac's own made-up examples in `Tests/PassRatCoreTests` and `../passrat-windows/vectors`.

For the whole app, start `node Tests/phone/worker.mjs` and play the Mac with `PhoneTests` (see the file). Then, on an emulator with a screen lock:

    ./gradlew :app:assembleCheck
    adb reverse tcp:<port> tcp:<port>
    adb shell setprop debug.passrat.worker http://127.0.0.1:<port>

The `check` build is the release with those two things changed: it accepts that address, and it allows screenshots. Never hand it out. `./gradlew :app:connectedDebugAndroidTest` checks that the key refuses without approval; it makes new keys, so never run it on a phone that is in use.
