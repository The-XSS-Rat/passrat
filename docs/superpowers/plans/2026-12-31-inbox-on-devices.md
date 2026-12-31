# Sign-up inbox on every connected device: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every approved device with a serial (another Mac, the iPhone app, the Android app) reads new sign-up mails in its own PassRat.

**Architecture:** The Mac lists the approved devices' sync keys in `mail-key.json`. The Worker stores one more copy of each mail for each listed device, in the same box format, and lets a device fetch only its own copies. Each client opens them with its sync key and shows a Mailbox page.

**Tech Stack:** Cloudflare Workers, Swift (PassRatCore, the Mac app, the iPhone app), Kotlin (android/core, android/app).

**Spec:** `docs/superpowers/specs/2026-12-31-inbox-on-devices-design.md`

## Global Constraints

- No new dependency anywhere.
- Follow each file's style: plain-word comments, fixed sentences, made-up data in tests.
- Worker coverage stays at 100% lines. `coverage.sh` and Android's `:core:coverage` want every line reached.
- Mail content is hostile text: plain text only on every page, nothing loaded from it, no link made clickable.
- Nothing readable is stored: the Worker stores boxes, and a device keeps the boxes as fetched.

## Wire format (every task must match exactly)

- `mail-key.json`, written by the Mac: `{"key": "<base64, the Mac's 65-byte key>", "devices": [{"id": "<device id, lowercase UUID>", "key": "<base64, the device's 65-byte X9.63 P-256 sync key>"}]}`. `devices` may be missing. At most 50 entries are used, in order.
- A device's copy: `mail-<id>-<device id>.bin`, where `<id>` is the same 32 hex characters as the Mac's `mail-<id>.bin`.
- The box and its key are exactly as for the Mac (see `2026-12-31-signup-inbox.md`, "Wire format"), with the device's sync key in the place of the Mac's key: info = `passrat-mail-v1` || ephemeral public (65) || device public (65), additional data = `passrat-mail-v1 <id>`. Each copy has its own ephemeral key and iv. `Tests/PassRatCoreTests/mail-example.json` is therefore also the example for a device.
- The Worker serves a device, through the existing `GET /v1/files` list and `GET /v1/files/<name>`, exactly the names `mail-<32 hex>-<its own device id>.bin`.
- On the Mac a device is on the list when it is an approved `Person` and its `shared` does not contain the scope `no-mailbox`.

## Review Focus

- A device asks for another device's copy, or for the Mac's `mail-<id>.bin` or `mail-key.json`: 404, and never in its list.
- A device that redeemed a serial but was not approved: no copy is ever made for it.
- A bad entry in `devices` (not base64, not a point on the curve, an id that is no UUID, a duplicate): skipped, the mail still arrives for the Mac and the good devices.
- The 500 limit counts mails, not copies.
- A device taken out or removed: the next mail has no copy for it, and its own stored copies are gone when it is cut off.

---

### Task 1: Worker

**Files:** `worker/src/mail.js`, `worker/src/index.js`, `worker/test/unit-mail.test.js`, and the test file that covers `files` and `mayRead`.

- [ ] Failing tests first: a mail with two listed devices gives three files, and each opens only with its own key; a bad entry is skipped (each kind above); more than 50 entries: the first 50; no `devices`: as before; `full` counts only `mail-<32 hex>.bin`; a member lists and gets its own copies and gets 404 for another device's copy, the Mac's copy and `mail-key.json`; the nightly cleanup removes copies older than 30 days.
- [ ] Implement: parse the mail once, seal once per recipient. `mayRead` gains the copy names.
- [ ] `node --test test/*.test.js` and `npm run coverage` pass with 100% lines.

### Task 2: PassRatCore and the Mac app

**Files:** `Sources/PassRatCore/Mail.swift`, `Member.swift`, `People.swift`, `Sharing.swift`; `Sources/PassRat/MailboxView.swift`, `PeopleView.swift`, `Service.swift`, `JoinView.swift` and what they need; tests beside them; `README.md`; `SHARED-FORMAT-REPLY.md` (the new names and the list, for the Windows app).

- [ ] `Sharing.noMailbox = "no-mailbox"`. `Mailbox` writes `devices` with the key: on Turn On, and whenever the list it would write differs from the one in the bucket (check when the vault's people change and on the regular sync, without a network call when nothing changed). `Mailbox.delete` also deletes that mail's copies. Turn Off removes them as it does now.
- [ ] `Mailbox.open` takes any `SyncKey`, so a chip key opens a copy.
- [ ] A member (a joined Mac, and the iPhone through the same code): fetch the names of its copies with its token, fetch at most 20 new ones per sync, newest first, keep the boxes in its private folder, keep the newest 100, and drop them all in `forget()`. Expose `mails` newest first.
- [ ] Mac pages: under **Devices** > **Edit** a switch **Sign-up inbox**, on unless `no-mailbox`, with the sentence `This device can read every mail in the sign-up inbox, and so reset the accounts registered with it.` The Mailbox page of the Mac with the inbox says how many devices read along. A joined Mac shows the received mails on its Mailbox page, read-only.
- [ ] Tests for each branch, in the style of the neighbours. Check the core on Linux in the scratch package as before.

### Task 3: iPhone app

**Files:** `ios/PassRat/*`, `ios/PassRat.xcodeproj/project.pbxproj` (add `Mail.swift` to the compiled core files).

- [ ] A **Mailbox** tab that lists the received mails, newest first, and shows one as plain selectable text. Empty state: `No mails yet. New ones appear while PassRat is open.`

### Task 4: Android app

**Files:** `android/core/**` (open a copy, fetch and keep copies in `Member.kt` and what it uses), `android/app/**` (a **Mailbox** tab), `android/README.md`.

- [ ] Core tests first, including opening `Tests/PassRatCoreTests/mail-example.json`. `./gradlew :core:test` and `:core:coverage` pass where the machine allows it.
- [ ] The same fetch rules as Task 2: at most 20 new per sync, newest 100 kept, all dropped in `forget()`.

### Task 5: Spec

- [ ] `The-XSS-Rat/product-specs`, `specs/passrat.md`, story 4: add the criteria for devices.
