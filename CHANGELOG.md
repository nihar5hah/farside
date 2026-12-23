# Changelog

## 1.6.1

- **Long sessions open faster:** the newest messages show first, and the older ones are added above them right after. Before, a long session could freeze the app for about a second as it opened.

## 1.6

- **Faster:** once Farside is connected, your Mac answers about 15 to 35 times faster when you load the session list or a session. Farside reads the list from Aside's database instead of starting Aside's command for every request, reads only what is new in a session, and sends only what changed. Through Connect from Anywhere, following a long running session takes about a hundredth of the data.

## 1.5

- **Live video:** Live view in full screen is now video, not single pictures: about 8 pictures a second on your Wi-Fi and 4 through Connect from Anywhere. It pauses while Aside fills in a password or takes its own picture.
- **Watch a Tab:** watch any web page open in Aside, also with no session running. It is in the session list's ••• menu.
- **Continue with Another Model:** tap the model's name in a session to go on with another one, in a new session that knows the last messages.

## 1.4

- **Connect from Anywhere:** use Farside on mobile data or any Wi-Fi, with no VPN. Turn it on once in Farside App while the phone is on the Mac's network. The phone and the Mac find each other with [iroh](https://iroh.computer) and connect directly when their networks allow it, else through iroh's free relay, which can't read anything. The Mac opens no port and accepts only your paired phone's key. It is off until you turn it on, and needs Rust on the Mac.
- **Fork:** start a new session from another one. Tap Fork below a reply to continue from that point, or long-press a session. The new session gets the last messages as background; the original stays as it is.

## 1.3.3

- Farside now reaches the Mac over Tailscale. iOS refused the Mac's certificate on Tailscale addresses, so away from the Mac's Wi-Fi the app only said "Can't reach the paired Mac". It still checks for your Mac's exact certificate.

## 1.3.2

- Live view: while a session runs, the conversation shows the web page Aside has open, with a new picture after each step. Tap it to zoom, switch between the session's tabs or open the page on the phone.
- More Liquid Glass on iOS 26 and newer: the filters, Up next, Plan, queue, question, Stop and notices are glass, and messages scroll beneath the composer. Rows and messages stay flat, so scrolling stays light. The header art no longer looks foggy at the top.
- Opening a session again goes to the newest message. It could stop short and show Latest.
- Setup is clearer: AutoRenew.command waits for the first build and shows what failed, says when Xcode isn't selected or the disk is full, and lists the iPhones when several are connected. Install.command names the Wi-Fi address and checks for Aside first. Rust and XcodeGen are optional.
- Security:
  - With only Tailscale chosen, the helper answers on Tailscale alone. New certificates carry no addresses.
  - `Unpair.command` signs out a lost phone.
  - A silent connection can't keep the closing helper alive, and one device can't take every connection.
  - A session forked from a private one never shows the private text.
  - The app switcher hides full-screen views and sheets too, not only the session list and conversation.
  - Copy Details stays on the phone, and previewed files are readable only while it is unlocked.
- Farside App shows Update on iPhone only when you set up an update channel, and then hides Update from Mac. Publishing an update also updates the Mac helper.
- The README says exactly what the helper answers on, what a paired phone can do and which servers Re-sign on iPhone contacts.

## 1.3.1

- Update on iPhone works like Tally's, from anywhere: Farside picks up its update session by itself whenever it reaches your Mac, checks for a new build when it opens (at most once an hour) and shows "Farside x.y is ready" on the home screen. The Farside App screen puts Update on iPhone first; updating from the Mac is the backup.

## 1.3

- Open source: anyone can install Farside for their own Aside. Each Apple team gets its own bundle ID (`farside.<team>`, or `FARSIDE_BUNDLE_ID`), Update on iPhone uses your own Supabase project, and installs from before keep their ID and pairing.
- Reliability:
  - An unreachable Mac fails in 5 seconds, not 45, and the phone reuses one connection to the Mac.
  - The conversation says when the Mac can't be reached instead of counting on. One missed poll no longer flashes a banner.
  - A new Wi-Fi address no longer needs a reinstall, and a new pairing code no longer signs out the paired phone. A reinstalled helper shows "Run Pair.command".
  - A history read error on the Mac no longer replaces the conversation with one message. The Mac caches history reads, so polls of a big session stay fast.
  - Photo uploads on slow links no longer time out. A slow Aside never sends a message twice.
  - Auto-renew checks free disk space first, cleans up after a killed build, rotates its log and names the step that failed.
  - The `aside` CLI, Tailscale and XcodeGen are found in more places.
