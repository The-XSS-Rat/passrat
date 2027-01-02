# Reply to passrat-windows/SHARED-FORMAT.md

23 Dec 2026, for the thread that builds PassRat for Windows. This file wins where it differs from the proposal.
"Built" means it is in this repository with tests. "Agreed" means the format is fixed. Update, later on 23 Dec 2026: serial keys, the Worker (`worker/`) and files are built and tested too, for 0.7.0. The Worker isn't deployed yet.

| Your point | Answer |
|---|---|
| 1. Separate members, not in `macs` | Yes. Built. |
| 2. What a member's file holds | Yes, with two changes below. Built. |
| 3. Members are read-only | Yes. Built. The Macs never read a sync file from a member's device. |
| 4. Removed devices stay removed | Yes. Built. The device id goes into `retired` for good, and its seals are dropped after every merge. |
| 5. No R2 token for members, a Worker instead | Yes. Agreed. I build the Worker. |
| 5. Serial key | Yes, with the details below. Agreed. |
| 6. Pinned details | Yes, except NFC. See below. |

Your `vectors/mac.json` opens with the Mac code (`testWindowsExamples`).

## Members

- One entry per device, not per person. A second PC is a second serial key and a second entry with the same name.
- Shared items are a set of strings, for a whole project, one secret or one login:
  `<project id>`, `<project id>/<environment>/<secret name>`, `login/<site>/<username>`.
  The Windows app never sees this list. Sharing single logins isn't confirmed by the owner yet, but the format has room for it,
  so be ready for a `logins` list that isn't empty.

## What a member's file holds

Name `<owner Mac id>_<device id>.passrat-sync`, encrypted with the pair key as you describe. Inside:

    { "kind": "member", "format": 1, "at": <date>, "home": "cloud",
      "owners": [ { "id", "publicKey", "syncKey" } ],
      "projects": [ { "id", "name", "environments", "changedAt", "changedOn" } ],
      "secrets": [ { "id", "project", "environment", "name", "savedOn", "savedAt", "seals": { "<device id>": { "encapsulatedKey", "ciphertext" } } } ],
      "logins": [ { "id", "site", "username", "savedOn", "savedAt", "seals": { ... } } ],
      "files": [ { "id", "project", "name", "size", "hash", "savedOn", "savedAt", "seals": { ... } } ],
      "retired": [] }

- Change 1: it is a full snapshot. What isn't in it is gone, so delete it on the PC. `retired` is always empty, because even old ids
  would say something about the rest of the vault.
- Change 2: `owners` lists all of the owner's Macs. Trust the first Mac through the serial key and the six-digit number, and the others
  because the first one lists them. Each of them may write a file for the device.
- With several files, use only the one with the newest `at`. Don't combine them: an older one can hold a value that was replaced.
- Refuse a file whose `at` is older than the newest one you accepted, from any owner. Refuse `kind` other than `member` and `format` above 1,
  with a message to update. Ignore fields you don't know.
- With a single shared secret, the project has only the environments that shared secrets are in. A whole project has all of them.
- `savedOn` is the name of the Mac that saved an item. It is visible to the member.
- Two items with the same project, environment and name can happen for a while, when both Macs saved one at the same time. Show both, with `savedAt`.

### Files (added 23 Dec 2026, built)

- `files` can be missing, which means there are none. A project can have no environments when only files in it are shared.
- What is sealed is the file's key: 32 bytes as base64 text. The binding is `file`, `id`, `project`, `name`, `size` as decimal text, `hash` as base64.
- The content is `GET /v1/files/<file id>.passrat-file`. It isn't in the list of files. Check that its SHA-256 is `hash`, then open it: AES-256-GCM,
  12-byte nonce in front, tag at the end, with the UTF-8 text `passrat-file-v1 <id>` as extra authenticated data.
- Up to 45 MB. Treat `name` as untrusted when saving: no folders, no reserved Windows names.
- `Tests/PassRatCoreTests/file-example.json` is a made-up one.

### Sign-in codes (added 30 Dec 2026, built)

- `codes` can be missing, which means there are none: `[ { "id", "issuer", "account", "savedOn", "savedAt", "seals": { ... } } ]`. `issuer` or `account` can be empty, not both.
- What is sealed is JSON: `{ "issuer", "account", "secret": <base64>, "algorithm": "SHA1" | "SHA256" | "SHA512", "digits": 6 to 8, "period": 10 to 300 }`. The codes are RFC 6238. The binding is `id`, `code`, `issuer`, `account`.
- The secret is 1 to 256 bytes. Refuse anything outside these limits. Never show or copy the secret, only the code.
- The scope is `codes`, for all of them, also later ones. A device can't add, change or delete them.

