<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/lockup-dark.svg">
    <img src="docs/lockup-light.svg" alt="Farside" width="320">
  </picture>
</p>

<p align="center"><b>Aside on your Mac. In your pocket.</b><br>
A free, open-source iPhone app for the <a href="https://aside.com">Aside</a> browser's agent sessions.</p>

<p align="center">
  <a href="https://github.com/nihar5hah/farside/releases/latest/download/farside-launch.mp4">
    <img src="docs/teaser.gif" alt="Farside launch video (click to watch with sound)" width="720">
  </a>
</p>

<p align="center">
  <img src="docs/sessions.png" alt="Sessions list" width="19%">
  <img src="docs/running.png" alt="A running session with live steps, Queue, Steer and Stop" width="19%">
  <img src="docs/reply.png" alt="A reply with headings, a table and code" width="19%">
  <img src="docs/needs-you.png" alt="A session waiting for you" width="19%">
  <img src="docs/new.png" alt="Ask Aside anything" width="19%">
</p>

Farside puts Aside Browser on your iPhone. Your sessions from Aside's side panel are your conversations: read them with every prompt you sent, watch a run step by step, ask Aside something new, and steer, queue or stop a running session from your phone. Your Mac does the work; the phone is a remote control.

- **Straight to your own Mac.** Your sessions go between the phone and your Mac, over your Wi-Fi, your iPhone's hotspot or a private VPN such as Tailscale. For mobile data without a VPN, turn on [Connect from Anywhere](#connect-from-anywhere): it connects directly when it can, else through a free relay that can't read anything. Only that and the optional [Re-sign and Update on iPhone](#re-sign-and-update-on-the-iphone-no-mac-needed) contact other servers.
- **No Aside plan and no Apple Developer membership.** A free Apple ID signs the app, and your Mac renews it every few days by itself.
- **Read-only on Aside's files.** Farside uses the `aside` CLI and reads Aside's local files read-only. It never works around Aside's sign-in.

> Farside is an independent project. It is not made by, affiliated with or endorsed by Aside.

## Quick start

You need an Apple silicon Mac with Aside signed in, Xcode 26 or newer, and an iPhone on iOS 18 or newer. A free Apple ID works.

```sh
brew install node                                           # Node 22.13 or newer
curl -fsSL https://releases.aside.com/install.sh | bash     # Aside's command-line tool, if you don't have it yet
~/.local/bin/aside settings save-sessions enable            # keep sessions you start from the phone

git clone https://github.com/nihar5hah/farside.git
sudo xcode-select -s /Applications/Xcode.app                # use Xcode, not only the Command Line Tools
open farside/Farside.xcodeproj farside/Mac
```

1. In Xcode, add your Apple ID in **Settings → Accounts**. Then click **Farside** in the sidebar and choose your **Personal Team** under **Signing & Capabilities**. Connect the iPhone by cable, unlock it and tap **Trust**. On the iPhone, turn on **Settings → Privacy & Security → Developer Mode** (it restarts). The switch appears once the phone has been connected to a Mac with Xcode open.
2. In the `Mac` folder, double-click **Install.command**. It installs the Mac helper and asks how your iPhone reaches the Mac: Wi-Fi, Tailscale or both. Close the pairing code it shows; you need it only at the end.
3. Double-click **AutoRenew.command**. It builds Farside, signs it with your Apple ID, installs it on the iPhone and keeps it signed from then on.
4. On the iPhone, trust your Apple ID in **Settings → General → VPN & Device Management**.
5. Double-click **Pair.command**, open Farside, tap **Scan Mac code**, and you're in.

[Set up](#set-up) explains each step and what to do if one fails.

## How it works

```
 iPhone (Farside app)                        Mac
 ┌────────────────────┐  HTTPS, pinned cert  ┌──────────────────────────────┐
 │ Sessions, chat,    │ ───────────────────▶ │ Farside helper (bridge.mjs)  │
 │ outputs, links,    │   private IP only    │   ├─ aside CLI --host local ─┼─▶ Aside daemon
 │ routines, updates  │ ◀─────────────────── │   └─ read-only SQLite/files  │   (~/.aside)
 └────────────────────┘                      │ Auto-renew agent (refresh)   │
            ▲            Wi-Fi install       │   git HEAD → test → build    │
            └────────────────────────────────┤   → sign (7 days) → install  │
                                             └──────────────────────────────┘
```

The helper starts when something connects to it and stops after 12 seconds of quiet, so it costs nothing while you're away.

With [Connect from Anywhere](#connect-from-anywhere) on, the same HTTPS connection can also travel inside an encrypted iroh connection when no private address answers: phone → internet (directly, or through a relay) → `SidecarTunnel` on the Mac → the helper.

## Features

**Sessions** (the home screen)
- Every saved session from Aside's side panel, like a messages app: title, time, and the last message (yours start with "You:").
- Grouped as in Aside: **Needs your attention**, **Pinned**, **Today**, **Yesterday**, **Previous 7 days** and **Older**. Each row shows what the session is doing: "Working for 3m", the question it asked you, or why it failed. Routine runs, subagents and side chats have their own icon.
- Filter by **Needs you**, **Running**, **Unread**, **Failed**, **Pinned** or **Temporary**, or by project. Search matches titles on the phone and the latest prompt and reply on the Mac.
- **Up next** shows the next scheduled routine.
- Tap **New session** (top right) and ask Aside anything. Choose the model, thinking effort, speed and permission (**Guard** asks before sensitive actions; **Full access** never asks, and Farside confirms it first). **Search** mode opens a web search or an address in Aside on the Mac instead.
- Long-press a session to copy its title or ID, fork it, archive it or delete it. Home menu → **Archived** lists archived sessions; open them read-only or delete them.
- The app icon counts unread sessions. Farside has no notifications while it is closed: a free Apple ID can't use Apple's push service.

**Conversation**
- Every prompt you sent and every reply, up to the latest 1,000 messages. Routine runs and other child sessions open read-only.
- **Started** and **Ended** show the turn times recorded by Aside, in the iPhone’s local time. Older sessions can lack these times.
- Tap **Copy** below a reply to copy its text, including Markdown. The copy stays on the phone and expires after two minutes.
- Tap **Fork** below a reply to start a new session that continues from that point, with the model you choose. The session menu forks the whole session. Aside gets your last messages and its replies (up to 20 in all, or 24 KB of text) as background, not its notes between steps, the files, tool results or open tabs. The original stays as it is.
- Opening a session or returning from the background takes you to the newest message. Scroll up to read earlier messages. Tap **Latest** to return, or **New messages** if a reply arrived while you were reading.
- Long-press a prompt and select **Add to draft** to edit its text and send it again. This keeps your existing draft and does not resend attachments.
- The conversation starts with the latest 32 messages. Tap **Load earlier messages** above them to see more. **Find in session** searches all messages fetched from the Mac, including earlier pages.
- While a session runs, send a message to queue it after the current turn (the default, as in Aside) or to steer the run, or stop it. Messages already queued or steering show above the composer.
- Add Mac browser tabs and Aside site skills to a message.
- In a new or idle session, tap **+ → Choose photos**. Select up to four photos. Add an optional caption, then tap Send. The phone resizes each image to at most 2,048 pixels on its longest side and sends it as a JPEG of up to 1.5 MiB.
- Aside’s CLI accepts text. Farside saves the selected photos on your Mac and includes their local paths in the prompt for Aside’s `read_file` tool. Your model needs image support. Aside may ask you to approve file access on the Mac.
- Tap a photo in the conversation to enlarge it. Farside shows older user photos when Aside still has the attachment or image data, up to 8 MiB each. Missing images have a Retry button.
- Replies show headings, lists, quotes, tables and code blocks with **Copy**. Cited sources show as numbered links, the same as in Aside.
- **Worked for** above a reply says how long Aside worked on that turn.
- Errors, interrupted turns, context compaction and retries show in the conversation where they happened, with Aside's wording.
- Tap a step to see its command output or file diff. Tap a subagent step to open the subagent's session read-only.
- The top of a session says where it came from: **Branched from**, **Started by** (subagents) or **Routine run of**.
- While a session runs, its **Plan** card shows Aside's checklist and how much is done.
- **Live view:** while a session runs, a card shows the web page Aside has open, with a new picture after each step. Tap it for live video in full screen: zoom in, switch between the session's tabs, or open the page on the phone. The video shows about 8 pictures a second on your Wi-Fi and 4 through Connect from Anywhere, without sound. It pauses while Aside fills in a password or takes its own picture. Farside films only while the video is on your screen.
- **Watch a Tab** (session list, **•••** menu) shows any web page open in Aside as live video, also with no session running. It is view only. While you watch a page, Aside answers its "Are you sure?" pop-ups with OK.
- Live video uses up to about 8 MB a minute through Connect from Anywhere, and up to 22 MB on Wi-Fi or Tailscale. A page that doesn't move uses almost nothing.
- If a session waits for you on the Mac, Farside shows what it waits for: the question and its options, or the app, site or file an approval is for. Secure forms show only that a form is waiting.
- The session menu shows the model, thinking effort, speed, permission (**Guard** or **Full access**) and how full the context window is. It can also copy the session ID, archive or delete the session.
- Find in session, share loaded messages, and pull to refresh.

**Outputs & Links** (session menu → Outputs & Links)
- Outputs: the files a session made (artifacts, output and attachments). Tap to preview with Quick Look, or share.
- Links: sources the session cited, other sources, tabs it opened, and other links in messages. Open them on the phone or on the Mac.

**Routines** (home menu → Routines)
- Your scheduled Aside routines: schedule, status, next run, and a link to the last run.

**Memory** (home menu → Search Memory)
- Search what Aside remembers. Needs Memory turned on in Aside.

**Farside App** (home menu → Farside App)
- How long this install keeps opening, and when the Mac renews it next.
- The installed version, and **Update on iPhone** once you set it up (below).
- Until then: any newer commits on the Mac, and **Update from Mac** to install them.

### Limits

Aside allows these only from its own apps, so Farside shows them but cannot change them:

| You want to | Do this |
|---|---|
| Change the model of an existing session | Tap the model's name, then **Continue with Another Model**. That is a fork: a new session that knows the last messages. To keep the same session, change the model in its side panel in Aside on the Mac. |
| Approve or answer a paused session | Answer in Aside on the Mac. Farside shows what the session waits for. |
| Run, pause or edit a routine | Use Aside on the Mac. |
| Rename, pin, mark as read or unarchive a session | Use Aside on the Mac. |
| Edit, reorder or remove queued messages | Use Aside on the Mac. Farside shows the queue. |
| Branch a session with its tool results and tabs, or edit an earlier message | Use Aside on the Mac. **Fork** on the phone carries over only the text. |
| Follow up on a routine run | Read it on the phone. Follow up in the routine's session in Aside on the Mac. |

Farside never works around Aside's sign-in. It uses only the `aside` CLI and read-only access to Aside's local files.

## Requirements

- A Mac with Apple silicon, with Aside signed in, on a macOS version that runs Xcode 26 or newer. Farside uses Aside's command-line tool. Install it from Aside → Settings → Developers, or with [Aside's install script](https://docs.aside.com/help/developers). Farside looks for it at `~/.local/bin/aside` and `~/.aside/bin/aside`. Elsewhere, run `FARSIDE_ASIDE=/path/to/aside Mac/Install.command` from Terminal.
- Save tasks on: Aside → Settings → Developers → **Save tasks**, or `aside settings save-sessions enable`. It is off by default. Without it, sessions you start from the phone stay off Aside's list, and Aside deletes them after 15 minutes.
- Node.js 22.13 or newer, with `node:sqlite`, from Homebrew (`brew install node`, or `node@22`). The `.command` files look for Homebrew's Node, not nvm's.
- Xcode 26 or newer with the iOS platform, and your Apple ID added in Xcode → Settings → Accounts. A free Apple ID works. AutoRenew uses the team Xcode last selected; if it can't find one, open `Farside.xcodeproj` once and choose your **Personal Team** under Signing & Capabilities, or set `FARSIDE_TEAM` to the 10-character team ID shown there.
- XcodeGen (`brew install xcodegen`) if you change `project.yml`.
- Optional: Rust from [rustup](https://rustup.rs) with the iOS target (`rustup target add aarch64-apple-ios`), only for [Connect from Anywhere](#connect-from-anywhere) and [Re-sign and Update on iPhone](#re-sign-and-update-on-the-iphone-no-mac-needed). The build looks for `~/.cargo/bin/cargo` and leaves those out without it. Homebrew's Rust won't do.
- An iPhone with iOS 18 or newer. It finds the Mac by itself on any Wi-Fi they share (Bonjour) and when the Mac uses the iPhone’s Personal Hotspot. Anywhere else, it reaches the Mac with Connect from Anywhere or Tailscale.

## Set up

1. Open this folder in Finder, then open `Mac`.
2. Double-click `Install.command`. Choose how your iPhone reaches this Mac: your Wi-Fi address, your Tailscale address, or both. With a Wi-Fi address, the helper answers on every private network the Mac joins. With only Tailscale, it answers on Tailscale alone. It installs the helper and shows a pairing code. You can close the code for now.
3. Connect the iPhone to the Mac with a cable once, unlock it, and tap **Trust**. In Xcode → Window → Devices and Simulators, turn on **Connect via network** for the phone, so later renewals work over Wi-Fi.
4. On the iPhone, turn on **Settings → Privacy & Security → Developer Mode**. The iPhone restarts; confirm it after the restart. iOS needs this to open apps you sign yourself.
5. Double-click `AutoRenew.command`. It builds Farside, signs it with your Apple ID, and installs it on the iPhone. It then keeps it signed (see below).
6. On the iPhone, open Settings → General → VPN & Device Management and trust your Apple ID. This is needed once.
7. Double-click `Pair.command`. Open Farside, tap **Scan Mac code**, and scan the code within three minutes. Allow camera and local network access. Farside also asks to send notifications: that is only for the unread count on its icon.

The helper stops again after 12 seconds of no activity. The Mac must be awake: Farside can't reach a sleeping Mac, so keep a laptop plugged in and open if you use it away from home. Keep Aside open there too: while it's closed, you can read chats but not start one.

The Mac files keep the project's first name, Sidecar: `~/Library/Application Support/SidecarChat/`, the login items `local.sidecar.chat.mac`, `local.sidecar.chat.refresh` and `local.sidecar.chat.remote`, and the `SidecarHost` helper are all Farside.

### Connect from Anywhere

Use Farside on mobile data or any Wi-Fi, with no VPN, no account and no port open on your router.

1. Install Rust (see [Requirements](#requirements)). If Farside was installed without it, run `Update.command`, then `AutoRenew.command` or **Update from Mac**.
2. With the iPhone on the Mac's network, open home menu → **Farside App** and turn on **Connect from Anywhere**.

The phone still uses your Wi-Fi or Tailscale when the Mac answers there. If not, it finds the Mac through [iroh](https://iroh.computer), an open source peer-to-peer library, and connects to it directly when both networks allow it. If they don't, as on some mobile networks, the encrypted traffic goes through one of iroh's free public relays. Text is quick there, but a relay passes only about 60 KB a second, so pictures take a few seconds. The relays are iroh's to offer: they come with no guarantee and are meant for personal use.

While it is on, a small program (`SidecarTunnel`) keeps running on the Mac. It uses about 20 MB of memory and 5 GB of internet traffic a month. Turn it off with the same switch, from anywhere; turning it on again needs the Mac's network.

### Which renewal do you need?

| You | Use |
|---|---|
| Most people: your iPhone is near your Mac at least every few days | Nothing more. The Mac's auto-renew (below) does it. |
| Away from your Mac for more than a week | Add **Re-sign on iPhone** (LocalDevVPN and a pairing file). |
| Shipping your own changes to the phone while away | Also add **Update on iPhone** (your own Supabase project). |

## Auto-renew and updates

A free Apple ID signs apps for 7 days. After that, the app stops opening. The auto-renew agent on your Mac prevents that.

- The agent checks at :00 and :30 each hour. If the Mac slept through a check, launchd runs it once when the Mac wakes.
- If the signing ends within 2 days, it renews it, so a renewal happens about every 5 days.
- If a run fails or is skipped, the agent tries again an hour later, until a run succeeds.
- Each renewal:
  1. Takes the last **commit** of this repo, never unsaved edits.
  2. Runs the tests.
  3. Builds the app and gets a new 7-day profile from Apple.
  4. Installs the app over Wi-Fi. Your pairing stays.
  5. Updates the Mac helper to the same version.
- The phone must be on the Mac's network and unlocked at least once since it restarted. If it is not, the agent tries again an hour later.
- Each renewal asks Apple for a new 7-day profile. If Apple returns the same end date, the app still installs, and the agent tries again an hour later.

**To get a new version of Farside:** run `git pull` in the `farside` folder. Then tap **Update from Mac** on the phone, or let the next renewal install it. Once Update on iPhone is set up, it replaces that button: publish the new version instead (next section).

**To ship your own change to your phone:**

1. Commit the change in this repo.
2. On the phone, open Farside → menu → Farside App. It shows "1 update on the Mac" with the commit message.
3. Tap **Update from Mac**. The Mac builds and installs it. In a few minutes Farside closes. Open it again to use the new version.

If you do nothing, the next renewal also installs the latest commit.

Check it from the Mac:

```sh
node Mac/refresh.mjs                 # status: expiry, installed and latest commit
node Mac/refresh.mjs run --force     # renew and update now
tail -f ~/Library/Logs/FarsideRefresh.log
```

To change the iPhone or Apple team, set `FARSIDE_DEVICE=<UDID>` or `FARSIDE_TEAM=<team id>` and run `AutoRenew.command` again.

## Re-sign and update on the iPhone (no Mac needed)

Optional. The iPhone renews and updates Farside itself with your free Apple ID, anywhere with internet. The Mac and the iPhone don't need to be near each other.

**Set up once:**
0. Install Rust from [rustup](https://rustup.rs), run `rustup target add aarch64-apple-ios`, then tap **Update from Mac** once, so your build includes the re-signer.
1. Install **LocalDevVPN** from the App Store. Re-signing needs Wi-Fi.
2. Connect the iPhone to the Mac with a cable and unlock it. Make the pairing file:
   ```sh
   cd Resign && cargo run --release --locked --bin pairfile -- <iPhone UDID> ~/Downloads/farside-pairing.plist
   ```
3. AirDrop the file to the iPhone. In Farside, open ••• → Farside App → **Import Pairing File**. Then delete the file on the Mac; it holds a key the iPhone trusts.
4. For Update on iPhone only: updates come from your own free [Supabase](https://supabase.com) project. Create one, apply `supabase/migrations/` to it (`supabase link --project-ref <ref>` then `supabase db push`), turn off **Allow new users to sign up** (Authentication → Sign In / Providers), and sign in with `supabase login`.
5. For Update on iPhone only: on the Mac, run `FARSIDE_SUPABASE_REF=<ref> node Mac/release.mjs --setup` once. It makes the update account and the update-signing key, both kept in the Mac Keychain, and prints the public key. Paste that key into `publicKey` in `iOS/AppUpdate.swift` and commit, so your phone trusts only your updates. Then install that build once (**Update from Mac**).

**Re-sign on iPhone:** Farside App → **Re-sign on iPhone**. Sign in with your Apple ID and answer the 2FA prompt. **Remember** is on by default and keeps the password in this iPhone's Keychain; turn it off to type it each time. LocalDevVPN switches on, and Farside reinstalls with 7 more days. Your data stays.

**Update on iPhone:**
1. On the Mac, commit the change and publish it: `node Mac/release.mjs 1.3.3 --notes "What changed"`. This updates the Mac helper too.
2. On the iPhone: tap **Farside x.y is ready** on the home screen (or Farside App → **Check for Update**), then **Update on iPhone**. Farside downloads the signed update, checks it, then re-signs and installs it.

Farside picks up its update session by itself the first time it reaches your Mac after pairing, with no tap. After that it works anywhere: it checks for a new build when it opens (at most once an hour), shows **Farside x.y is ready** on the home screen, and the iPhone refreshes its session itself.

What this contacts: Apple, for the sign-in and the certificate, and one of four community anisette servers (`ani.jkcoxson.com`, `ani.stikstore.app`, `ani.npeg.us`, `ani.sidestore.io`), which supply the device data Apple's sign-in needs and see your iPhone's IP address. Farside doesn't send them your password. A second Apple ID keeps this apart from your main account. Update on iPhone also contacts your Supabase project.

Safety: every update is signed with an Ed25519 key that only your Mac has (once you replace the one in this repo, step 5), and Farside checks the signature, size and SHA-256 before it installs anything. The update folder is private to Farside's one account. Re-sign on iPhone makes its own "Farside iPhone" certificate on your Apple ID. A free Apple ID allows only a few, shared with your other sideloaded apps; if you hit the limit, Farside asks which one to revoke.

## Mac commands

Double-click these in `Mac/`. They are one script that acts on its own file name.

| Command | What it does |
|---|---|
| `Install.command` | Installs the helper on the addresses you choose, and shows a pairing code. |
| `Pair.command` | Shows a new pairing code. Use it for a new phone, or after Disconnect. |
| `Repair.command` | Restarts the helper's network listeners, for example after the VPN reconnects. Keeps the pairing. |
| `Update.command` | Copies new helper files. Keeps the pairing, certificate and login agent. |
| `AutoRenew.command` | Turns on auto-renew and installs the app now. |
| `Unpair.command` | Signs out the paired iPhone at once, for example a lost one. |
| `Uninstall.command` | Removes the helper, its login agent and its Keychain identity. |

To turn off auto-renew: `node Mac/refresh.mjs uninstall`. `Uninstall.command` also turns it off.

## Security

**What a paired phone can do:** anyone with your unlocked iPhone, or its access token, can read your Aside sessions, watch the web pages open in Aside, and start new sessions, also with **Full access**, which lets Aside act on your Mac without asking. Treat the phone like the Mac. If you lose it, run `Unpair.command`: its access ends at once. Showing a new pairing code doesn't end it; pairing another phone does.

- The helper answers on port 47518 on private networks (`10.x`, `172.16–31.x`, `192.168.x`, the Personal Hotspot’s `172.20.10.x`, Tailscale `100.64–127.x`), and launchd advertises it there as `_farside._tcp`. Public addresses are dropped before TLS starts. Cafe, hotel and office Wi-Fi are private networks too: devices there can see and reach the port, and could keep it busy, but every request needs this iPhone’s 256-bit access token (or, for pairing, the code on your screen) over TLS with the pinned certificate. To stay off shared Wi-Fi, choose only Tailscale in `Install.command`.
- **Connect from Anywhere** is off until you turn it on. The phone and the Mac then make a key each and exchange the public halves over their existing connection. `SidecarTunnel` accepts only the paired phone's key, passes its bytes to the helper on this Mac and nowhere else, and asks the router for nothing. The certificate check and the access token work as on Wi-Fi, inside iroh's own end-to-end encryption. A relay sees both IP addresses, times and sizes; iroh's public directory lists which relay reaches the Mac's key. Someone who learns that key can find the Mac's network addresses, but can't connect. Pairing and turning it on work only on a private network. `Unpair.command`, pairing another phone and the switch end it within seconds.
- TLS 1.3 with a self-signed certificate. The phone pins its SHA-256 fingerprint. The private key lives in the Mac Keychain.
- Pairing uses a one-time code that ends after three minutes. The phone then holds an access token in its Keychain, only on this device. The Mac stores only its hash.
- Every action that changes something carries a one-time nonce. The helper remembers the last 256, so a replayed recent request does nothing.
- The phone sends prompts, session and model names, and choices from fixed lists. It can't send shell commands or read files outside a session's own. The helper accepts a fixed list of actions and checks each input.
- Private (incognito) sessions and tabs never leave the Mac, also when another session was forked from one.
- Live view shows a page as it looks on the Mac, including anything private on it. The paired phone can watch every normal web tab open in Aside, but no private (incognito) ones and no files or Aside pages. Aside hides the passwords it filled in from pictures. Farside also stops filming a tab during a step that fills in a password or takes a picture, and during every later step of a session that filled one in. It recognizes such a step by its code in Aside's log, so now and then a picture could slip through. It can't see scripts that other tools run through `aside repl` or `aside mcp`: don't watch a tab while one of them signs in there.
- For video, the pictures lie briefly in a temporary folder on the Mac. Farside deletes it when the video ends. The phone saves neither pictures nor video.
- The phone keeps a cache of session titles, previews and your drafts, readable only while it is unlocked. **Disconnect** deletes it. It doesn't delete a pairing file or a remembered Apple ID password for Re-sign on iPhone; deleting Farside removes the pairing file.
- Photos sent from the phone stay in `~/Library/Application Support/SidecarChat/Photos` on the Mac. They can outlast a deleted or temporary session. Removing those copies prevents Farside from redisplaying them. Phone photos appear only in the original session. Forks cannot load them.
- Aside's databases are opened read-only. Farside never writes to them.
- The auto-renew agent takes no input from the phone except "update now", at most once every 10 minutes. It builds only committed code that passes the tests.
- The source folder is trusted. Each renewal runs its committed tests and build as your user, on whatever branch is checked out. After a `git pull`, the new code installs by itself. Never check out someone else's branch or pull request in this folder; use a second clone.

## Develop

```
Farside/
├── iOS/            SwiftUI app (iOS 18)
│   ├── Farside.swift     app entry, pairing, scanner, colors
│   ├── Chats.swift       session list, conversation, composer, model picker
│   ├── Extras.swift      outputs, links, routines, memory search
│   ├── AppUpdates.swift  the Farside App screen: signing, updates
│   ├── AppUpdate.swift   Update on iPhone: signed manifest, download, checks
│   ├── PhoneResign.swift Re-sign on iPhone
│   ├── SessionPhotos.swift  photo selection and preview
│   ├── LiveTabs.swift    Live view: pictures and live video of open pages
│   ├── MacTabs.swift     Mac browser tabs
│   ├── Markdown.swift    replies: headings, lists, tables, code
│   └── API.swift         pinned HTTPS client and data types
├── Mac/            helper and setup
│   ├── bridge.mjs        HTTPS server (launchd socket activation)
│   ├── aside.mjs         actions, through the aside CLI
│   ├── catalog.mjs       read-only reads of Aside's SQLite and files
│   ├── video.mjs         live video: films a tab and sends it to the phone
│   ├── refresh.mjs       auto-renew and update agent
│   ├── remote.mjs        turns Connect from Anywhere on and off
│   ├── release.mjs       publish an update for Update on iPhone
│   ├── setup.mjs         install, pair, update, uninstall
│   ├── Activation.swift  launchd, Keychain and QR helper (SidecarHost)
│   ├── Video.swift       turns the pictures into HEVC video (SidecarVideo)
│   └── Browse.swift      opens a URL in Aside (SidecarBrowse)
├── Resign/         Rust re-signer for Re-sign on iPhone (isideload), built by Xcode for devices; stub.c without Rust
│   └── Tunnel/           Connect from Anywhere (iroh): the Mac's SidecarTunnel, and the phone's end
├── supabase/       the optional private update channel (bucket and access rules)
├── Tests/          node tests, shell checks, Swift client check
├── Brand/          logo and artwork masters
└── project.yml     XcodeGen spec for Farside.xcodeproj
```

- Run the tests: `node --test Tests/*.test.mjs`. Also `sh Tests/activation.test.sh`, `sh Tests/brand.test.sh`, and `cargo test --release -- --ignored` in `Resign/Tunnel/` (it goes through iroh's relays).
- After you change `project.yml`, run `xcodegen generate`.
- In the iOS Simulator (Debug), the welcome screen has **Preview sample chats**. It uses data that lives only in memory, so you can work on the UI without a Mac connection.
- Simulator builds leave the Rust library out. To try Connect from Anywhere there, run `cargo build --release --lib --target aarch64-apple-ios-sim` in `Resign/Tunnel/`, then build with `SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG TUNNEL"` and `OTHER_LDFLAGS="Resign/Tunnel/target/aarch64-apple-ios-sim/release/libfarside_tunnel.a -framework Security -framework SystemConfiguration -framework Network -lresolv"`.
- Bundle ID: `farside.<your team ID>`, or set `FARSIDE_BUNDLE_ID` before `AutoRenew.command`. Helper files: `~/Library/Application Support/SidecarChat/`. Login agents: `local.sidecar.chat.mac` (helper), `local.sidecar.chat.refresh` (auto-renew) and `local.sidecar.chat.remote` (Connect from Anywhere).

## Troubleshooting

| Problem | Fix |
|---|---|
| "Can't reach the paired Mac" | Keep the Mac awake and on the same Wi-Fi, or turn on [Connect from Anywhere](#connect-from-anywhere) while they share one. Then run `Repair.command`. It also picks up a new Wi-Fi address by itself. |
| "Your Mac has a new security certificate" | The helper was installed again. Run `Pair.command` and scan the new code. |
| "Pairing expired" | Run `Pair.command` and scan the new code. |
| Farside does not open | The signing ended. Unlock the phone near the Mac and run `node Mac/refresh.mjs run --force`. |
| Auto-renew says it can't see the iPhone | Unlock the phone, keep it on the Mac's Wi-Fi, and check **Connect via network** in Xcode. |
| "Xcode isn’t ready" | Run `sudo xcode-select -s /Applications/Xcode.app`. Homebrew may have selected the Command Line Tools instead. |
| Auto-renew build failed | Read `~/Library/Logs/FarsideRefresh.log`. It names the step that failed. Fix the code, commit, and tap **Update from Mac**. |
| "Not enough free disk space" | Each build needs at least 8 GB free. Free some space; the agent tries again in an hour. |
| Xcode says the app limit is reached | A free Apple ID can have 3 of your own apps on a phone. Remove one, then run auto-renew again. |
| "Unexpected response. Check that both Farside versions match." | Run `Update.command`, or let auto-renew update both. |

## Credits and license

- Farside is [MIT licensed](LICENSE).
- Re-sign on iPhone uses [isideload](https://github.com/nab138/isideload) and [idevice](https://github.com/jkcoxson/idevice), both MIT licensed.
- Connect from Anywhere uses [iroh](https://github.com/n0-computer/iroh), MIT or Apache 2.0 licensed, and its makers' public relays.
- The launch video's music is "Nowhere Land" by Kevin MacLeod ([incompetech.com](https://incompetech.com)), licensed under [Creative Commons: By Attribution 4.0](http://creativecommons.org/licenses/by/4.0/).
- Aside is a product of its own makers. Farside is not affiliated with or endorsed by them.
