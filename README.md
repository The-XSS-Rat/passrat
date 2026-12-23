# PassRat

A password and secrets manager for your own Macs, that Claude can use without seeing a password or key.

- You type passwords into a secret entry box. Claude can open the box, but not read it.
- Claude can ask to fill a login. You approve each fill with Touch ID or your Mac password.
- It fills Claude's built-in browser and Google Chrome.
- Projects keep API keys and other secrets, apart for each environment. Agents use them in commands you approve.
- The vault can stay on this Mac, be shared through iCloud Drive, or live in your own Cloudflare R2 bucket.

## Install or update

1. If PassRat is running, choose **Quit PassRat** from its key icon in the menu bar.
2. Double-click `PassRat.zip` and drag PassRat into your Applications folder. Choose **Replace** if Finder asks.
3. Open PassRat from Applications. The app isn't checked by Apple (that needs a paid developer account), so macOS blocks it the first time. Click **Done**, open System Settings > Privacy & Security, scroll down and click **Open Anyway**.

PassRat then connects itself to Claude Code and prepares the Chrome extension. Its setup window shows what still needs a click, such as **Allow…** for page filling. An older copy in the Applications folder inside your home folder goes to the Trash. Saved logins stay.

If an earlier install left files locked, PassRat lists them and offers to unlock them with your Mac password.

Start a new Claude Code session, so it picks up the connection. Then ask Claude to "add a login for example.com" and try a sign-in with an account that doesn't matter. Touch ID appears on the Mac where the browser runs.

## Automatic updates

From version 0.5.0 on, PassRat updates itself. A new version goes in the PassRat folder in iCloud Drive as `PassRat Update.zip`. Each Mac where PassRat runs finds it, installs it and opens again, once PassRat isn't in use and nothing is waiting for approval. Saved logins and sharing stay. The old version goes to the Trash.

- Only a newer version signed with the release key is installed. That key is in the security chip of the Mac where PassRat is built, and each signature needs Touch ID or the Mac password there. Any other `PassRat….zip` in the folder is refused with a message.
- An update must also carry the same Apple certificate, so macOS should keep the page-filling permission. That certificate runs out on 5 December 2027.
- macOS shouldn't show **Open Anyway** for these updates, because PassRat checks and installs them itself.
- Chrome uses the new extension after a restart.
- If the Mac with the release key is lost, one install by hand with a new key is needed.

## Chrome extension

It uses the same vault as the app and Claude, on the Mac it runs on.

1. In PassRat, choose **Setup…** and click **Show Folder** next to Chrome extension.
2. In Chrome, open `chrome://extensions`, turn on **Developer mode** and drag the folder onto that page.
3. Open a login page you saved a login for. Click the key in the login box, then approve with Touch ID.

To add a login, click the PassRat icon in Chrome's toolbar and choose **Add a login for this site…**. Do these steps on each Mac and in each Chrome profile. After an update, restart Chrome.

The extension only learns which sites and usernames you saved for the page you're on. The app puts the password in the page itself, so the extension never has it. It doesn't fill sign-up forms, change-password forms or logins framed inside another site. It doesn't submit the form.

## Two Macs

Both Macs can share one vault through iCloud Drive.

1. Choose **Share With My Macs** from the PassRat menu on each Mac.
2. Both show the same number. Approve with Touch ID on each.

The first sync joins both vaults and keeps every login. If the two Macs hold different passwords for the same login, both are kept and PassRat lets you choose.

- iCloud Drive is private to your Apple Account, so only your own Macs can find each other there. You can also choose another synced folder.
- If the numbers differ, don't approve: something between the Macs swapped a key.
- The folder never holds a password, a login or a private key that can be read. While the Macs look for each other it shows their names and public keys. After that it holds one encrypted file in each direction, locked with keys from both Macs' security chips.
- Changes sync while PassRat runs. Without internet, each Mac keeps working and catches up later.
- If you lose a Mac, choose **Stop Sharing…** or move the other to **This Mac only**, and change your passwords and keys. With R2, also delete that Mac's token in Cloudflare. The lost Mac keeps the passwords it had, behind its own Touch ID or password.
- Sync is not a backup: a deleted login is deleted on both. Use **Save Backup…** too.

## Projects and secrets

Open PassRat from its menu and choose **Projects**. Each project has environments, such as dev, staging and prod, and each environment has its own secrets. **Copy…** and **Show…** need Touch ID. A copied value is cleared after 45 seconds, but until then every program on the Mac can read it, including commands Claude runs.

