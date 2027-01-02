# PassRat

A password and secrets manager for your own Macs, that Claude can use without seeing a password or key.

- You type passwords into a secret entry box. Claude can open the box, but not read it. In a window you open yourself, the eye next to the box shows what you type until the window closes. A window that Claude opens has no eye and asks for the password twice.
- Claude can ask to fill a login. You approve each fill with Touch ID or your Mac password.
- A password can also be for something without a website, such as Wi-Fi. That one is only copied or shown, never filled.
- It fills Claude's built-in browser and Google Chrome. It also fills the one page that X mode, another app of the same maker, signs in to. X mode gets no other password.
- It makes the sign-in codes of an authenticator app. You bring the accounts over from Google Authenticator with its QR code.
- Projects keep API keys and other secrets, apart for each environment. Agents use them in commands you approve.
- A project's secrets can go to a GitHub repo, and PassRat can look which secrets your repos have that are missing here.
- Projects also hold files. One-time links send a secret or file to someone once.
- Someone else's PC can get only the projects or items you share with it.
- The vault can stay on this Mac, be shared through iCloud Drive, or live in your own Cloudflare R2 bucket.

## Install or update

1. If PassRat is running, choose **Quit PassRat** from its key icon in the menu bar.
2. Double-click `PassRat.zip` and drag PassRat into your Applications folder. Choose **Replace** if Finder asks.
3. Open PassRat from Applications. The app isn't checked by Apple (that needs a paid developer account), so macOS blocks it the first time. Click **Done**, open System Settings > Privacy & Security, scroll down and click **Open Anyway**.

PassRat then connects itself to Claude Code and prepares the Chrome extension. Its setup window shows what still needs a click, such as **Allow…** for page filling. An older copy in the Applications folder inside your home folder goes to the Trash. Saved logins stay.

If an earlier install left files locked, PassRat lists them and offers to unlock them with your Mac password.

Start a new Claude Code session, so it picks up the connection. Then ask Claude to "add a login for example.com" and try a sign-in with an account that doesn't matter. Touch ID appears on the Mac where the browser runs.

## Automatic updates

From version 0.5.0 on, PassRat updates itself. A new version goes in the PassRat folder in iCloud Drive as `PassRat Update.zip`. Each Mac where PassRat runs finds it, installs it and opens again, also while its window is open. The window then comes back on the same page. Saved logins and sharing stay. The old version goes to the Trash.

- It waits while you are in the middle of something: 30 seconds after a click or scroll in the window, 5 minutes after typing, and as long as a smaller window, a question to approve, an unfinished import or unsaved registration information is open. The PassRat menu then says **Update ready**.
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

One approval lasts 24 hours for what you do yourself: filling with the key in Chrome, **Copy…**, **Show…**, and adding things, also when Claude found the secrets to import. Choose **Lock Now** from the PassRat menu to end it sooner. It also ends when PassRat restarts, such as for an update. Until then, anyone or anything that can use this Mac as you can fill and copy your passwords, and so can Claude if you let it control Chrome or PassRat. PassRat still asks each time for a fill that Claude asks for itself, commands of agents, passkeys, access, devices, one-time links, files and backups.

To add a login, click the PassRat icon in Chrome's toolbar and choose **Add a login for this site…**. In PassRat itself, **Add Login…** also takes both in one line, such as `me@example.com github.com`. A site name without a dot is saved as a name, which is never filled on a page. Do these steps on each Mac and in each Chrome profile. After an update, restart Chrome.

The extension only learns which sites and usernames you saved for the page you're on. The app puts the password in the page itself, so the extension never has it. A sign-in code does pass through the extension, see [Sign-in codes](#sign-in-codes). It doesn't fill anything framed inside another site, and it doesn't submit the form.

### New passwords and sign-up forms

Right-click a box on a page and choose **PassRat**:

- **Generate password and assign to…** gives a login you already have a new password, and fills that in. The password it had stays under **Logins** as "Old password", with the site's name, until you do this again. If the site doesn't take the new one, you still have the old one there.
- **Generate password and make a new username…** saves a new login for this site and fills in both. Type a username, or click **Make One** for a made-up one.
- **Fill in registration information…** fills in a sign-up form with your details. If the form has a password box, it also makes a password and saves the account.

