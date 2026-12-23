# PassRat

A password manager for one person, on one Mac, that Claude can use without seeing a password.

- You type passwords into a secret entry box. Claude can open the box, but not read it.
- Claude can ask to fill a login. You approve each fill with Touch ID or your Mac password.
- It fills Claude's built-in browser and Google Chrome.

## Install

Do this on each Mac where Claude runs a browser for you. It builds the app on that Mac, puts it in `~/Applications` and connects it to Claude Code.

```bash
./install.sh
```

If it says Swift is missing, run `xcode-select --install` first. If it says it "couldn't determine the current working directory", move the `passrat` folder out of Downloads into your home folder and run it from there.

To update, replace the `passrat` folder with the new one and run `./install.sh` again. Your logins are kept in `~/Library/Application Support/PassRat`, which the installer does not touch. macOS may ask you to allow page filling again: in System Settings, under Accessibility, remove PassRat with the minus button, then choose **Allow Page Filling…** once more.

Then:

1. Click the key icon in the menu bar and choose **Allow Page Filling…**. Turn on PassRat under Accessibility in System Settings.
2. Start a new Claude Code session, so it picks up the connection.
3. Ask Claude to "add a login for example.com". The entry box opens. Start with an account that doesn't matter.
4. Ask Claude to sign in there. Read the site name in the Touch ID prompt before you approve.

Touch ID appears on the Mac where the browser runs, so you need to be at that Mac.

## Chrome extension

It uses the same vault as the app and Claude, on the Mac it runs on.

1. Run `./install.sh`. It puts the extension in `~/Applications/PassRat Chrome Extension`.
2. In Chrome, open `chrome://extensions`, turn on **Developer mode**, click **Load unpacked** and pick that folder.
3. Open a login page you saved a login for. Click the key in the login box, then approve with Touch ID.

To add a login, click the PassRat icon in Chrome's toolbar and choose **Add a login for this site…**. Do these steps on each Mac and in each Chrome profile. After an update, click the reload arrow on the PassRat card in `chrome://extensions`.

The extension only learns which sites and usernames you saved for the page you're on. The app puts the password in the page itself, so the extension never has it. It doesn't fill sign-up forms, change-password forms or logins framed inside another site. It doesn't submit the form.

## Two Macs

Both Macs can share one vault. It syncs through a folder both can see: iCloud Drive if you have it, or any synced folder you choose. Update PassRat on both Macs first and save a backup on each.

1. On the first Mac, choose **Share Between Macs…** from the PassRat menu and click **Start Sharing**. It shows a code.
2. On the second Mac, choose **Share Between Macs…**, type the code, click **Join…** and approve with Touch ID.
3. Back on the first Mac, a window asks about the second one. Click **Approve…**.

iCloud can take a few minutes. The first sync joins both vaults and keeps every login. If the two Macs hold different passwords for the same login, both are kept and **Logins…** lets you choose.

- Changes sync while PassRat runs. Without internet, each Mac keeps working and catches up later.
- The folder holds encrypted files only. Sites, usernames and passwords can't be read there. The code opens the list of sites and usernames, so keep it private; opening a password also takes an approved Mac and Touch ID.
- If you lose a Mac, choose **Stop Sharing…** on the other, start again with a new code, and change your passwords. The lost Mac keeps the passwords it had, behind its own Touch ID or password.
- Sync is not a backup: a deleted login is deleted on both. Use **Save Backup…** too.

## How it protects a password

- Each password is encrypted with HPKE (Apple CryptoKit) to a key inside the Mac's Secure Enclave. The chip refuses to open one without your approval. In a shared vault it is encrypted once for each approved Mac, and no Mac's key ever leaves it.
- The site and username are part of the encryption. If someone edits the vault file to point a login at another site, the password no longer opens.
- A fill needs the exact site address. Subdomains, look-alikes, plain http, and logins framed inside another site are refused. The address is checked again after you approve.
- Claude's connection has three tools: list logins, open the entry box, and ask for a fill. None returns a password.

## What it can't protect against

- **A filled password can be read on that page.** Until the form is sent, the site's own scripts can read it, and so can Claude if it runs a script there. Claude's page reader hides password boxes, and PassRat tells Claude not to look, but that is a rule and not a lock.
- **Other software running as you.** Anything on this Mac that can run commands as you, Claude Code included, could swap the app or show its own approval prompt. Only approve a prompt you expected.
- **Your email, bank and main accounts.** Keep those in an established password manager. This tool has had no outside security review.
- It has no two-factor codes and no way to show a saved password.

## Tests

```bash
swift test
```

The extension test uses made-up logins and a stand-in for the app. It needs Playwright and Chrome for Testing:

```bash
BROWSER="/path/to/Google Chrome for Testing" PLAYWRIGHT=/path/to/playwright-core node Tests/extension/run.js
```

The page-filling test needs an Electron binary, which uses the same browser engine as Claude's app:

```bash
ELECTRON=/path/to/Electron.app/Contents/MacOS/Electron Tests/electron/run.sh
```
