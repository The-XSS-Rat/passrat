# Sign-up inbox on every connected device: design

Status: approved on 2026-12-31. Builds on `2026-12-31-signup-inbox-design.md`.

## Why

The sign-up inbox can only be read on the Mac that turned it on. The owner wants to read it in PassRat on every device they connected with a serial: another Mac, the iPhone app, the Android app.

## Goals

- Every approved device with a serial sees new mails in its own PassRat, also while the Mac is off.
- The owner can take a single device out, under **Devices**.
- A device that was removed gets nothing new.

## Non-goals

- The PassRat Alerts page in a phone's browser.
- The Windows app, which is in another repository. The format is written down for it.
- Mails from before a device was added.
- Agent tools on a device. Agents read through the Mac that has the inbox.
- Deleting mails from a device.

## Approaches

1. **The Worker encrypts each mail for every approved device (chosen).** The Mac publishes the approved devices' public keys, and the Worker stores one copy of a mail for each. Works with the Mac off, and each device opens its copy with a key it already has.
2. **The Mac passes mails on in its normal sync file.** Needs the Mac on. The file is a whole snapshot, so a full inbox would be rewritten for every device at every mail, and with two Macs the mails vanish when the other Mac publishes.
3. **One copy of a mail, with its key wrapped for each device.** Saves space, but changes the format the Mac reads today, for little gain at this size.

## How it works

1. The Mac with the inbox on writes the list of devices into `mail-key.json`, next to its own key: every approved device, except those the owner took out. It rewrites the list when a device is approved, changed or removed. Only the Mac can write that file.
2. For each new mail the Worker stores the Mac's copy as before, and one more copy for each device on the list, encrypted for that device's sync key. That key is in the device's security chip and never asks for Face ID.
3. A device may fetch only its own copies, with the token it got for its serial. It keeps them encrypted in its own storage, shows the newest 100 under **Mailbox**, and fetches while the app is open.
4. Under **Devices** > **Edit**, **Sign-up inbox** is on for every device. Turning it off takes the device off the list.
5. Removing a device, or deleting its serial, stops its fetching at once. The device forgets its copies when it is cut off.
6. Deleting a mail on the Mac also deletes the devices' copies in the bucket. Copies go after 30 days like the Mac's.

## Rules that matter

- A device with a serial can be someone else's. Whoever reads this inbox can reset every account registered with it. The **Devices** page says so at the switch, and the Mailbox page on the Mac says how many devices read along.
- The page on a device shows mail as plain text and loads nothing from it, as on the Mac.
- The Worker still keeps nothing readable.

## Left to the builder

- No new dependency.
- The Worker and the Android core are tested in the cloud session. The Mac, iPhone and Android apps need their own machines to build.