On a sign-up form that PassRat recognises, the key in the box does the last one too.

Type your details once under **Registration Information…** in the PassRat menu. They are locked until you unlock them with Touch ID, and lock again after an hour, with **Lock Now**, and when the Mac locks or sleeps.

- PassRat's own window shows the site and exactly what the page gets first. Untick what you don't want to give. The extension gets only what is ticked, only for that page, and only for boxes you can see.
- A generated password goes from the app straight into the page. It fills a second box to repeat the password too, but not the one for the current password.
- PassRat saves a new password before it fills it in, so it can't get lost. If you don't finish signing up, delete the login.
- Your details are encrypted like your passwords. They sync to your Macs that have the whole vault and are part of a backup. A device with a serial key doesn't get them, and no tool of Claude's connection can ask for them.
- After an update from an older version, restart Chrome and reload the page, or the menu does nothing there.

### Passkeys

When a site in Chrome offers to make a passkey, PassRat asks if you want to save it there. At sign-in it shows the passkeys that fit, in a window or behind the key in the login box. Each use needs Touch ID, because the site is told that you were there. **Another Way** leaves it to Chrome, with iCloud Keychain, your phone or a security key.

- Your passkeys are listed under **Logins**. They sync to your Macs that have the whole vault and are part of a backup. A device with a serial key doesn't get them.
- The private key never leaves PassRat. Chrome only gets a signature for one sign-in.
- This works in Google Chrome. Safari, Claude's built-in browser and other apps need macOS itself to offer PassRat, and Apple only allows that with a paid developer account.
- Passkeys you already have in iCloud Keychain or Chrome can't be moved. Make a new one on the site.
- Keep another way to sign in, at least until you have used the passkey once.

## Sign-in codes

PassRat can make the six-digit codes of an authenticator app. Google Authenticator has no way for another app to sign in to it, also not with your Google account, so you bring the accounts over once with its own export:

1. In PassRat, choose **Sign-in codes** and click **Add From Authenticator…**, then **Use Camera**. macOS asks once if PassRat may use the camera.
2. In Google Authenticator on your phone, open the menu, choose **Transfer accounts**, then **Export accounts**, and pick the accounts.
3. Hold the QR code in front of the Mac's camera. With many accounts there is more than one code: PassRat says how many are left.
4. Click **Save…** and approve with Touch ID. Then try one code on its site.

In Chrome, click the PassRat icon in the toolbar and pick the account. After Touch ID it shows the code, with **Copy** and a button that fills it in on the page you're on. If Touch ID closes that window, open it again and pick the account once more. The one approval that lasts 24 hours counts here too.

### Without looking up a code

Click **Always fill in on…** under a code, once for each site, and approve with Touch ID. After that:

- When you fill in your password there with PassRat, the code goes in by itself and the form is sent. You only notice the page going by. This works once for each password, within three minutes.
- At any other moment the site asks for a code, such as to confirm a payment or when Chrome filled in the password, nothing happens by itself. Click the key in the box. That fills the code in, and you send it after you checked what it is for.
- It only works on that exact address. If a site asks for the code on another address than the password, link both.
- With more accounts for one site, the one with the username of your login goes in by itself. If that isn't clear, the key shows a list.
- **Sign-in codes** in PassRat shows the linked sites, each with **Stop**. They don't sync, so do this on each Mac.

It can't answer a code that a site sends by SMS or email, a question on your phone such as "Is this you?", or a security key. Nor can it fill in codes in other apps and browsers: copy those from PassRat. Where a site offers a [passkey](#passkeys), that is better still: it replaces the password and the code, with one Touch ID.

Linking a site makes signing in there as strong as your Mac and PassRat, and no longer needs your phone as well. Anyone or anything that can use this Mac as you within the 24 hours of an approval can sign in there, and so can Claude if you let it control Chrome. Don't link the accounts that can reset all others, such as your email.

On a phone or another device with a serial key, the codes are off until you turn on **All sign-in codes** for it, under **Devices**, **Edit…**. The iPhone and Android app then make the codes themselves, also without internet, after Face ID or a fingerprint each time. Accounts are added and deleted on the Mac.