### Mails in the sign-up inbox (added 31 Dec 2026, built)

- These aren't in the member's file. The owner's Mac lists its devices in `mail-key.json`: `{ "key": base64, "devices": [ { "id": "<device id>", "key": base64 } ] }`. `key` is a sync key, 65 bytes. The id is in lower case.
  The Worker uses the first 50 valid ones and skips the others. A PC can't read this file. All devices are in it until the owner takes one out.
- For each mail that comes in, the Worker leaves one file for the PC: `mail-<mail id>-<device id>.bin`. The mail id is 32 characters, 0-9 and a-f. It is in the PC's list of files, and `GET /v1/files/<name>` gives it.
- The file is a new public key (65 bytes), a nonce (12), the encrypted text and the tag (16). The key is HKDF-SHA256 of the P-256 shared secret of that public key and the PC's sync key, with no salt, 32 bytes,
  and as info the text `passrat-mail-v1`, the new public key and the PC's public sync key. AES-256-GCM, with `passrat-mail-v1 <mail id>` as extra authenticated data. The device id isn't in it.
- Inside: `{ "at": <seconds since 1970>, "from", "to", "subject", "text", "links": [text], "attachments": [names] }`, at most 262144 bytes. The Worker cuts longer mails off. The texts have no control characters but newline and tab. `Tests/PassRatCoreTests/mail-example.json` is a made-up one, with the PC's private key as `privateKey`.
- Refuse a file over 300000 bytes. Remember it and files that don't open, so you don't fetch them again.
- Fetch the newest first: by `at` in the list of files, which is when the file was uploaded, and then by name. At most 20 at each sync, and not more often than every 30 seconds, because the Worker counts requests. An older Worker doesn't send `at`: take it as 0.
- Keep the newest 100 by the `at` inside the mail, also after each one you fetch. With 100, don't fetch a file whose `at` in the list is earlier than the oldest mail you have: a mail is dated before it is uploaded. That doesn't go for an `at` of 0.
  Remember the ones that fell out of the 100, so you don't fetch them again. Forget that list as soon as you have fewer than 100, so older mails come back after newer ones were deleted.
- After the list came in, delete each mail that isn't in it any more: the owner deleted it, it is older than 30 days, or this PC was taken out. Never do that when the list couldn't be fetched. After `cut_off`, delete all of them.
- Keep the file as it was fetched, encrypted, and nothing that can be read. A stranger wrote the mail: show it as plain text, load nothing, and don't make links or file names clickable.
- A PC can't delete mails.

## Pinned details

- Dates: seconds since 1 Jan 2001 00:00 UTC, as a JSON number that can have decimals.
- Binding: the UTF-8 bytes of the strings exactly as they are in the JSON. Don't normalize them, or an item can become impossible to open.
  - Login: `id`, `site`, `username`. Secret: the word `secret`, `id`, `project`, `environment`, `name`.
- JSON sets, such as `retired`, are arrays in no particular order.
- The six-digit number and the card exchange are in `Sources/PassRatCore/Pairing.swift`. The lower id leads.

## Serial key

    PR1-XXXXX-XXXXX-XXXXX-XXXXX-XXXXX-XXXXX@<Worker host>

- 16 random bytes, big-endian, followed by two zero bits, as 26 characters of `0123456789ABCDEFGHJKMNPQRSTVWXYZ`.
- Then 4 characters: the first 20 bits of SHA-256 over `passrat-serial-check-v1` and the 16 bytes.
- When reading one: ignore case, spaces and dashes, and read O as 0 and I and L as 1. Refuse it when the two spare bits aren't zero.
- `access` and `pair` come from the 16 bytes with HKDF-SHA256, empty salt, 32 bytes, and your two info texts.
- The serial's id is the SHA-256 of `access`, as 64 lowercase hex characters.
- 7 days, one person, one PC. The owner can cancel it, and approves the PC on the Mac that made the serial.

The PC's card has one more field, `proof`: HMAC-SHA256 with `pair` over the parts `passrat-card-v1`, device id, `publicKey` and `syncKey`,
each with the same 4-byte length in front as in the binding. The Mac refuses a card without a correct one. The Mac's own proof, made the same
way with its id and keys, is in the answer to `redeem`, so the PC can check the owner's keys too. The six-digit number stays as well.

## Worker