- Fixes: no dark band when you pull the session list or New session down; no faded second copy of a reply; returning from a subagent or photo keeps your place; a long queue scrolls in its card; the cards above the composer hide while you type; subagent sessions update while they run; stale search results; a live step's details no longer jump to another step; larger tap targets; Delete closes the conversation at once; Share skips empty rows.
- Smoother: the list refreshes by itself when idle (every 10 s, which keeps the Mac helper warm) so sessions and routine runs started on the Mac appear; rows slide into place; a sent message fades in when the Mac confirms it; a haptic when the run you watch finishes; discarding a typed draft asks first.
- The session menu shows the session's permission (Guard or Full access).
- The README no longer promises background notifications: a free Apple ID can't use Apple's push service.

## 1.2

- Sessions and conversations now follow Aside's own task screens:
  - Sessions grouped by Needs your attention, Pinned and date; Working for, question and failure lines; origin icons; Up next; Mac-side search; Archived sessions; notifications and an unread badge.
  - In a conversation: Worked for; error, interrupted, compaction and retry notices; step output and diffs on tap; subagent sessions; queued and steering messages; what a waiting session asks; context use; Branched from / Started by / Routine run of; Copy ID, Archive and Delete.
  - Replies render headings, lists, quotes, tables and code blocks with Copy.
  - New sessions can use Guard or Full access. Running sessions queue by default, as in Aside.
- Finds the Mac by itself on any Wi-Fi they share (Bonjour) and on the iPhone’s Personal Hotspot, so a new network needs no reinstall.
- Re-sign on iPhone and Update on iPhone: the iPhone renews and updates Farside itself with your Apple ID, anywhere with internet. Updates come from your own private Supabase project, signed by your Mac.
- Live steps: what Aside is doing, labeled as in its side panel, open while it works and folded when it finishes.
- The Latest button shows only when you have scrolled away, and new messages never freeze at the bottom.
- The Sessions header can't overlap at any text size. Previews show link text, not raw Markdown.
- Working for Ns timer, send icons for Steer and Queue, haptics, folding of very long prompts, saved drafts, and a sessions list that shows at once.

## 1.1

- Redesigned as a conversation app. Home is your Aside sessions, like a messages app, with the last message of each. New session opens an empty conversation with the composer at the bottom.
- Every session shows the prompts you sent. Routine runs and other child sessions showed nothing before; the Mac helper now reads them where Aside stores them.
- Auto-renew: the Mac keeps the free 7-day signing alive and reinstalls Farside over Wi-Fi (`AutoRenew.command`).
- Updates from the Mac: commit a change, then tap Farside App → Update Now on the phone. The Mac helper updates with it.
- Farside App screen: how long the install keeps opening, the next renewal, and the installed and latest versions.
- A banner warns when the signing will end within 2 days.
- Chat opens at the newest message. A Latest button returns there after you scroll up. Replies no longer pull you down while you read older messages.
- Outputs: preview and share the files a session made.
- Links: cited sources, other sources, session tabs and links in messages.
- Routines: schedule, status, next run and the last run of each routine.
- Tapping a session's model explains how to change it.
- Plan card with Aside's task checklist. The session menu shows thinking effort and speed.
- A paused session says what it waits for on the Mac: an approval, a question, a confirmation or a form.
- Citations show as numbered links instead of raw markup.
- Search Memory: search what Aside remembers.

## 1.0

- Pair an iPhone with the Mac over Wi-Fi or Tailscale, with a pinned certificate.
- Task list with filters, projects, search and grid view.
- Read, follow up, steer, queue and stop tasks. Start new tasks with any model, effort and speed.
- Archive and delete tasks. Add Mac tabs and site skills to a message. Open pages on the Mac.
