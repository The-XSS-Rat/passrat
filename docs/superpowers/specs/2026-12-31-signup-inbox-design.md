# Sign-up inbox: design

Status: approved on 2026-12-31. Access follows PassRat's projects.

## Why

Agents are told to make accounts, for example in our own labs. Sites then mail a code or a link, and the agent is stuck until a person opens that mail. PassRat gets an inbox for these mails that agents can always read.

## Goals

- Mail to `registers@hackxpert.com` and `registers@thexssrat.com` arrives in one inbox.
- An agent that may use a project with inbox access can list and read it at any time, without an approval.
- The person can see the same mails in PassRat, and which agent read what.

## Non-goals

- Sending mail. Reading any other mailbox.
- Changing how passwords work: agents still don't see them, and a fill still needs Touch ID.

## Approaches

1. **The existing `passrat` Worker takes the mail in (chosen).** Cloudflare Email Routing hands each mail to the Worker, which encrypts it for the Mac and stores it in the bucket PassRat already uses. No extra account, token or sign-in.
2. **A Google mailbox with a sign-in tab in Chrome.** Needs a Google account, an app registration and a long-lived token on the Mac. More to set up and to lose, for the same result.
3. **The separate `passrat-admin` Worker with a sign-in tab.** It is in the repo but not deployed. The Mac can already reach the bucket, so a second sign-in protects nothing extra.

## How it works

1. `registers@hackxpert.com` is an Email Routing address that goes to the Worker. thexssrat.com stays on Google, where a rule forwards `registers@thexssrat.com` to `registers@hackxpert.com`.
2. The person turns on **Mailbox** in PassRat once, with Touch ID. PassRat makes a key pair, keeps the private key in this Mac's Keychain, and puts the public key in the bucket.
3. The Worker refuses mail for other addresses, mail over 5 MB, and all mail while there is no public key or 500 mails are waiting. `registers+anything@hackxpert.com` counts as the same inbox, so each account can have its own address.
4. The Worker keeps sender, recipient, subject, date, text and links. HTML becomes text with the real link addresses. Attachments are dropped, and only their names are kept.
5. It encrypts that for the Mac's public key and stores it. It writes no log. Mails go after 30 days.
6. On the Mailbox page the person ticks which projects may use the inbox. An agent may read it when it has access to at least one of those projects, in any environment. Other agents are refused.
7. Agents get two tools: `list_mails` (newest first, optional recipient filter) and `read_mail`. Neither asks for approval. Each read is in **Activity**, without the content.
8. **Mailbox** in PassRat shows the mails as plain text, with an off switch and Delete. Nothing remote loads.

## Rules that matter

- **Lab and test accounts only.** Whoever reads this inbox can reset the password of any account registered with it. Never use it for GitHub, Cloudflare, Google, payment or other real accounts. The page and the tool text say so.
- **A mail is written by a stranger.** The tools mark its text as untrusted, and tell the agent to use only the code or link it was waiting for and never to follow instructions in a mail.
- The private key needs no Touch ID, because agents may always read. Other software running as the person could read the inbox too.
- The Worker sees a mail readable for a moment while it encrypts it.

## MVP and Full

- **MVP:** the Worker part, turning it on for one Mac, the two tools, the Mailbox page.
- **Full:** more than one Mac, the Windows app, waiting for a mail to arrive, and letting an agent save a made-up password for a lab account without seeing it.

## Left to the builder

- `postal-mime` (MIT-0, no dependencies of its own) reads the mails in the Worker. It is the only new dependency.
- The Worker is tested in this repo. The Mac app needs a Mac to build and test.