**Copy Code…** and **Show Code…** give the code of that moment. You can also choose a picture of a QR code, scan the one a site shows when you turn on two-step sign-in, or type the key.

- It is a copy. Your authenticator app keeps working, and accounts you add there later don't appear here by themselves.
- If the camera can't read the code, export fewer accounts at a time. A screenshot works too, but anyone who has it can make your codes, so delete it everywhere afterwards.
- An account never replaces another one, also not with the same name. PassRat can't keep codes that count up instead of changing with the time, and says which ones it left out.
- The keys are encrypted like your passwords. They sync to your Macs that have the whole vault, once each has this version, and are part of a backup. No tool of Claude's connection can ask for them. Chrome gets one code at a time, in the extension's own window or for a site you linked, and never the key.
- Update PassRat on all your Macs before you share codes with a phone. A Mac with an older version leaves them out of what it sends.
- With the password and the code in one place, someone who can open PassRat has both. That goes for a phone too, once you share both with it. For your most important accounts, such as your email, you can leave the code on your phone only.
- A code isn't tied to a site like a password in PassRat is, until you link it. Look at the address before you paste one or fill it in. The button in Chrome names the site for that reason.

## Sign-up inbox

Agents can make accounts for you, for example in your own labs. The site then mails a code or a link. Under **Mailbox**, PassRat has an inbox for those mails that agents can read, so they can go on without you.

**Use it only for lab and test accounts.** Whoever can read this inbox can reset the password of every account registered with it. Never use it for GitHub, Cloudflare, Google, payment or other real accounts.