## Agents

Under **Agents** you choose which projects and environments an agent may use. Giving access needs Touch ID, and taking it away works at once. Claude's normal connection is there already, without access to any project. **Add Agent…** makes a separate connection with its own access. These choices are kept per Mac.

An agent sees the names of secrets, never values. To use them it asks PassRat to run a command, and you see the exact command, folder and secret names first:

- **Allow Once** runs it after Touch ID.
- **Allow for 1 Hour** lets that agent repeat exactly the same command. It ends when the Mac locks or sleeps, when you click **Stop**, or when the secret or access changes.

PassRat runs the command itself, with the secrets as environment variables, and takes the values out of the output, also in base64, hex, JSON and web address form. **This stops accidents, not a harmful command.** A command you allow can save a value, change its shape or send it somewhere, and a script file can change after you allowed it. Other programs you run can read the environment of a running command. So read the command, and give agents keys with few rights.

## Import from Keysquid

Under **Import**, choose the files or drop them on the page. PassRat shows the names first and saves only when you click **Import**.

- Projects: `keysquid export --project NAME --env dev --format dotenv > NAME.dev.env`, one file for each project and environment. JSON, YAML and shell files work too.
- Passwords: Keysquid's CSV export. Its columns aren't documented, so PassRat looks for usual names, such as url, username and password, and says which columns it found when they don't match. Notes and two-factor codes aren't imported.

The files hold everything in plain text. PassRat offers to delete them after the import.

## R2

Under **Storage**, choose **Move to R2…**. The window has the steps for making the bucket and a key that works for that bucket only. Type the key there and never in a chat. It goes in this Mac's Keychain.

- Everything is encrypted before it is sent, names and site addresses too. Cloudflare can see how many files there are, their sizes, when they change, and random ids. While Macs look for each other, it also sees their public keys.
- Choose everything or only some projects. PassRat saves a copy of the vault first and switches only after it read everything back. Your old copy stays unless you choose to delete it.
- With two Macs, do it on both. Until both have moved, changes keep going both ways.
- **Move Out of R2…** goes back to iCloud Drive or to this Mac only.
- Every Mac keeps a full copy, so PassRat works without internet. A Mac without the other's approval can't read anything in the bucket.
- The bucket is not a backup. If you lose all your Macs, only a file from **Save Backup…** can bring the vault back.

## How it protects a password

- Each password is encrypted with HPKE (Apple CryptoKit) to a key inside the Mac's Secure Enclave. The chip refuses to open one without your approval. In a shared vault it is encrypted once for each approved Mac, and no Mac's key ever leaves it.
- The site and username are part of the encryption. If someone edits the vault file to point a login at another site, the password no longer opens.
- A fill needs the exact site address. Subdomains, look-alikes, plain http, and logins framed inside another site are refused. The address is checked again after you approve.
- No tool of Claude's connection returns a password or a secret's value.

## What it can't protect against

- **A filled password can be read on that page.** Until the form is sent, the site's own scripts can read it, and so can Claude if it runs a script there. Claude's page reader hides password boxes, and PassRat tells Claude not to look, but that is a rule and not a lock.
- **Other software running as you.** Anything on this Mac that can run commands as you, Claude Code included, could swap the app or show its own approval prompt. Only approve a prompt you expected.
- **Your email, bank and main accounts.** Keep those in an established password manager. This tool has had no outside security review.
- It has no two-factor codes, and it can't replace a key at the service it belongs to.

## Build

`./build-app.sh` makes `dist/PassRat.zip`. It needs Xcode and a signing certificate.

`./build-app.sh --release` also signs it, which asks for Touch ID, and puts it in iCloud Drive for every Mac. Raise `VERSION` and `BUILD` first, and the version in `extension/manifest.json` and `Sources/PassRat/MCP.swift`.

## Tests

```bash
swift test
```

The R2 test uses a stand-in on this Mac that checks signatures. It needs `python3` with `botocore`, and is skipped without it. `PASSRAT_PICTURES=folder swift test --filter testPagesDraw` saves a picture of each page.

The extension test uses made-up logins and a stand-in for the app. It needs Playwright and Chrome for Testing:

```bash
BROWSER="/path/to/Google Chrome for Testing" PLAYWRIGHT=/path/to/playwright-core node Tests/extension/run.js
```

The page-filling test needs an Electron binary, which uses the same browser engine as Claude's app:

```bash
ELECTRON=/path/to/Electron.app/Contents/MacOS/Electron Tests/electron/run.sh
```