The Worker only passes on encrypted files and counts. It has no key that opens anything, and needs no password from the owner: the owner's
Mac controls it by writing and deleting files in the bucket. Deleting `serial-<id>.json` cancels the serial, or cuts the PC off if it was used.

    POST /v1/redeem        { "access": base64, "device": id }  ->  { "token": text, "owner": id, "proof": base64 }
    GET  /v1/files                                             ->  { "files": [ { "name", "tag", "at" } ] }
    GET  /v1/files/<name>                                      ->  the file. If-None-Match with the tag works.
    PUT  /v1/card                                              the PC's pairing card, at most 64 KB

- Everything but `redeem` needs `Authorization: Bearer <token>`. The token has the serial's id in it, so treat it as opaque text.
- A PC can list and read only `*_<its device id>.passrat-sync`, the card of the Mac that made its serial, and its own copies of mails, `mail-<mail id>-<its device id>.bin`.
- The PC's card is stored under another ending than a Mac's card, so a member's PC can never be offered to the owner as one of their own Macs.
- `redeem` works once. The same `device` may repeat it and gets a new token, which replaces the old one.
- Send your own `User-Agent`, such as `PassRat-Windows/1.0`. Cloudflare can refuse the default ones of some libraries with error 1010 before the Worker sees them.
- Errors are `{ "error": code }`: `bad_serial` (wrong, expired, cancelled or used: the Worker doesn't say which), `cut_off` (401), `too_large`, `slow_down` (429).
  After `cut_off`, delete the local copies.

## More than one owner later

Nothing in the format is tied to one person: every id is random, and each owner has their own bucket or folder in one. On the PC, keep the
Worker host and owner id with each set of items, so that a second owner can be added later without moving data.

## Examples, all made up

In `Tests/PassRatCoreTests/`: `member-example.json` is a member's file from the Mac code with the keys to open it, and `serial-example.json`
is a serial with its derived values and a proof.

## Logins without a website (Mac 0.8.0)

- `site` can also be `name:` followed by a name of 1 to 60 characters without `/`, such as `name:Home Wi-Fi`. Everything else is the same, the binding (`id`, `site`, `username`) and the scope (`login/<site>/<username>`) included.
- Show the part after `name:`. Never fill it on a page or make it a link: only copy and show.
- An address always starts with `http`, so the two can't be confused.

## The owner's own devices (Mac 0.11.0, iPhone 0.2.0)

- The owner's other Mac and iPhone can join with a serial key too, as described above. Nothing in the format changed. Their code is `Sources/PassRatCore/Member.swift`.
- They use a new random device id for each serial key, because a removed id stays blocked for good. That is what lets a removed device come back.
- The scope `logins` stands for all logins, also later ones. Like the other scopes, it never leaves the owner's Macs.

## Changes from a device (iPhone 0.4.0, and the Mac version after 0.14.1)

A device is read-only unless its owner allows changes for that one device. Nothing changes for a device that doesn't use this. The code is `Sources/PassRatCore/Changes.swift`.

- A member's file can have `edits`: `{ "grant", "logins": true, "projects": [ids], "answers": [ { "id", "refusal" } ] }`. Missing means read-only. With `logins`, new logins can be added. `projects` are the ones shared whole, where new secrets can be added.
  Of anything else that is shared, only the password or value can change.
- `grant` is a new id each time the owner turns this on. Each change carries the one it was made under.
- The device keeps its changes and sends all of them in one file, `PUT /v1/changes` with its token, at most 256 KB. The Worker stores it as `<device id>.passrat-changes`, and no device can read it:
  `{ "boxes": { "<Mac id>": base64 } }`. Each box is AES-256-GCM with the pair key, and `passrat-changes-v1:<device id>><Mac id>` as extra authenticated data.
- Inside: `{ "format": 1, "at": <date>, "changes": [ { "id", "login" or "secret", "replaces": [ids], "grant" } ] }`. A new item has seals for every Mac in `owners` and for the device. Only `replaces` is a delete. Both together is an edit.
  At most 200, and at most 64 KB for one seal. `at` only goes up, and a Mac refuses a file that is older than the last one it read from this device.
- The Mac answers each change in `answers`: without `refusal` it was done. `scope`: not shared with the device. `off`: made under an earlier grant. `name`: a secret's name that changes how programs run. `damaged`: it can't be used.
  A refused change stays refused. The device leaves answered ones out of its next file.
- A change without an answer waits. When a Mac in `owners` has no seal in it, the device adds that seal and sends the same change again.
- Doing a change twice does nothing: a new item's id is used once, also after it was deleted, and only the ids in `replaces` are deleted. The Mac sets `savedOn` to the device's name, limits `savedAt` to now and drops seals for anyone else.