It needs the vault in [R2](#r2) and the `passrat` Worker, see [The Cloudflare Workers](#the-cloudflare-workers). To set it up:

1. In the Cloudflare dashboard, under **Compute** > **Email Service** > **Email Routing**, turn on Email Routing for hackxpert.com. In its **Settings**, turn on subaddressing, so `registers+shop1@hackxpert.com` works too.
2. In `worker/`, run `npm install` and `npx wrangler deploy`. This also makes the rule that sends `registers@hackxpert.com` to the Worker.
3. In PassRat, choose **Mailbox** and **Turn On…**, and approve with Touch ID. Until then the Worker refuses all mail.
4. In Google, forward `registers@thexssrat.com` to `registers@hackxpert.com`. If Google sends a mail to confirm that, it comes in under **Mailbox**.
5. Tick the projects whose agents may read the inbox. Ticking one needs Touch ID, and unticking it works at once.

- An agent with access to a ticked project, in any environment, can list and read all mails **without asking you**. Other agents are refused. **Activity** shows who read which mail, by its subject and never its text.
- A mail is written by a stranger, and can try to give an agent orders. PassRat marks it as someone else's words, with a mark that is new each time, and tells the agent to use only the code or link it was waiting for. That is a rule and not a lock.
- The Worker can read a mail for the moment in which it encrypts it for this Mac. The key that opens it is in this Mac's Keychain, and needs no Touch ID, because agents may always read. Other software running as you could read the inbox too.
- PassRat shows mails as plain text and loads nothing from them. Attachments aren't kept, only their names.
- Mails go after 30 days. Mail over 5 MB is refused, and so is all mail while 500 are waiting.
- One Mac turns it on. If you turn it on on a second one, new mails can only be read there, and by the devices of that one.
- Every device with a serial key can read all of it too, under **Mailbox**: your iPhone, another Mac, an Android phone or someone else's. They can't delete anything or let agents in. Each one gets its own encrypted copy that only its own key opens. On the Mac that has the inbox on, you can turn off **Sign-up inbox** for each device, under **Devices**, **Edit…**; it is on until you do. Other Macs don't show that switch. That deletes the copies for the device, and the mails disappear there the next time it syncs.
- A device gets the mails that come in after you added it or turned this on for it, not older ones. It keeps the newest 100. A mail you delete here disappears there too.
- At most 50 devices can read along. With more, **Mailbox** says how many are left out.
- A Mac that joined another one with a serial key shows the mails of that one. It can still turn on an inbox of its own when it has its own R2 and Worker, and then shows only that.
- **Turn Off…** deletes the key and every mail in the bucket, and unticks the projects. So turning it off on one Mac also switches it off for another Mac that turned it on later: that Mac still shows it as on, but gets no mail until you turn it off and on there. If the bucket can't be reached, the inbox is still off on this Mac, and PassRat tells you what is left in the bucket.

## Two Macs

Both Macs can share one vault through iCloud Drive. This also works when one of them has its vault in R2.

1. Choose **Share With My Macs** from the PassRat menu on each Mac.
2. Both show the same number. Approve with Touch ID on each.

The first sync joins both vaults and keeps every login. If the two Macs hold different passwords for the same login, both are kept and PassRat lets you choose.

- iCloud Drive is private to your Apple Account, so only your own Macs can find each other there. You can also choose another synced folder.
- If the numbers differ, don't approve: something between the Macs swapped a key.
- The folder never holds a password, a login or a private key that can be read. While the Macs look for each other it shows their names and public keys. After that it holds one encrypted file in each direction, locked with keys from both Macs' security chips.
- Changes sync while PassRat runs. Without internet, each Mac keeps working and catches up later.
- If you lose a Mac, choose **Remove…** next to it under **Storage**. It gets nothing new, and your other Macs drop it too. It keeps the passwords it had, behind its own Touch ID or password, so change those. With R2, also delete that Mac's token in Cloudflare.
- Sync is not a backup: a deleted login is deleted on both. Use **Save Backup…** too.

## iPhone

`ios/` has PassRat for iPhone, version 0.5.0. The phone joins with a serial key made on the Mac and gets only the logins, sign-in codes and projects you choose. It copies or shows them after Face ID. It doesn't show files.

Install it from Xcode on the Mac. A paid Apple developer account keeps it working for a year, a free Apple account for 7 days:

1. In Xcode, open **Settings > Accounts** and sign in with your Apple Account.
2. Connect the iPhone with a cable, unlock it and choose **Trust**.
3. Open `ios/PassRat.xcodeproj` and choose your iPhone at the top. Click PassRat in the list on the left, then **Signing & Capabilities**, and choose your team. "(Personal Team)" is the free account. An app ID belongs to one team, so with another account than ours also change the **Bundle Identifier** to one of your own.
4. Click **Run**. If the iPhone asks for it, turn on **Developer Mode** in Settings > Privacy & Security and restart it. If it doesn't trust the app yet, allow your account in Settings > General > VPN & Device Management.
5. In PassRat on the Mac, open **Devices** and click **New Serial Key…**. Choose what the iPhone may use.
6. In PassRat on the iPhone, tap **Scan QR Code** and point it at the code next to the serial key on the Mac. Or paste the serial key and tap **Join**. Click **Allow…** on the Mac when both show the same number.

- **Mailbox** shows the mails of the [sign-up inbox](#sign-up-inbox) as plain text, when the Mac has it on. New ones appear while PassRat is open; the phone gets no alert for them.
- The phone can add, edit and delete logins and secrets when you allow that for it on the Mac, under **Devices**, **Edit…**. It's off for every device until you turn it on. The Mac takes the changes while PassRat is open there; until then the phone shows them as waiting. A delete counts everywhere.
- New logins can be added when you shared all logins with the phone, and new secrets in projects you shared whole. Of a login or secret that you shared by itself, only the password or value can change. Projects, files, passkeys and sign-in codes are changed on the Mac.
- The Mac takes changes without asking you there; the phone asks for Face ID first. Before one replaces or deletes something, the Mac keeps an encrypted copy of the vault next to it, `vault-before-phone-….json`: the last 20, and all from the last 30 days.
- What you save on the phone isn't open to other people you share it with until you approve it on the Mac, under **Devices**, **Edit…**.
- If you change the same login on the phone and the Mac before they synced, both passwords stay, and you choose one.
- With a free account the app stops opening after 7 days. Connect the iPhone and click **Run** again. What was on it stays, so don't delete the app first. Going from a free to a paid account means a new app ID: the new app sits next to the old one and has to join with a new serial key. Delete the old app after that. AutoFill in Safari and other apps isn't allowed with a free account.
- It fetches changes while the app is open. PassRat on the Mac has to be open to send them.
- If you lose the iPhone, click **Remove…** next to it under **Devices** on the Mac. It gets nothing new, and deletes everything the next time PassRat opens there with internet. A phone that stays offline keeps what it has, behind Face ID or its passcode, so change those passwords too.
- The simulator can't make a key that asks for Face ID, so there the app asks for it, but the chip doesn't enforce it. On a real iPhone the chip does.

## Projects and secrets

Open PassRat from its menu and choose **Projects**. Each project has environments, such as dev, staging and prod, and each environment has its own secrets. **Copy…** and **Show…** need Touch ID. A copied value is cleared after 45 seconds, but until then every program on the Mac can read it, including commands Claude runs.

**From Logins…** copies saved logins into the project, as secrets. It is a copy: change it there too when the password changes. Agents and people who may use the project can use the copy.

A project's **Files** tab holds files up to 45 MB, encrypted like everything else. **Save As…** makes an open copy again after Touch ID. Agents can't use files.

### GitHub

Under **GitHub**, make a token with the link there, choose the repos it may use, and paste it in PassRat. It needs Secrets and Environments, read and write, and Actions, read. It stays in this Mac's Keychain. A token is for one owner, so repos of an organization need one made for that organization.

**To GitHub:** in a project, choose the environment and **Sync to GitHub…**. Choose a repo, and the whole repo or one of its environments. PassRat shows which secrets are new, changed here, or already on GitHub. Tick what to send and approve with Touch ID, each time.

- A secret that is on GitHub already is only replaced when you tick it, unless PassRat sent the one that is there. GitHub can't give the old value back.
- Each value is encrypted on this Mac for that repo or environment. Everyone who can change its workflows can use it.
- Nothing is deleted on GitHub. GitHub doesn't take names with dots or dashes, names that start with `GITHUB_`, or values over 48 KB.

**From GitHub:** **Check My Repos** goes through the repos and their environments and compares the names of their Actions secrets with yours. GitHub never gives the values, so PassRat can't copy those. Choose where the missing ones belong and click **Add Empty Entries**. They then show as empty in the project until you add the value.

- A name that is only in another project or environment is pointed out, but not ticked, because it can be another value.
- After the first time, PassRat checks once a day while it runs and tells you when there are new names. It adds nothing by itself. The message has numbers only.
- Empty entries sync to your Macs that have the whole vault. A device with a serial key doesn't get them, and they aren't in a backup. Agents see that they are empty.
- Secrets of a whole organization, Dependabot and Codespaces aren't included. Archived repos and repos you can't change are skipped.
- No tool of Claude's connection can start a sync or read the token.

## Agents

Under **Agents** you choose which projects and environments an agent may use. Giving access needs Touch ID, and taking it away works at once. Claude's normal connection is there already, without access to any project. **Add Agent…** makes a separate connection with its own access. These choices are kept per Mac.

Ask Claude, in a project of the Claude app, to link that project to a PassRat project. PassRat then shows a box where you choose the project and its environments. From then on Claude uses that one when it works there on this Mac. The link is a signpost and not a lock: Claude says itself which project it is in, and access holds for all Claude sessions on this Mac. Claude sessions in the cloud can't reach PassRat.

An agent sees the names of secrets, never values. To use them it asks PassRat to run a command, and you see the exact command, folder and secret names first:

- **Allow Once** runs it after Touch ID.
- **Allow for 1 Hour** lets that agent repeat exactly the same command. It ends when the Mac locks or sleeps, when you click **Stop**, or when the secret or access changes.

PassRat runs the command itself, with the secrets as environment variables, and takes the values out of the output, also in base64, hex, JSON and web address form. **This stops accidents, not a harmful command.** A command you allow can save a value, change its shape or send it somewhere, and a script file can change after you allowed it. Other programs you run can read the environment of a running command. So read the command, and give agents keys with few rights.

### Questions

An agent can ask you something with `ask_person`. The question comes up in the top right corner, above other windows, with a sound. Click an option or type an answer. **Later** puts it away, and **Show Question** in the PassRat menu brings it to the middle of the display you're on. **Don't Answer** closes it, and the agent is told not to take that as a yes. **Open Thread** goes to the thread in Claude, if the agent gave its address. PassRat only accepts addresses of chats, sessions and project threads on claude.ai, not other pages there.

- The agent runs `PassRat wait <id>` in the background. That ends when you answer, so the thread carries on by itself. `check_answer` and `withdraw_question` are there as well.
- With `notify_person` an agent tells you something without a question. You click **OK** when you've read it. The agent hears whether [your phone](#alerts-on-your-phone) was reached, so it knows if it needs another way.
- A question opens nothing in the vault and never asks for Touch ID. The answer goes to the agent as plain text, so never type a password there.
- On the Mac, only a click or key press made there counts. macOS marks events that a program makes, and PassRat refuses those, as well as presses through Accessibility. So you can't answer through screen sharing or VoiceOver: answer in Claude then.
- It works for agents on this Mac, not for Claude in the cloud. Claude's own permission prompts stay in Claude, and Claude may not count an answer from here as approval for a step it has blocked.
- Questions stay open for a day, at most ten at a time, also when PassRat restarts for an update. Answers are never written to disk or the activity log, and go an hour after the agent read them. The text of the question is in the activity log. The panel is left out of screenshots and recordings.

An agent can also bring in secrets that are already in files on this Mac. It tells PassRat the file and the name in it, not the value. PassRat reads the file, shows you the list, and saves when you click **Import…**, after Touch ID if you didn't approve anything in the last 24 hours. It never replaces a secret. The files stay as they are, so delete the values there yourself if nothing uses them. An agent that can read your files could still open them itself.

## Import from Keysquid

Under **Import**, choose the files or drop them on the page. PassRat shows the names first and saves only when you click **Import**.

- Projects: `keysquid export --project NAME --env dev --format dotenv > NAME.dev.env`, one file for each project and environment. JSON, YAML and shell files work too.
- Passwords: Keysquid's CSV export. Its columns aren't documented, so PassRat looks for usual names, such as url, username and password, and says which columns it found when they don't match. Notes and two-factor codes aren't imported.

The files hold everything in plain text. PassRat offers to delete them after the import.

## R2

Under **Storage**, choose **Move to R2…**. The window has the steps for making the bucket and a key that works for that bucket only. Type the key there and never in a chat. It goes in this Mac's Keychain.

- Everything is encrypted before it is sent, names and site addresses too. Cloudflare can see how many files there are, their sizes, when they change, and random ids. While Macs look for each other, it also sees their public keys.
- Choose everything or only some projects. PassRat saves a copy of the vault first and switches only after it read everything back. Your old copy stays unless you choose to delete it.
- A second Mac doesn't need R2. Choose **Share With My Macs** on both: the one in R2 then uses iCloud Drive too, for that other Mac only. If you do move both, changes keep going both ways until both have moved.
- **Move Out of R2…** goes back to iCloud Drive or to this Mac only.
- Every Mac keeps a full copy, so PassRat works without internet. A Mac without the other's approval can't read anything in the bucket.
- The bucket is not a backup. If you lose all your Macs, only a file from **Save Backup…** can bring the vault back.

## One-time links

**Send Once…** next to a secret or saved file, or the **Links** page for any text or file, makes a link that opens once.

- The content is encrypted on this Mac. The key is in the link after the `#`, which browsers don't send, so Cloudflare never gets it. PassRat doesn't keep it either.
- Opening takes a click on the page, so previews in chat apps don't use the link up. It ends after 1 hour, 1 day or 7 days, or when you cancel it.
- Anyone who has the link can be the one to open it. If the other person says it was already opened, treat the content as leaked.

This needs the vault in R2 and the Worker below.

## Devices with a serial key

For a device that should get only some of your vault: your other Mac, your iPhone, or someone else's PC. Under **Devices**, make a serial key and choose what it may open: whole projects, all logins, all sign-in codes, or single secrets, files and logins. All logins and whole projects include what you add later.

1. Use the key in PassRat on the other device, or scan its QR code with PassRat on an iPhone. On a Mac that is **Devices**, **Use a Serial Key…**. Send someone else their key in a private way.
2. A six-digit number appears on both. Choose **Allow…** only when it's the same. Ask by phone or in person if the device isn't with you.
3. Change or remove access at any time. A removed device deletes what you shared when it next connects. PassRat marks the secrets and files it could open, because what was opened can't be taken back.

The device never gets the R2 key, can change what you share only when you allow it under Devices > Edit, and doesn't learn what else is in the vault. While the [sign-up inbox](#sign-up-inbox) is on, each device can read the mails in it as well, unless you turn that off for it under Devices > Edit on the Mac that has the inbox on. PassRat says so before you allow the device. A serial key works once, within 7 days. A removed device can come back with a new one.

On a Mac, shared items work like its own: filling, Chrome and agents. That Mac's own items stay there and aren't sent back.

## Alerts on your phone

PassRat can send your phone an alert when it needs you on the Mac: Claude has a question, an agent wants access, or a device waits to join. Alerts come through a page on your Worker, at `/phone`, not through the PassRat app, because Apple only allows push in apps of paid developer accounts.

1. On the Mac, open PassRat, choose **Devices**, then **Add Phone…**. Scan the QR code with the phone's camera.
2. On an iPhone, tap **Copy Code**, then **Share** and **Add to Home Screen**. Open **PassRat Alerts** from there and tap **Paste Code**. In Chrome on Android you can skip this.
3. Tap **Set Up Answering** if you want to answer Claude's questions on the phone. That makes a passkey. Then tap **Turn On Alerts** and allow notifications.
4. Choose **Allow** on the Mac only when both show the same number. The first alert arrives right away.

- PassRat only alerts the phone when something still waits after 30 seconds and nobody used the Mac's keyboard, mouse or trackpad in that time. It sends at most one alert a minute of each kind.
- **Send Test Alert** checks it at any time. **Remove** ends it for that phone.
- An alert says what kind of thing waits, never a name, question or password.
- Open **PassRat Alerts** to read Claude's questions and tap an answer. Each answer needs Face ID, your fingerprint or the phone's passcode. Your own words you can only type on the Mac. A phone added without **Set Up Answering** can read the questions but not answer.
- The Mac and the phone encrypt questions and answers for each other, with a key made when you add the phone. The Mac only takes an answer signed for exactly that question and option, with the passkey the phone was added with.
- An answer from the phone is text for Claude, like one from the Mac. Access, secrets and devices can't be approved on the phone.
- What remains: a program on this Mac that changes PassRat's own files could still pretend to be your phone. So Claude should never take an answer as approval for something that needs one.
- The Mac has to be awake with PassRat open. It encrypts the alert for your phone and sends it straight to Apple, Google or Mozilla. They see that an alert was sent and when, not what it says. The Worker serves the page and passes on encrypted files: one while you add the phone, and the questions and answers. It can read none of them.

## The Cloudflare Workers

`worker/` holds two small Workers for your own Cloudflare account. Neither has a key that opens anything.

- `passrat` hands out one-time links, passes encrypted files to devices with a serial key and takes in mail for the [sign-up inbox](#sign-up-inbox). It is public and limits requests.
- `passrat-admin` is a page with the devices, serial keys, links, storage and recent activity, and buttons to end them. It shows short codes instead of names, because names are encrypted. PassRat shows the same codes. It refuses everyone until Cloudflare Access is set up.

To put them online:

1. Put your bucket's name in `wrangler.jsonc` and `wrangler.admin.jsonc`.
2. In `worker/`, run `npm install`, `npx wrangler login` and `npx wrangler deploy`. Then type the address it shows in PassRat, under **Links**.
3. Run `npx wrangler deploy -c wrangler.admin.jsonc`. In the Cloudflare dashboard, turn on Cloudflare Access for that Worker and allow only your own email address.
4. Put your Access team name and the application's AUD tag in `wrangler.admin.jsonc` and deploy it once more.

Anyone who can sign in to your Cloudflare account can delete the encrypted files or change the Workers. A changed link page could steal the key of a link that is opened on it, so protect that account with two-factor sign-in.

## How it protects a password

- Each password is encrypted with HPKE (Apple CryptoKit) to a key inside the Mac's Secure Enclave. The chip refuses to open one without your approval. In a shared vault it is encrypted once for each approved Mac, and no Mac's key ever leaves it.
- The site and username are part of the encryption. If someone edits the vault file to point a login at another site, the password no longer opens.
- A fill needs the exact site address. Subdomains, look-alikes, plain http, and logins framed inside another site are refused. The address is checked again after you approve.
- No tool of Claude's connection returns a password or a secret's value.

## What it can't protect against

- **A filled password can be read on that page.** Until the form is sent, the site's own scripts can read it, and so can Claude if it runs a script there. Claude's page reader hides password boxes, and PassRat tells Claude not to look, but that is a rule and not a lock.
- **Other software running as you.** Anything on this Mac that can run commands as you, Claude Code included, could swap the app or show its own approval prompt. Only approve a prompt you expected.
- **Your email, bank and main accounts.** Keep those in an established password manager. This tool has had no outside security review.
- It can't replace a key at the service it belongs to.

## Build

`./build-app.sh` makes `dist/PassRat.zip`. It needs Xcode and a signing certificate.

`./build-app.sh --release` also signs it, which asks for Touch ID, and puts it in iCloud Drive for every Mac. Raise `VERSION` and `BUILD` first, and the version in `extension/manifest.json` and `Sources/PassRat/MCP.swift`.

## Tests

```bash
swift test
```

```bash
cd worker && npm test
```

`Tests/extension/run.js` tests the extension in Chrome for Testing with a stand-in for the app. `BROWSER=… PLAYWRIGHT=… swift test --filter testInARealBrowser` signs in with a password and a code through the real helper and service, with a made-up vault.

`./coverage.sh` runs the Swift tests and shows how many statements and branches they reach, for each file. It fails when a statement of `PassRatCore` never ran, and names the line, or when the Mac app misses one that isn't excused in `coverage.sh`. `./coverage.sh --all` also lists what is missed in the Mac app, and every branch that was never taken. It needs Xcode, and a Mac with a Secure Enclave to reach everything.

What is left in the Mac app is what a test must not do: `Surroundings.swift` holds the real steps, such as Touch ID, the camera, panels, opening things and quitting, and `main.swift` ends with the start of the app. Everything else goes through `Surroundings`, so a test can put something else there. The tests press the real buttons in windows nobody sees, with made-up data.

The other parts have their own command. Each fails when a line never ran, and shows the branches:

```bash
cd worker && npm ci && npm run coverage
cd Tests/extension && npm ci && npm run coverage
cd android && ./gradlew :core:coverage   # also needs passrat-windows next to this repo, for its made-up examples
```

Swift's own report has no branches, so `Tools/coverage` counts them: both sides of an `if`, a `guard` and `? :`, each `case` and `catch`, a loop that runs, and whether `&&`, `||` and `??` look at their right side. Optional chaining and `try?` don't count. An `if` without `else` whose condition throws counts as false. There is no minimum for branches. The scripts inside the Worker's pages run only in the browser tests, and don't count. The iPhone app and the screens of the Android app aren't measured yet.

The R2 test uses a stand-in on this Mac that checks signatures. It needs `python3` with `botocore`, and is skipped without it. `PASSRAT_PICTURES=folder swift test --filter testPagesDraw` saves a picture of each page.

`Tests/phone/alerts.mjs` turns on phone alerts in a real Chrome and sends two through Google's push service, with made-up data.

To test the iPhone app, start `node Tests/phone/worker.mjs`, which runs the real Worker on this Mac with an empty bucket. Play the Mac with `PhoneTests` (see the file), and start a debug build in the simulator with `SIMCTL_CHILD_PASSRAT_TEST_WORKER=<address> xcrun simctl launch booted com.thexssrat.passrat.ios`.

The extension test uses made-up logins and a stand-in for the app. It needs Playwright and Chrome for Testing:

```bash
BROWSER="/path/to/Google Chrome for Testing" PLAYWRIGHT=/path/to/playwright-core node Tests/extension/run.js
```

The page-filling test needs an Electron binary, which uses the same browser engine as Claude's app:

```bash
ELECTRON=/path/to/Electron.app/Contents/MacOS/Electron Tests/electron/run.sh
```

## Licence

MIT, see `LICENSE`. An app you build yourself needs your own signing certificate and your own release key: the release key in `Sources/PassRatCore/ReleaseKey.swift` belongs to this project's releases, so change it in your copy.
