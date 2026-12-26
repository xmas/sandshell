# Sandshell — Release Notes

A running log of what changed, newest first. Yes, we actually write these.

## v0.2.77
- **Tabs show what a folder's agents are doing.** Beside the folder's name: a spinner while one is working, an amber dot when one needs you, red when one stopped and blue when one finished while you were in another tab, until you go there. Hover the tab for the words.
- **Full screen fades to black.** In a dark window the desk now fades all the way to black, and the row behind the tabs is black too, without macOS's line under it, so on an OLED display it runs into the edge of the screen.
- **Tabs are whole in full screen, and back in their place after it.** Their tops were cut off and they stopped short of the right edge; out of full screen again, they ran under the traffic lights and over the sidebar's button.
- **Each folder has its own light or dark.** Light, Dark or System, how much its sidebar's rows say, and Keep the sidebar dark in light mode are now in Folder Settings ▸ General, for that folder alone; its canvases, panels and other windows go with it. A folder looks as it did until you pick, and Apply to All there gives every open folder the same. Settings ▸ Appearance keeps light or dark for Sandshell's own windows.
- **Copy on Remote Control's page.** Replies, your messages and code blocks have Copy on your other devices too: point at one with a mouse; on a phone it's on each code block and under each reply.
- **No white rectangle over a full screen window.** It was the hidden window an agent's browser works in, which macOS could bring onto the screen. It can't be seen now, wherever it is.

## v0.2.76
- **Sandboxes on a new Mac start.** sbx only takes kits from Docker's own addresses until you add others, so on most Macs Sandshell's ready-made kits were refused without a word and built there instead, and the beads kit's build needed a host sbx blocks (“Something wicked happened resolving 'deb.debian.org'”). Sandshell now asks before it makes a sandbox: “Download Sandshell’s kits ready-made?” Allow adds only `ghcr.io/xmas/` to the kit sources sbx allows. If you'd rather not, the kits are still built on your Mac, and beads and berg no longer need that host.
- **Shorter window titles.** A folder's window is “Sandshell - Folder” in Mission Control and the Window menu, without the chat's name, so full screen windows' titles no longer run into each other. Its tab has the folder's name; hover it for the chat.
- **The new whale on the Welcome,** as on the app icon.

## v0.2.75
- **Sandboxes start without building kits on your Mac.** Since 0.2.70 Sandshell built its own kits for every new sandbox instead of downloading them ready-made, because the beads kit wasn't published with the others. It was slow, and where sbx's network rules don't let its builder reach the hosts a build needs, the sandbox didn't start (“Something wicked happened resolving 'deb.debian.org'”). They're all published now, and one that can't be reached no longer has the others built too.
- **Dark sidebar in light mode, again.** Settings ▸ Appearance ▸ Sidebar ▸ Keep the sidebar dark in light mode. It went missing in 0.2.70, with the desk.

## v0.2.74
- **Folders as tabs.** Folder windows can be tabs of one window, with macOS's own tab bar: drag one onto another, choose Window ▸ Merge All Windows, or click + in the tab bar to open another folder there. The tabs are beside the traffic lights, between the buttons for the sidebar and Folder Settings, and everything of a folder's is one page below them. ⌃⇥ and ⌃⇧⇥ go from tab to tab, and tabs come back as tabs when Sandshell opens again. Whether new windows open as tabs by themselves follows System Settings ▸ Desktop & Dock ▸ Prefer tabs. An agent's browser keeps working while its tab is behind another.
- **A new whale on the app icon,** on the same blue, with the `>_` still beside it.
- **No more stray dark rectangle in Mission Control.** It was the hidden window a browser works in while it isn't on screen.

## v0.2.73
- **Sandboxes start again after updating sbx.** sbx 0.56 and 0.57 can refuse to build kits over what an older sbx left behind (“Kit storage … ownership cannot be verified”), and then no sandbox with a kit to build could be made. Sandshell clears it where sbx can (0.58), and otherwise says what's wrong and offers Use a New Builder.
- **A sandbox that couldn't start** no longer says the error twice, and its buttons stay in view.
- **Light or dark on the web.** Remote Control's page has a sun or moon at the top of its list of chats. It follows the device until you pick, and remembers your pick in that browser.
- **Twice the colors for a session.** Under each color in the badge's picker is a deeper one, so there are 18 to tell your work apart by. The pencil's shade now fits the badge exactly.
- **Network settings scroll cleanly.** Sandbox names go behind the Host title when you scroll sideways.
- **Put things where you want them.** Drag a chat, canvas or browser from the sidebar, or a canvas or browser by its title, and the desk names each place it can go: left, right, above, below, or in place of what's there. Let go outside to take it off. It's in the same place when you come back to that chat.
- **A shorter View menu.** Just the Chat (⌃⌘0) hides everything else and brings it back, ⌘1–9 show or hide what's open with a chat, and the rest is under Files, Canvas and Arrange. How the sidebar looks and sorts is in Settings ▸ Appearance; the line above the message box is in Settings ▸ General.
- **The browser in full screen**, in a window of its own, as a canvas can be.
- **Pages fit the browser.** A page made for a wider window was cut off, with no way to scroll to the rest. Now it's shrunk to fit and follows the browser's size; ⌘+, ⌘− and ⌘0 or a pinch change it, and at its actual size it scrolls sideways.
- **Folder Settings' tabs are easier to read:** a symbol over each name, and a clear pill on the one you're in.

## v0.2.72
- **No more crash on Esc.** Pressing Esc in a chat that wasn't working could quit Sandshell.
- **Sandboxes keep up with Sandshell.** A sandbox made by an earlier Sandshell is offered a rebuild when its window opens, so its agents get this version's skills and tools (the browser, now); the chats it restored could swallow the question.
- **Keep what you added when a sandbox is rebuilt.** Before any rebuild Sandshell asks about, it looks for what was installed in the sandbox and which hosts you allowed or blocked for it alone, and offers Keep as Kit & Rebuild, so the new one has it all again. Kits kept this way work with sbx’s current kit format (since sbx 0.51 the ones it wrote were refused), and keeping again adds to what was kept before.
- **Sidebar colors look like the ones you pick.** Bright themes were all greyed down to a similar tone (Cosmic was brown); they keep their color now, as light as the text on them allows, and the previews show what the window will have.
- **Sandboxes ask before reaching a new host, and you see it.** A request for a host no rule allows used to fail quietly, and agents gave up. Now the chat in that sandbox shows a card (block it, allow it, or allow it for an hour, in that sandbox or in all of them), the sidebar and the menu bar count what’s waiting in every sandbox, a notification comes while Sandshell is in the background, and Window ▸ Network Requests (⌥⌘K) lists them all. Block in All Sandboxes stops a host such as a telemetry service in every sandbox at once.
- **Agents ask for the browser above their chat**, not only in the browser beside it: the question was easy to miss, and agents gave up.
- **One canvas per board.** A board with several pages was a row and a pane for each page; now it’s one row and one canvas, with arrows and a menu at its top to go from page to page (or All Pages). Agents keep a chat’s designs on one board, starting another only when you ask or the subject changes entirely.
- **A canvas opened from a link fits what it names**, instead of a speck in the middle.
- **A chat is a row under its session's name.** The name is now a heading that folds; under it are Chat, with what it's doing ("Working · 3/6"), its canvases and browsers, and Files. What's open is bold and the rest is dimmed, like read and unread mail; one row is filled, the one you're in. On the line beside them a blue dot marks what changed since you were last there, with when, and a spinner marks what the agent is working on. A small map shows where each open one is. Open… is the + on the name.
- **Every sandbox’s network rules in one place.** Settings ▸ Network is a grid: a row for each host, a column for all sandboxes and one for each, saying what’s allowed, blocked or asked about, and how many times it was called. Click a cell to allow it, allow it for an hour, block it or remove the rule; Add Rule… takes any host, or everything under one.
- **Give a session its own icon.** Point at a session's badge in the sidebar and click the pencil: pick a color, and a symbol, a letter, a number or an emoji. Any session can have a color now, not only ones with a canvas, and the canvas button is gone from the title bar (canvases are rows in the sidebar; New Canvas is under a session's +).
- **Both sides' switches are at the top of the sidebar:** one hides the sidebar, the other shows or hides Folder Settings (also in the folder's menu). Files is a row under each chat, and the This Mac / Sandbox mark can be read on every sidebar color.
- **Sessions stay where you put them.** The sidebar no longer moves a session when it works, finishes or needs you: drag them into the order you like, and new ones go on top. For the old behavior, choose View ▸ Sort Sessions by Activity.
- **A turn you stopped says so.** It leaves a quiet “You stopped this turn”. Opened again, a chat showed Claude's own “[Request interrupted by user]” as a message of yours, and one stopped in another app could look like it was still working.
- **The message box's hint stays on one line**, ending in “…” when the chat is narrow. Its second line used to show cut in half.
- **Rounded corners in full screen.** A window filling the display has black rounded corners, instead of square ones at its edge. Settings ▸ Appearance turns them off.
- **Your Claude account by name.** The sidebar shows the email your sandboxes are signed in as, not "Claude · sbx's sign-in".
- **The pictures you sent stay pictures.** A pasted one could show as just its name, and they vanished when a chat was opened again.
- **See what a chat is for.** A line above the message box says what you're working on in it. Click it to edit, and it stays as you wrote it until you unlock it; the clock has what the chat was on before, and ✕ hides it. Claude writes it, for about 1–2¢ a turn or a little of your plan's limit, so it's off when you update: turn it on in Settings ▸ General or the View menu.
- **The context ring has the account, model and effort.** Click it to see who you're signed in as and to pick them there. In a narrow chat the model leaves the bar and is only there.
- **The Welcome sets up sandboxes for you.** It can install Homebrew and sbx and sign you in to Docker, and Start Chatting can open in a folder.
- **An agent's browser never searches the web for an address it got wrong**, or sends a file's path to a search engine.
- **Background tasks an agent stopped itself** no longer count as running.
- **The approval mode is under the message box.** Auto, Plan and the rest have their own control beside the model, instead of being at the end of its menu, so you can see how a chat is set and change it there; on Remote Control too.
- **⌘F finds in the chat**, wherever the keyboard is in the window: every match is marked, "3 of 12" says where you are, and ⌘G and ⇧⌘G (or ↩ and ⇧↩) go from one to the next, unfolding long messages and thinking on the way. It used to work only from the message box, and stopped listening after a letter. ⇧⌘F still searches every conversation.
- **Pictures open large.** Click a picture in a chat to see it as big as the window; Esc or ✕ closes it.
- **The chat stays at its end** while pictures load, instead of stopping short.
- **A roomier build log** while a sandbox is made or rebuilt.
- **Remote Control over Tailscale reaches the Mac when its name won't.** A browser that couldn't look up the Mac's tailnet name (MagicDNS off, or Chrome's Secure DNS) got "This site can't be reached". The chat's address now offers the Mac's Tailscale IP too: pick it under the network if the name doesn't open.
- **Remote Control's composer looks like the window's.** On your phone or another computer, the message box is the window's pill with Send/Stop inside, and under it `+`, one chooser for the model and approvals, and the context ring. With Claude, pick its model and effort there, as in the window; the ring shows what the conversation has cost.
- **Your folders' colors on Remote Control.** The list of chats wears the open chat's folder color, as the sidebar does; each chat has a tile in its own, and Send is filled with it.
- **Type on your phone as you do on the Mac.** Remote Control's message box completes `/` commands and `@` files, brings back what you sent with ↑, offers the suggested next message, and says where a `!` command will run. A message you've started is there on your other devices and in the window, and sending while another app is working in the conversation asks first.
- **Answer everything from your phone.** Remote Control shows an agent’s questions in full (what each choice means, previews, defaults), and the cards the Mac shows: a host its sandbox can’t reach, a refused sign-in with Send Again, the plan it’s working through, messages waiting for the turn (Edit or remove them), why a chat didn’t start, and Reconnect. Letting agents use a browser, and allowing a host for every sandbox, stay on the Mac. A sign-in link you open on your phone no longer opens on the Mac too.
- **Choose Folder… is always in the Open palette**, for any folder on your Mac.
- **Notices read from the left**, an answered question's choices each on a line.

## v0.2.71
- **Older sandboxes get the browser.** A sandbox made before 0.2.70 had no browser, so an agent asked to test a page drew it on a canvas instead. Opening its window now asks to rebuild it with Sandshell's new kit; Not Now keeps it as it is. And when you ask to test or check a page, agents reach for the browser, not a canvas.
- **A simpler sidebar with one account.** The account tiles only appear once a folder has two accounts. With one, the folder's name has the account's email under it and where it runs (Sandbox or This Mac); click it for its menu. Add Account, Terminal on This Mac and Status Debug are back in the sidebar's footer.

## v0.2.70 — "On the Desk"
- **A chat and its apps are cards on a desk.** A window's chat, canvases, browsers and Files sit side by side as cards, with the sidebar's color fading out behind them. The app your agent is using has a soft light behind it and a tinted title bar that says who's using it. Drag anywhere in the gap between cards to resize them.
- **Arrange them your way.** The little map on an app's title bar, or on its row in the sidebar, has the layouts: beside, above or below the chat, equal columns, a grid, or one app large — each shown as a small picture.
- **Apps live under their chat.** Each chat lists its canvases, browsers and Files under it in the sidebar, and keeps them listed while you're in another chat. Open… adds a New Canvas or New Browser; Hide Apps and Show Apps put them all away and bring the same ones back.
- **A browser your agent can drive.** Claude and Codex can open a web page beside the chat, read it, click, type and take pictures while you watch — and you can take over any time. It asks you once per folder, keeps its own cookies, and from a sandbox it can't reach your home network or your Mac's other servers. Sandboxes made before this need a rebuild to get it; chats on this Mac can't open local servers in it yet.
- **Several Claude accounts in one window.** Use a folder's chats in a sandbox, on this Mac, or on this Mac with another Claude account, and switch with the tiles at the window's left edge. Add Account is at the bottom of them. The folder is the sidebar's title, with the account under it, and a chat can be moved from one to another with its conversation.
- **Clearer sign-in.** When Claude refuses your sign-in, a card over the composer says which account it is, with Sign In… and Send Again. Before a terminal in a sandbox opens, Sandshell asks about trusting the folder and says what that means there. The composer's menu shows who the chat is signed in as.
- **Xcode for your sandboxes, if you allow it.** With Xcode registered with sbx, Sandshell asks once per folder whether its sandboxes may use it to build and test on your Mac.
- **Beads, with its skill.** Before a new sandbox is made, Sandshell offers the beads issue tracker, and now whichever agent runs there is taught how to use it.
- **Sandboxes made together no longer break each other.** Kits build one at a time, and a stuck builder is replaced.
- **Commands in replies have Copy and Run.** Hover a `!` or `&` command in a reply: Run puts it in the composer, ready for Return.
- **Share a paired device's link again.** Open Again… on a Remote Control device shows its QR code, with AirDrop and Copy.
- **While a chat starts, it says so.** The composer reads "Starting Claude…" until you can type.
- **Small fixes.** Question cards no longer cover the composer; selecting a line of code selects just that line; a long first turn gets its title sooner; no more pale line beside the sidebar in dark mode; canvas links in chat have a palette icon.

## v0.2.69 — "On This Mac"
- **Chat without a sandbox.** A folder's Claude chats can now run right on your Mac — no Docker, no sbx: Settings ▸ General ▸ This Folder ▸ Agents run ▸ On this Mac. They use your own Claude sign-in and run as you, so a Mac chat says so with an amber "Mac" chip. Terminal sessions run in your login shell there too.
- **A quicker first launch.** Sandshell asks one question: Start chatting (on this Mac, nothing to set up) or Set up sandboxes. Setting a folder up is one sheet instead of four steps.
- **The Open palette.** ⌘O and ⌥⌘N open one Spotlight-style box: folders you've used, how each runs, or any path on disk.
- **The Chats window.** Window ▸ Chats (⌥⌘C) is for chats that don't belong to a folder: each gets a scratch folder of its own, kept only if something was made in it.
- **More ways in.** `sandshell chat "prompt"` starts a chat from Terminal, and the `sandshell` command and `sandshell://` links can choose how a folder runs and start a chat with a prompt typed in (running a folder on your Mac from a link asks you first).
- **When a chat won't start, it says why.** After 8 seconds, or if it fails, a card above the composer shows each step of the start with its time, what the agent and sbx said, and — if the sandbox isn't letting new sessions in — what to do. Copy Details and Show Log are right there.
- **No more "Default".** The model and effort show what Claude actually uses ("Opus 5.5 · Medium"), and the menu's Default rows say what they are.
- **Canvas links in chat.** When Claude puts designs on a canvas it now links them in its reply; click one to open that page or design beside the chat. The canvas's page menu shows when each page last changed, marks the ones being worked on, and can sort by newest. A chat's Canvas button opens the board it drew on.
- **Reading a chat is easier.** A chat at its end stays at its end as pasted pictures load and long replies stream, and Copy / Fork sit above the reply instead of over its first line.
- **Remote Control is snappier.** Your message shows on your phone the moment you send it and is never sent twice; a Needs You list at the top answers every chat's permission or question without opening it; and Show Earlier loads more of a long chat.

## v0.2.68 — "Picture This"
- **See the images you paste.** An image you paste or drop into a chat shows as a small picture above what you're typing, instead of just its name — click it for Quick Look. Once sent, the message shows its pictures too, here and on Remote Control devices.

## v0.2.67 — "Light Touch"
- **Long chats open fast.** A chat opens at its latest 300 messages, with a button to show the earlier ones; Find and Print include them all.
- **Streaming is lighter.** A reply being written sends and draws only what's new each moment, not the whole reply again.
- **Typing in the editor stays smooth.** Code is colored once you pause, without holding up the window, even in big files.
- **Finding files keeps up.** @ completion, Open Quickly and the Files filter search in the background, and a folder's file list refreshes without making you wait.
- **The Files sidebar redraws only what changed**, with icons looked up once per kind of file.
- **Big canvases use less memory.** Only a few pages scrolled out of view stay loaded; the rest show their pictures and load again when you come back.
- **Fewer background processes.** Windows share one check of your sandboxes, and terminals check on their agent without starting a process each time.

## v0.2.66 — "Pages"
- **A canvas has pages.** A canvas is now organized as Canvas › Page › Design › Screen: a page for each question you're working on, a design for each option (A, B, C…), and each design's states or steps as its screens (A1, A2…). You see one page at a time: its name on top, each design of several screens in a row of its own under a heading. Beside the chat, the canvas's title says which page (**Canvas · Connections ▾**); click it for the others, or All Pages.
- **Get around a canvas.** ‹ › and ⌘] ⌘[ step through a page's screens, ↑ ↓ jump from design to design, ⌥⌘] ⌥⌘[ change page, and ⌘↑ shows All Pages: a card of pictures for each page, opening instantly. The menu at the canvas's bottom left lists this page's designs and screens and the other pages; View ▸ Go To has every page, design and screen.
- **Your canvases are ready for it.** Claude now designs on pages. Canvases made before open as pages too, sorted by their titles, and keep their layout.
- **Quieter when you're not looking.** Sandshell does much less in the background: open chats no longer re-run git every few seconds; the Files pane only refreshes what changed (and nothing while it's hidden); terminals, title bars and sandbox checks ask less often, and less still while Sandshell isn't in front.
- **Smoother chats.** A long chat no longer re-reads its whole conversation for the cost readout on every update, chats you can't see don't redraw while they stream, and long tool output and images arrive without stalling.
- **Lighter canvases.** Artboards scrolled out of view stop drawing (an animated page kept the Mac busy), and only reload when you come back to them.

## v0.2.65 — "Open Wide"
- **Big canvases open right away.** Opening a canvas with dozens of artboards could freeze Sandshell for minutes. Every artboard started its own web page engine as soon as the canvas opened, even the ones out of view. Now an artboard starts one only when its page loads, and every canvas and chat in Sandshell shares a single engine.
- **A canvas waits until it's placed.** Opening a canvas no longer loads pages for the corner it starts at before it zooms to fit; only the artboards you end up seeing load.

## v0.2.64 — "Light Canvas"
- **Big canvases open quickly, and stay steady.** A canvas with dozens of artboards used to load every page at once, a separate web session each, which was slow and could bring Sandshell down. Now only the artboards you can see load, a few at a time, and each one leaves a small picture so the canvas shows everything at once the next time you open it. Zoomed far out, artboards stay pictures until you zoom in or click one.
- **Find your way around a canvas.** The bar at the canvas's bottom left (blank white before — fixed) steps through the artboards with ‹ and ›, and its label is a menu of every artboard. The View menu has Next Artboard (⌘]), Previous Artboard (⌘[) and Go to Artboard ▸ for the canvas you're looking at.

## v0.2.63 — "Paired Up"
- **A chat and its canvas share one title bar.** Side by side, the canvas's half says "Canvas · 3 artboards" and has two plain buttons: **Fullscreen Canvas** and **Hide Canvas**, which puts away just the canvas (the old ✕ could close both). No more second name like "Design 6", no repeated branch, no link knob between them.
- **Step through a canvas.** ‹ and › at the canvas's bottom left go through the artboards in order, saying which one you're on; ⌘[ and ⌘] do it from the keyboard (← and → too once you've clicked the canvas). The magnifier shows the whole canvas again.
- **See what a sandbox rebuild is doing.** While a sandbox is made or rebuilt, its steps are listed beside sbx's output: what's done, what's under way and what's left, with times. Everything sbx printed is still there, set to be read: values lined up, long digests shortened, the image's layers as one line, finished steps folded away. Show Raw Output has it exactly as printed, and Copy Log copies it.
- **Designs you can point at.** Claude now labels every design option it puts on a canvas (A, B, C, or 1, 2, 3, also shown on the page) so you can say "go with B", keeps each question you're working on in its own area of the canvas, and puts the artboards in the order you'll step through them. New and rebuilt sandboxes get this.
- **Remote Control devices can pair again.** Pairing a phone or another computer failed with "Couldn't reach the Mac" — by code, QR code or AirDrop — and a device paired before couldn't send a message, stop a turn or answer a permission. A mix-up in the web page sent its requests nowhere; they reach the Mac again.
- **The pairing link opens the Mac's address.** A QR code or AirDropped link now lands on the plain address (like `http://your-mac.local:47820/`), not on `/pair`, and pairs from there.
- **Remote Control holds up better.** A permission or question card no longer vanishes when your phone reconnects, a tool you open stays open while it runs, a chat you share again (or open before it's shared) shows its whole conversation, and Remote Control restarts by itself if it stops after the Mac sleeps.
- **Closing things lets go of them.** A session closed mid-turn no longer keeps the Mac awake; a chat's `!` and `&` commands stop when the chat closes, and a command that prints a flood of output no longer freezes the window; a board you put away stops reloading; and a closed window stops working in the background.
- **Fewer hangs.** A chat notices when its agent has gone, even when the sandbox keeps its connection open; sending a message with large pasted images no longer freezes the window; Sandshell can't hang at launch on a slow or noisy shell setup; and searching file contents in Files runs one search at a time instead of piling them up.
- **Safer with what agents write.** Files an agent leaves for Sandshell (notifications, status, boards) are read only if they're small, ordinary files — a sandbox can no longer freeze the app with a link to something endless on the Mac.

## v0.2.62 — "Safe Click"
- **Terminal links can't run anything on your Mac.** ⌘-clicking a file in a terminal now opens it in the Files editor beside it, the way a chat's file links do, instead of in its default app. A link's text doesn't have to match where it goes, so an agent could print "README.md" pointing at a script it wrote, and the click would have run that script outside the sandbox. Folders and apps are shown in Finder, and web links still open in your browser. A selected path's Open does the same; Open With… still lets you pick an app yourself.

## v0.2.61 — "Clear Sign"
- **A workspace's own Claude account, explained properly.** When sbx's Claude credential for every sandbox overrides the account's own sign-in, the setting and the chat now say exactly what to do: give that sandbox its own Anthropic API key (with the command to run), or remove the shared credential so `/login` in the sandbox counts. Before, they gave the command but not what to paste into it.
- **Send with AirDrop finishes what it starts.** Remote Control ▸ Devices no longer leaves a pairing link stuck at "Waiting…": it follows the transfer to the end, says why a send failed, and tells you when AirDrop is off instead of doing nothing.

## v0.2.60 — "Quiet Pair"
- **Design is in the title bar.** The palette button next to Chat | Terminal turns a session into a design, then shows or puts away its board — up with the pane's other controls instead of under the composer. It's grey until the session is a design, then in its color, lightly filled while the board shows.
- **A chat and its board, more quietly.** Side by side, their title bars now share a slight shade instead of a colored band. Color stays in the small marks: the session's palette, the board's, and the link between them.

## v0.2.59 — "Side by Side"
- **Design sessions wear a color.** A chat with a board gets its own color — teal, violet, blue, pink or green — and its sidebar icon becomes a palette in that color. Change it from the row's menu (Board Color). Other sessions keep their agent's icon: no more palette on every row.
- **You can see Claude drawing.** While Claude writes to a board, its palette pulses in the sidebar.
- **A chat and its board read as one.** Side by side, their title bars share the session's color, and a link sits where they meet; it pulses, with a light running down the divider, while Claude draws. The board's ✕ closes both.
- **Design, from the composer.** The new Design button next to + gives a chat a board of its own, beside it. After that it shows or puts away the board, and a board you put away stays away when you come back to the chat. Hover a design session in the sidebar for Board ↗ to jump to it.
- **The board, in the chat.** With the board put away, each turn that drew on it shows a strip of those artboards in the chat. Click one to open the board on it.

## v0.2.58 — "Your Turn"
- **Run a command yourself from the chat.** Start a line with `!` to run it in the session's sandbox, or with `&` to run it on your Mac, in the session's folder, as you. The output appears in the chat as it runs, and the agent sees it with your next message. `&` asks once before its first use, and works only in Sandshell's window, never from Remote Control.
- **A log of what you ran.** Help ▸ Show Command Log lists every `!` and `&` command: when, where, in which folder, and how it ended. It's kept on the Mac, out of reach of every sandbox.
- **Claude chats know about it.** When something has to happen on your Mac (Xcode, `brew`, `git push`, `sbx`), a Claude chat gives you an `&…` line to run instead of sending you to a terminal. New sandboxes get this; rebuild an existing one to add it.
- **A Claude account just for a workspace's sandboxes.** Settings ▸ Sandboxes ▸ Claude account ▸ New Account… gives the workspace's sandboxes their own Claude sign-in, kept apart from the Mac's. Rebuild, then `/login` in a session. Useful when the Mac's own Claude is managed for you. If sbx holds a Claude credential for every sandbox, it overrides the account's sign-in: the setting and the chat tell you, and how to give that sandbox its own.

## v0.2.57 — "One Knob"
- **Three controls under the composer.** + attaches files, mentions a file and opens the chat's MCP servers (MCP shows on the bar on its own only while a server isn't working). One chooser — "Opus 5.5 · High" — holds the model, the effort and the approval mode, each a section of its menu. And a ring for the context window: green, orange past 70 %, red past 90 %; hover it for the percentage and the cost, click it for Session details.

## v0.2.56 — "At a Glance"
- **Sidebar cards say more.** Each session shows what you sent it lately, in quotes, newest first. While it works, the steps of its plan around where it is: the last one done, the one it's on, the next. While it needs you, what it's asking ("Allow `swift test`?", or the question itself). Cards grow and shrink with what they have to say; sessions remember their last three prompts across relaunches.
- **Groups in the sidebar.** Needs you, Working and Earlier, each with its count, whenever sessions fall into more than one.
- **Open Designer.** What was Show Board is now Open Designer, in the pane's ⋯, on a session's row and in its menu. A designer pane always has its Open in Full Screen Window button on its bar.
- **The Markdown preview's font is yours to pick.** It stays New York; Settings ▸ Editor ▸ Markdown Preview offers the system font or any other.

## v0.2.55 — "Low Tide"
- **One set of type sizes.** Everything in the window and the chat now uses three sizes: small for status and code, one for controls and names, and a slightly larger one for chat text. Titles are bold, not bigger. Replies are in the system font; New York is still a choice in Settings ▸ Editor ▸ Chat.
- **More room: no toolbar.** Each pane's bar is now the window's title bar: drag it to move the window, double-click it to zoom. Panes sit edge to edge with a thin line between them, and every bar names what its pane shows.
- **A quieter pane bar.** The session's name and its branch, Chat | Terminal, and ⋯ for the rest: Show Board, Remote Control, Stop and Restart, the sandbox, Open in Finder, Split Right and Down, Close. The Remote Control antenna shows while it's on, Close while the window has several panes.
- **The sandbox in the sidebar.** A small cube beside + shows the focused session's sandbox: blue running, orange building, red failed, grey stopped. Click it for Inspect, Folder Access, Start/Stop, Restart and Rebuild.
- **Files' button is at the window's top-right corner**, on the pane bar there. Hide Sidebar is in the sidebar's top row; with the sidebar hidden, Show Sidebar sits next to the window's buttons.
- **A new empty chat.** A tide line instead of the sea of creatures, stirred where the pointer moves. Under it: where the agent works (the folder and how it's shared, the branch, the sandbox) and, for your first few chats, tips.

## v0.2.54 — "Fold Here"
- **Long messages of yours start folded.** Paste a log or a crash report and the chat shows its first few lines, with **More** to see it all and **Less** to fold it again. Copy, find and print still get the whole message.
- **Question cards work on your phone again.** Since 0.2.52 their buttons (Submit, Skip, Done, Cancel) had no label and did nothing under Remote Control.

## v0.2.53 — "Not Busy"
- **An idle session no longer shows as Working.** When Claude Code compacts a quiet conversation on its own, or you run `/model`, `/compact` or a `!` command in a terminal session, the sidebar went to Working with its timer running until your next message. It now stays as it was, and a compaction's summary no longer names the session or shows up in a chat as something you said.

## v0.2.52 — "While You Were Out"
- **Chat text stays put.** The conversation is now drawn by the same web page Remote Control uses, inside the chat. Resizing the window, or a long reply streaming in, could leave text invisible; that drawing code is gone. The chat box, model and effort choosers, permission and question cards stay as they were. File paths that exist still open in Files, replies still have Copy and Fork, code blocks have their own Copy, a turn's changed files still have Undo, and a run of tool calls is one quiet line ("Ran 2 commands and read a file") that opens to the calls.
- **Chats keep running after you quit.** A Claude or Codex turn in progress finishes in its sandbox when Sandshell quits or its window closes, and the chat picks up where it is when you're back, including a question it asked meanwhile. An idle chat stops as before. A sandbox needs rebuilding once to get this (Settings ▸ Sandboxes ▸ Rebuild); until then chats stop on quit as before. Turn it off in Settings ▸ General ▸ While You're Away.
- **Sandshell in the menu bar.** One icon shows what needs you, what's working and what finished, across all your windows; pick a session to go to it. It also has Keep Mac Awake. Hide it from its menu or in Settings.
- **The Mac stays awake for a turn left running** after you quit, and, if you turn it on, while Remote Control is on and the Mac is plugged in.
- **Agents can tell you things.** In a rebuilt sandbox, `sandshell-notify "The build passed"` from any agent or terminal shows a Mac notification (click it to open the session), and a banner on devices following the chat with Remote Control. Claude chats know about it, so "tell me when the tests pass" works.
- **Review comments in Files.** Click a line number in a diff to comment on it: ↩ sends it to the session's agent as before, ⌥↩ adds it to a review instead. Commented lines are marked, and the review goes as one message (⌘↩).
- **Remote Control:** runs of tool calls are one line on your phone too, tables render in every shape replies use, and a phone that misses an update catches up instead of showing the chat wrong.

## v0.2.51 — "Night Shift"
- **Replies in serif.** The agent's replies now read in New York, and what you write stays sans-serif. Settings ▸ Editor has a Chat section to change either one to any font you have.
- **Your terminal looks like your Ghostty.** If you use Ghostty and haven't picked a terminal palette here, Sandshell uses your Ghostty theme and colors, light and dark. Settings ▸ Terminal still lets you choose another.
- **Sandshell keeps your Mac awake while agents work.** A long turn or background task can finish overnight. Turn it off under Sandshell ▸ Keep Mac Awake While Agents Work. The display can still sleep, and a closed lid still sleeps the Mac unless it's on power with an external display.
- **Changing the chat's text size no longer blanks the chat.** ⌘+ and ⌘− could leave all the text invisible.
- **Calmer dark mode.** The header is a quiet tone instead of a saturated color, and the Copy button no longer turns into a white block.
- **Readable sidebars on every theme.** Text on bright sidebar colors was hard to read. It now picks whichever color actually reads.
- **The send button wears your sidebar color.**
- **Running background tasks show as running** on the row under their session.

## v0.2.50 — "Note to Self"
- **What you type is kept until it's sent.** The chat box saves as you type, for each session, and puts your text back after a reload, a reconnect, a sandbox that doesn't come up or quitting the app. Messages waiting to send come back too, and so does one that failed before any reply. Pasted images don't survive quitting.
- **Getting back to a design session's board.** A palette icon on the session's sidebar row and in its title strip, and Show Board when you right-click the row, bring the board back beside the chat. View ▸ Open Board now opens beside a session too, instead of replacing it.
- **Notes on a Canvas board.** ⌥-click an artboard, or right-click ▸ Add Note, and say what to change. Notes collect as numbered pins, then **Send to Chat** gives the agent one message naming each artboard and the element you pointed at, with a marked screenshot.
- **Chat text has its own size.** ⌘+ / ⌘− / ⌘0 size the chat while you're in one, so it can go big for a screen share without touching your editor or terminals. Anywhere else they size those, as before. ⌥⌘+ / ⌥⌘− / ⌥⌘0 (View ▸ Make Chat Text Bigger, Make Chat Text Smaller, Chat Actual Size) size the chat from anywhere.
- **Compact Session in Session details.** The ⓘ readout under the composer now has the button too.
- **Copying pulses.** What you copy deepens its own background and eases back, instead of flashing a separate box. A reply, which has no background, takes the tint of your messages for a moment.
- **No more guessing in the chat box.** macOS's predictions, word completions and autocorrect are off there. `/`, `@` and Tab work as before.
- **Thinking is easier to read.** Its text is a darker gray.
- **Rebuilding a sandbox from Settings keeps its kits.** It used to bring the sandbox back with none.
- **`sandshell://` links ask first.** A link that would give sandboxes a new folder, a new mount or read-write access now shows you what it wants. Any web page or document can send one of these links.
- **Blank chat replies, again.** A streaming reply could keep the repair from running until its turn ended, and a chat that was hidden missed it altogether. Neither happens now. This may not be the last word: tell us if you still see one.
- **berg kit:** it gets its hub and sign-in however it was added, including from a folder or Sandshell's own git repository (and only that repository), says so in the kit's status when it can't install berg, and installs bd 1.3.4. A kit with no start-up step now reads "no start-up step", not an orange "not run".

## v0.2.49 — "Smooth Operator"
- **Auto-scroll eases in and out.** Following a reply used to jump to the end with each chunk. Now the view gathers speed, slows as it arrives, and a streaming reply is one continuous motion. Scrolling up stops it at once and leaves the view where you put it. With Reduce Motion on, it goes straight to the end.
- **Another fix for blank chat replies.** A reply could be in the chat, laid out and normally colored, with nothing painted, and no check could see it. Now whenever a chat's text settles, what's on screen is rebuilt and repainted. It takes a couple of milliseconds and moves nothing.
- Sandshell's published kits are now signed, but `sbx kit verify` doesn't find the signatures on ghcr.io yet. The kits work as usual.

## v0.2.48 — "Hands Free"
- **Text size, the Mac way.** ⌘+ / ⌘− / ⌘0 (View ▸ Make Text Bigger, Make Text Smaller, Actual Size) resize what you read and write: chats, the composer, the Files editor and Markdown preview, and terminals. The sidebar, toolbar and pane strips stay as they are. One size for the app, kept across launches. ⌘0 used to bring up the Sandshell window; it's Actual Size now.
- **Messages sent while Claude works are read right away.** Instead of waiting in a queue for the turn to end, your message goes into the running turn, shown in the chat at once, as in Claude Code. If the turn ends just as you send it, it starts a new one. Codex and Gemini still queue.
- **A board in its own window:** Open in Full Screen Window on a board pane's strip (or hold ⌥ in View ▸ Open Board) shows the same live board full screen, while the chat carries on in the workspace window.
- **Panning a zoomed board works over the artboards.** The pages took your scroll, so a zoomed-in board only panned with the pointer over empty space. Now scrolling anywhere pans, diagonally too; ⌥-scroll scrolls a page itself; dragging empty space pans; and you can pan past the board's edges.
- **Blank chat replies repair themselves in more cases.** The check that redraws a reply left undrawn missed text that had never been laid out, and its repair skipped the views that do the drawing. Both are fixed.
- **berg kit (new):** add `berg` from Settings ▸ Kits to give a sandbox bd and berg, signed in to the hub your Mac's berg uses, with commits made as you. Your berg token stays on the Mac: sbx's proxy adds it to requests to the hub, and the sandbox only ever sees a placeholder. The hub needs Iceberg's token download route for berg to install.
- **The kit browser finds Sandshell's kits** alongside Docker Hub's, and its filter searches both. Sandshell's published kits are now signed, so `sbx kit verify` can check them.

## v0.2.47 — "Steady Hand"
- **The Files editor holds still.** In a long file with wrapped lines, typing or clicking could make the text jump by dozens of lines: the editor recolored the whole file after every keystroke, and macOS re-measured the document. It now recolors only what changed and keeps the line at the top of the view in place.
- **Settings ▸ Editor:** font size, wrap lines, syntax coloring, highlight the current line (on by default), a page guide, line numbers and change bars, tab width, indent with spaces or tabs, keep indentation on Return, and on save remove trailing spaces and end with a line break. They apply to every folder, and open editors follow as you change them.
- **The MCP panel copes with lots of servers.** Servers are grouped by where they come from (the project, `~/.claude.json`, plugins, claude.ai), problems first, one line each (click one for details, Reconnect, Turn On/Off). A filter appears past 8 servers, and each group's menu can turn off all its servers that aren't connected, or turn them all off or on. The composer's MCP button goes red only for real failures, not for connectors waiting for you to sign in or ones you've turned off.
- **A session named after a long pasted prompt reads on one line** in the sidebar. A prompt with many lines made the row go blank.

## v0.2.46 — "Tidy Up"
- **Finished subagents tidy themselves away.** Once a subagent's turn has really ended, its row leaves the sidebar. A workflow's row goes once all its agents are done. Failed ones stay, and so do ones that have only gone quiet. The subagents row still counts them: right-click it for **Show Finished** or **Hide Finished**. Opening a group whose subagents are all finished shows them.
- **Sandshell's kits come prebuilt.** Each release's chat kits are built once on GitHub and published to ghcr.io/xmas, so a new sandbox no longer builds them on your Mac. If ghcr.io can't be reached, the bundled copy is built as before.

## v0.2.45 — "Old Kits, New Tricks"
- **Older-format kits no longer stop sandboxes cold.** sbx 0.51 won't put a v1/v2 kit in a sandbox beside v3 kits. Sandshell now checks each kit's format before building:
  - Docker's own kits still on an old name move to their v3 versions by themselves (e.g. `claude-sbx-statusline-kit` → `claude-sbx-statusline`).
  - Any other old-format kit stops the launch before sbx runs, with a message naming the kit and a **Turn Off** button that removes it from the workspace and starts the session.
  - Adding an old-format kit in Settings ▸ Kits now warns you.

## v0.2.44 — "By Design"
- **New Design Session** (File ▸ New Design Session, ⇧⌥⌘N, or + ▸ New Design Session): a Claude chat with a new Canvas board of its own open beside it. The agent is told the board is its to work on, so describe what you want and watch the artboards appear. Selecting the session again brings its board back beside it.
- **Copy a tool call:** hover a tool's card (open a "Used 3 tools" line) and its Copy takes the tool's title, input and whole output — not just the lines the card shows. Right-click has Copy Tool Call.

## v0.2.43 — "Canvas"
- **Canvas (first look):** a board the agent writes under `.sandshell/canvas/<board>/` — a `board.json` and a page per screen — opens in a pane (View ▸ Open Board) with its screens side by side as artboards, zoomed to fit; pinch or scroll to move around. Pages reload as the agent edits them, and new artboards appear as it adds them.
- **Claude knows how to use the Canvas.** Sandshell's Claude chats load a small Sandshell plugin from the chat kit with a `canvas` skill, so "put a login screen on the canvas" or "show me three hero variations" makes a board (nothing is added to your own `~/.claude`). Click a board's file in the reply to open the board beside the chat.

## v0.2.42 — "Always On"
- **Sandshell's chat kits stay on** when a workspace's kit list is edited without them, instead of rebuilding the sandbox to take them out (chats need them).
- **Session details reads the context window right again:** newer Claude Code no longer labels the free space and the autocompact buffer, so they were counted as used.

## v0.2.41 — "Kit and Caboodle"
- **Works with sbx 0.51.** sbx 0.51 made every agent a new kind of kit (v3) and won't mix it with the older kits Sandshell added, so new sandboxes failed to make. Sandshell's chat kits are rewritten as v3 kits that carry the chat adapter and the Node it runs on (the new agent images have none), built in sbx's own builder; chats start without installing anything. The official kits move to their v3 versions (Git SSH Commit Signing, GitHub SSH, code-server), and your settings and workspaces follow. Claude and Codex sandboxes made before are rebuilt once when opened; Gemini sandboxes take no kits (sbx hasn't moved Gemini to the new kind yet).
- **No more MCP gateway settings.** Settings ▸ MCP (a gateway URL and servers loaded into sandboxes through sbx) is gone, and Sandshell no longer points sbx at Docker's hosted gateway. Your claude.ai connectors and the MCP servers in `~/.claude.json` or a project's `.mcp.json` work as before, and the chat's MCP button still shows their status.
- **A chat that's gone blank draws itself again:** when a reply is there but not drawn, the chat notices (within half a second of the text changing or scrolling), lays it out again and notes it in the log. The transcript also now tells its text which part of the page to have ready around what shows, as the scroll view asks — a likely cause.
- **Copy a code block or table on its own:** hover one in a reply and a Copy button sits in its corner. It copies just the code (no fences), or the table as Markdown; right-click has Copy Code / Copy Table too.

## v0.2.40 — "Connected"
- **Your claude.ai connectors in Sandshell's Claude sessions** (Slack, Drive and the rest). Claude signs in through sbx's credential proxy with a token Sandshell hands it, and a token handed over that way only counted for chatting — not for connectors. It now carries the same permissions as your login, so `/mcp` lists them as `sbx run claude` does. Restart a session to pick it up.
- **Drag sessions onto any pane again,** an empty one included: a pane handed the drag to its terminal or chat (which took the session's folder as text) instead of placing the session.
- **Dragging a file or image over a chat says so:** the chat is outlined, with "Drop to attach" in the middle.
- **Remote Control reads Tailscale more reliably:** a `tailscale status` that doesn't answer (Tailscale switching accounts or tailnets) is stopped after 5 seconds, so it can't leave the switch saying "not connected" for good.

## v0.2.39 — "Pointed"
- **Popovers point at what opened them.** On macOS 27, popovers with SwiftUI content landed far from their control — the sandbox's Folder Access one even above the window. They're sized before they're placed now, so they hang right under it.
- **A chat that finished while you weren't looking shows its reply.** The chat lays out what's on screen again when it comes back into view (another Space, uncovered, another session or the terminal in the pane), when it gets taller without a resize drag (the plan or a long draft going away, a tiled window), and when a message changes while you're scrolled up. Before, a reply could stay blank until you scrolled.

## v0.2.38 — "On Demand"
- **No sandbox until you start a session.** Opening a folder used to build its sandbox right away — image, kits and all — before you'd asked for anything. Now a window only attaches to a sandbox that already exists; a new one is made by the first session you start.
- **code-server is no longer a default kit.** Installing it took minutes, and every new sandbox waited on it. It's still in Settings ▸ Kits — star it to have it again. Workspaces that already have it keep it; remove it there to make their sandboxes faster to build.

## v0.2.37 — "Remote"
- **Remote Control: drive your chats from a browser.** Turn it on per chat (the antenna in the pane strip) and open the chat on another device: the transcript, permission and question cards, Stop, the mode chooser and image attach (pasted or dropped too). This Mac's own browser just works; any other device pairs once — a 6-digit code or a link/QR code, for five minutes — and can be revoked. It answers on the home network and, if you use Tailscale, over your tailnet. Settings ▸ General ▸ Remote Control turns it off entirely.
- **A workspace folder you rename or move keeps its sessions.** Sessions follow the folder to its new path (they used to start in the old one, where the agent couldn't run — "exited (127)"), and their Claude conversations move along so they resume.
- **The `sandshell` command opens the installed app,** not a development build of Sandshell that happens to be around.

## v0.2.36 — "Checklist"
- **Claude's to-do list, like the Claude app's.** When Claude plans its work, the chat shows a checklist — a filled check for done steps (muted), a spinner ring on the one in progress, empty rings for the rest. While the turn runs, the list is pinned above the message field as one line — the current step, "3 of 6" and a turning spinner — that opens to the whole list; and the session's sidebar row reads *Working · 3/6*.
- **The open file's menu in Files** (⋯ beside its path, or right-click the path or a tab): Reveal in File Tree, Show in Finder, Copy (the file itself, for pasting in Finder), Copy Path and Copy Relative Path.
- **Fixes:** a crash when hiding the Files sidebar while a chat was streaming or a preview showed; the line between Files' columns now follows a dragged divider instead of staying behind across the tree; queued-message cards keep their faint fill in dark mode.

## v0.2.35 — "Whole Names"
- **The sandbox's name shows whole** in the title bar, always; the session's name gives way when room is short.
- **Roomier sidebar header:** more space around the workspace name, + and the search field, and a taller search field.

## v0.2.34 — "Accent"
- **Send wears your theme.** The chat's round Send button (and Reconnect) takes the window theme's accent colour.
- **README:** Homebrew 7 only loads casks from taps you trust — install with both names (`brew install --cask docker/tap/sbx xmas/xmas/sandshell`), or `brew trust` them if Homebrew refuses; and what to do if Gatekeeper still blocks the unsigned app.

## v0.2.33 — "Queued"
- **See what you've queued.** Messages you type while Claude is working show as cards above the message field, in order — Edit pulls one back into the field, × drops it — and send together when the turn ends.
- **↑ brings back what you sent.** In an empty message field, ↑ recalls your last message (keep going for earlier ones); ↓ past the newest, or Esc, gives your draft back.
- **Tab to accept.** Typing a /command shows the rest of the best match greyed after the cursor; Tab takes it. After a turn, Claude Code's suggested next message is the field's placeholder; Tab puts it in.
- **A lighter Stop,** with a short arc orbiting its ring while the turn works (a steady ring with Reduce Motion).
- **The sandbox, in the title bar.** Its pill shows the sandbox's state (the cube's colour) and what it can do with the folder (a lock, open for read-write); Folder Access… in its menu opens the details. The sidebar's footer is now just a terminal on this Mac and Status Debug, with room for both.
- **Double-click a session to rename it,** in a field that matches the sidebar.
- **Fixes:** the sandbox Inspect window can't get so narrow its buttons cut off.
- **README** with how to install, update and uninstall.

## v0.2.32 — "One Toggle"
- **Files sidebar:** one column toggle — the tree's, at the left of the header (the diff column is View ▸ Diff Column, ⌥⌘2); columns slide in and out; hiding the tree no longer leaves a line across the open file.

## v0.2.31 — "Fade Out"
- **The chat fades into the composer.** While there's more conversation below, the transcript's bottom edge fades out above the message field, and a round ↓ button jumps to the newest message (and follows it again).
- **Context is back under the chat.** The composer's readout leads with how full the context window is — a small bar (green, orange past 70 %, red past 90 %) and "38% context" — then the cost; the token counts are in its tooltip, and a click opens Session details.

## v0.2.30 — "Less Chrome"
- **Less chrome, one place for everything.** The window was redesigned around one rule: each action lives in one place.
- **Type:** the whole interface uses four text styles — title, body, small and code — instead of fourteen sizes. Weight means unread; colour means status. Chat text is 13 pt.
- **Sessions keep their names.** A session is named by your first message (no longer by your latest), then by Claude's own title for the conversation once it has one; a rename still wins, and clearing it goes back. Forks remember where they came from, read "Fork of …" until you write in them, and sit under their source in the sidebar.
- **Sidebar:** every row reads the same way — the agent's badge, the title, the time (a live timer while it works), and one status line: *Needs you* (and what for), *Working* (the only spinner), *Finished* (blue until you look), *Ready* (running, green), *Stopped* (and why) or *Not running* (the row fades) — plus your first instruction under it when the title isn't that. Sessions that need you sort first, then working ones. Subagents and background tasks fold into one row under their session. The header has the workspace (▾ to switch), one + and the search field; the footer is one line saying what the sandbox sees of the folder (click for details). View ▸ Comfortable / Compact sets the row size; Status Debug and the Mac terminal moved to the Help menu.
- **Title bar:** the focused session's name, its sandbox (by name) with Stop/Start and Rebuild for the sandbox itself, and Files. A session's own Stop and Restart are in its pane.
- **Sandbox menu** (click the sandbox's name): Inspect (its image, folders, kits, network and secrets, and what was installed in it since it was made), Keep What Was Added as a Kit, Start/Stop, Restart and Rebuild.
- **Keep what you installed across rebuilds.** Sandshell looks inside a sandbox for what was added since it was made — apt packages (and the apt sources and keys added for them), pip packages, npm globals, uv and pipx tools — and saves it as a kit in the workspace (`.sandshell/kits/<sandbox>-env`), turned on, so a rebuilt sandbox installs it all again. Rebuild offers it before it starts; what can't be reinstalled (a local .deb, a binary dropped in /usr/local/bin) is listed. Nothing else — search is the sidebar's field, the Finder folder is in the pane's breadcrumb, Chat/Terminal is in the pane.
- **Pane strip:** one line that never wraps — sandbox › folder › branch (and the session's name when there's more than one pane) on the left, Chat | Terminal and split/close on the right. As a pane narrows the breadcrumb shrinks to icons, then folds into a ⋯ menu; the buttons never move.
- **Files is the right sidebar,** full height with its own header (branch · changed files), toggled with the Files button or ⇧⌥⌘0 — no longer something a pane can show. Inside it, the tree, the open file and a diff column sit side by side; hide or show the tree (⌥⌘1) and the diff column (⌥⌘2) from the header or the View menu, and make the sidebar as wide as you like.
- **Composer:** the message field is a pill with one round button — Send, or Stop while Claude is working (the only place a turn stops). Model, effort, approval mode, MCP and the cost/context readout sit under it, so everything about the next turn is in one place.
- **Chats and sessions start faster.** A chat's agent is up in about 3.3 s instead of 4.6 s on a running sandbox (launch to ready 0.4–0.75 s, was 1.0–1.3 s), and three windows restored together are ready in about 2 s instead of 5–6 s: launches go first and the window's other sandbox reads wait for them, and windows share `sbx ls` / `sbx secret ls` calls.
- **Watch a sandbox being made.** While a sandbox is built, its pane shows what sbx prints — settings, the image pulled layer by layer, kit installs — and keeps it beside a failure.
- **Edits count as changes before you save.** Typing in a file in Files marks it modified in the tree and the header's count, and its diff (against git) and the change bars beside its line numbers follow as you type.
- **Tables in chats are tables,** however wide: columns fit the chat's width and long cells wrap inside them (a wide table used to turn into a list of records); tables without outer pipes, in quotes, after a line of text or still arriving all render as grids, re-fitting when the pane is resized.
- **Fixes:** hidden pieces of a pane (the build log, the kit banner) no longer stop the window from getting smaller.

## v0.2.29 — "Steady"
- **The message field grows** with what you type, up to about half the chat's height (it had stopped at one line), then scrolls.
- **Copy your own messages** from the hover bar or the right-click menu, like replies. Hovering shows just the Copy / Fork buttons; what you copy briefly lights up.
- **Fixes:** the sidebar resizes again with a chat showing (0.2.28's centered chat column held the chat pane to its width and pinned the sidebar at its widest); the window's header is one strip over the Files inspector too, with nothing of the inspector drawn in it; the inspector's editor fills its column again instead of squeezing the code into a narrow strip; the chat no longer jitters while the sidebar slides in or out (the text keeps its width and just moves); a reply's Copy / Fork bar stays up as you move onto it, with an arrow pointer instead of the text cursor.

## v0.2.28 — "In Detail"
- **Chats read in a centered column** up to 800 points wide in a wide pane, like the Claude app — the transcript, the composer and its controls line up; the scroller stays at the edge.
- **Session Details beside each chat** (View ▸ Show Session Details, ⌥⌘I), like the Claude app's side panel, with cards you can collapse and drag into any order: **Context** (Claude Code's /context breakdown — messages, tools, MCP tools, memory, skills, the auto-compact buffer and free space — the MCP tools and memory files behind it, how far until auto-compact, and Compact Session), **Background tasks** (workflows, subagents, commands and monitors with their time and Stop; finished ones folded away), **Connectors** (the chat's MCP servers and their state) and **Environment** (the sandbox and its system, the folder and how the sandbox sees it, git branch, worktree and ahead/behind, published ports you can open, the network policy, kits).
- **Workflows** Claude runs show as background tasks and as rows under their session; open one for a window like the Claude app's: elapsed time, agents and tokens, each phase's progress, and every agent's model, tokens and time (click one to read its conversation).
- **Clone mode** (Settings ▸ Sandboxes): agents work on a private clone of the repo (sbx --clone) instead of your folder; Session Details shows the sandbox's git remote, fetches the agent's commits and says how many are new.
- **Subagents show under their session.** When Claude starts subagents, each appears beneath its session in the sidebar (a tree line, its description, type and state); the count beside the session shows or hides them (← / → too). Click one, or press Return, to read its whole conversation in a window that follows it while it works; right-click to reveal or copy its transcript.
- **More like a Mac app.** A Session menu (Stop ⌘., Restart ⌘R, Show as Chat/Terminal ⌃⌘T, Reveal in Finder ⌥⌘R, Rename…); File ▸ Reopen Closed Session (⇧⌘T), Revert to Saved, Export Conversation… (⇧⌘E) and Print… (⌘P); closing and renaming sessions undo; menu items say what they'll do (Show/Hide Files, Hide Sidebar ⌃⌘S, Close Tab/Session/Window); View ▸ Show/Hide Toolbar and Customize Toolbar…; Help ▸ Keyboard Shortcuts (⌥⌘/), Release Notes and the logs. ⌘W in Files closes the file's tab, not the session. Shortcuts like ⌘D no longer fire workspace commands from sheets and other windows.
- **Sidebar:** select several sessions (⇧/⌘-click) and close or copy them together; ⌘C copies a session's name and folder; drag a session into Terminal for its path; the filter narrows as you type (⌥⌘F; Esc clears, ↓ into the list); type to jump to a session; Return or Rename… renames it in place (and the name sticks); the selection dims when the window or list isn't focused; Reduce Motion and Increase Contrast are respected.
- **Files:** select several files; ⌘C copies them (for Finder) and their paths; Return opens; ⌘⌫ moves to the Trash; New File, New Folder, Rename (in place), Duplicate, Open With and Share in the context menu — all undoable; drop files from Finder onto a folder; open folders and open tabs are remembered. Commits copy their id and subject.
- **Settings is a window** (⌘,) instead of a sheet, and opens on the pane you used last. Sidebar and inspector widths are remembered per window.
- **Chat replies** have Copy (Markdown + rich text), Fork and Share in their right-click menu; search results copy, reveal their transcript, and drag out.
- **Agents can ask you questions in chats.** When Claude (AskUserQuestion), Codex, or an MCP server asks something mid-turn, the question appears above the composer with its options (and each option's preview), an "Other" box, Skip and Submit — Return submits, Esc skips, 1–9 pick. The session's row says "Waiting for you", you get a notification if you're elsewhere, and the transcript keeps what you answered. An MCP server's sign-in link opens in your browser.
- **Undo a turn's edits.** When Claude changes files in a chat, the turn ends with "Changed 3 files · Undo": Undo shows what it would put back, then restores those files to how they were before that message (Claude Code's checkpoints; shell-command changes aren't tracked).
- **MCP servers at a glance.** A Claude chat's footer shows "MCP 3/4" (red when one's failing); click for each server's status, what it runs, its error and its tools, with Reconnect and Enable/Disable.
- **Stop a background task** from the Background Tasks list (a chat's subagents, background commands and monitors).
- **Sandshell's own kits.** Undo and MCP status come from the new `sandshell-claude` kit, which also preinstalls the chat adapter so chats start sooner; `sandshell-codex` does the same for Codex. They're on for every workspace and can be turned off in Settings ▸ Kits (those features then hide); a workspace's existing sandboxes pick them up at their next rebuild. Published for any sbx client at github.com/xmas/sandshell-kits.
- **Chats start faster.** A spare agent waits behind the last chat, so the next new chat is ready in well under a second.
- **Sandshell sees what other apps are doing** in a conversation (through Claude Code's own session list): it knows when the Claude app is mid-answer, and "Send When It Finishes" holds your message until it's done.
- **Messages sent while Claude is working queue up** and send when the turn ends — Return no longer loses them.
- **Codex chats answer.** They sign in through sbx like `sbx run codex`, and when Codex's default model isn't available with a ChatGPT sign-in, the chat moves to one that is (and remembers it).
- **Picking up after another app is safe.** When the Claude app (or a terminal) continued a conversation, Sandshell's reload no longer lets its old agent overwrite those turns on the way out, and if the reload misses them it loads again before sending.
- **A big bug-fix pass** (about 130 fixes, each found by a reviewer and confirmed by others before it was fixed):
  - **Windows on the same folder agree:** they share sandbox bring-ups (no double builds, and Apply & Rebuild during a build gets your new mounts), the folder's look, kit drift and the selection; a "+ New" in one never reuses a session running in another; a notification opens the window running the session.
  - **Sandboxes:** a failed `sbx ls` no longer reads as "sandbox gone"; changing the primary agent keeps the sandbox names, so a Codex chat never attaches to Claude's sandbox; CLI mounts reach an open window; a rebuild never destroys a custom agent's sandbox after its kit is unregistered.
  - **Folders:** renaming one moves the folders inside it, its sessions and their Claude conversations, so they still resume; Reopen Closed Session works after a rename; the sidebar's order and "5m ago" survive a relaunch.
  - **Sidebar:** the selection stays on the same rows when the list changes; ⇧/⌘-click and Delete do the right thing with subagent and workflow rows (Delete never closes the parent session); renaming in place isn't interrupted, and an unchanged name isn't saved; no more full reloads every 3 seconds while a subagent runs.
  - **Files:** Undo of a file operation works after the Files pane closes; drops land in the folder under the pointer and keep their names; ⌘/⇧-click selects without opening; renaming in place survives refreshes, and Esc puts the old name back; Trash closes the files' tabs and Undo reopens them; saving a trashed file asks instead of recreating it; Print prints what's shown.
  - **Chats:** a background chat's question no longer takes the keyboard from the chat you're typing in; numbers in questions can't crash the app; a queued draft is merged, not replaced; dropped files that can't be copied say so; exported conversations are named after the session.
  - **Keyboard:** ⌘Q and the app's shortcuts work in host-terminal windows; ⌘Z reaches Edit ▸ Undo from a terminal; Next/Previous Pane moves the keyboard, not just the ring; ⌥⌘F filters sessions instead of opening terminal Find.
  - **Settings** keeps unapplied edits when it's brought forward again; several MCP servers finishing sign-in while Settings is closed are all enabled; an MCP server that fails to add says why on its row; an unreadable config.json or state.json is kept aside and the window says so.
  - **Terminals in folders reached by two paths** (a folder saved as /private/tmp/x, its sandbox mounting /tmp/x, or through a symlink) start in the right place instead of ending after a few seconds; the sandbox chip no longer calls such a folder "not shared".
  - **Codex:** a sandbox whose sign-in placeholder came out empty (e.g. while the disk was full) repairs itself.
  - **Accessibility and polish:** color and icon pickers, symbol buttons and status dots are real, labelled controls for VoiceOver and Full Keyboard Access; counts and lists follow your locale; relative times keep counting on their own.
- **Fixes:** Files works in folders under /tmp (the changed list, badges and Changes were empty there); the editor no longer takes the keyboard when files change on disk; a new sandbox with kits isn't used until its kit setup finishes (a chat started in it could die silently); an unreadable workspace config is kept, not overwritten; toolbar Stop/Restart can't reach a session a pane no longer shows; a session dragged into a pane while starting shows up when it's ready; commit lists in Files handle accented names and merges; Search shows custom agents' icons; Open Quickly highlights the right letters in names with characters like İ; a commit picked in Files stays picked when the list refreshes; a chat that reconnects keeps a waiting message's pasted images; Undo can't pick an earlier turn with the same words; a model the agent refuses no longer shows as chosen; and a chat can't crash the app by answering an agent that just quit; closing a window or quitting asks about unsaved file edits; a failed save no longer closes the tab; saving asks before overwriting a file an agent changed meanwhile; typing in Files isn't reset when other files change; a file that grows past 4 MB shows in Quick Look instead of as an empty editable copy; content search (?…) finds files with accented names; rebuilding one sandbox no longer ends the other sandboxes' sessions; "Couldn't restore" asks once; a second window on the same folder no longer restarts (and ends) a session running in the first; and one look for choosers, badges, popovers, alerts and +/− counts throughout.

## v0.2.27 — "Ripples"
- **The empty chat's sea is calmer.** No more bubble: move over the sea creatures and the ones you pass color in with a quick swish while rings of water ripple out from under them and fade. A moment later everything is gray and still again.

## v0.2.26 — "Line by Line"
- **Commits in Files.** Under the file tree: **All changes** on your branch, **Uncommitted changes**, and each commit since the branch left main (the last 20 when you're on main). Pick one and the tree lists just the files it touched, with +/- counts; open a file for that commit's diff.
- **Tell the agent what to change, right in a diff.** Diffs show line numbers; click one, type what should change, press Return. The session gets the file, the line, its code and your note — sent in a chat, typed into a terminal agent's prompt.
- **Codex chats sign in.** A Codex chat now signs in through sbx the way `sbx run codex` does, instead of saying it has no OpenAI credential.
- **New chats start in Auto mode** where the agent offers it; a resumed conversation keeps its own mode. And you can't type into a chat until its agent is ready.
- **An empty pane has New Session**, the same menu as the sidebar's +, opening right there.
- **Agent kits stay with their agent.** A sandbox's own agent kit (Droid, say) no longer shows up as a kit to adopt, and never goes into other agents' sandboxes — which had Kiro and OpenCode failing to start.
- **Browse Docker Hub works again** (Hub refused the second page of results).
- **Fixes:** the session name in the toolbar uses its full width; pane dividers start below the toolbar; the sidebar's "Building…" no longer sits on top of your sessions; the sea of creatures fits a narrow pane.

## v0.2.25 — "Room to Breathe"
- **Windows resize again.** In 0.2.24 a window with a chat could get stuck very tall and refuse to shrink, because the empty chat's sea asked for far more height than it needed, even after the conversation started. It now just fills whatever space the chat has.

## v0.2.24 — "Tables Turned"
- **Tables read properly in chat.** A small table is a tidy grid in the chat's own font, header in bold over a rule. A wide one, with long cells, becomes one entry per row, its first cell as the heading and each column as a labelled line that wraps on its own. Bold, `code` and escaped pipes render in both, and it's all still selectable text. (Markdown previews in Files get the same tables.)
- **The sea follows your pointer.** Move over the empty chat's sea creatures and the ones nearby color in and swim round in a bubble, no click needed. The sea now spans the whole empty chat, so bubbles aren't cut off at the edge.
- **A long session name no longer runs over the toolbar.** It's cut short with an ellipsis instead of drawing across the status and the buttons beside it.

## v0.2.23 — "Same Model, Both Ways"
- **A chat and a terminal agree on the model.** Claude chats now use the same model and effort menus as terminals, up in the pane's title strip, and start on the model you picked for the workspace — including ones the chat didn't list before, like Sonnet 5.5. Switching models picks the conversation right back up; effort changes take effect immediately.
- **Usage in chat mode.** The context gauge, cost and model readout now show for chats too, same as terminals.
- **Codex, Gemini and shell sandboxes no longer fail on the code-server kit.** Kits made for one agent (code-server needs Claude) are left out of other agents' sandboxes instead of breaking them, and the Kits pane marks them "Claude only". A long error now wraps inside the pane.
- **The empty chat is a quiet sea** of black-and-white sea creatures. Click it and the ones nearby take on color and swim round in a bubble for a moment.
- **Pasted images stay out of your project.** An image pasted into a terminal session is saved inside the sandbox now, not as a `paste-*.png` in your folder (chats never needed a file).
- **Files reads better in a narrow pane:** the filter has its own row, clear of the toolbar, with the changed-files toggle ("33 changed") below it and more room around the footer.

## v0.2.22 — "Pick Up Where It Left Off"
- **Chat is the default.** ⌘N and + ▸ New Claude / Codex / Gemini start a chat; the terminal versions live under + ▸ In Terminal. Each pane has its own Chat ⇄ Terminal switch in its title strip, same conversation either way.
- **A chat follows a conversation that's still going elsewhere.** Open a conversation you're also having in the Claude app (or Claude Code in a terminal) and its new turns show up in Sandshell as they're written, under "Continued in the Claude app". When you reply from Sandshell, Claude reloads the conversation first so it knows what was said there; if the other app is still mid-answer, Sandshell asks before starting a second line of conversation alongside it.
- **Chats come back after the Mac sleeps.** If a chat's agent drops while your laptop is closed (or for any other reason), Sandshell reconnects it on its own — when it wakes, or when you open the chat — and picks the conversation right back up. No more flipping to Terminal and back; if an agent keeps dropping, Send turns into **Reconnect**.
- **Tool calls fold into one line**, like the Claude app: "Ran git status ›", "Ran 3 commands, read a file ›" (with any failures in red). Click one to see the commands and their output.
- **An empty chat has dolphins.** A little sea where the app icon used to be: dolphins swimming by and leaping out with a splash, a shell on the sand. It holds still with Reduce Motion on.
- **Every pane has buttons**: Files, Split Right, Split Down and Close in its title strip, and an empty pane offers Show Files / Close Pane. Files always opens beside a session, never in its place.
- **See where a session runs at a glance.** The title strip shows the sandbox (click for what that Linux VM can see and do), the folder, and the git branch with +/- line counts; the Claude readout makes room for them in a narrow pane instead of squeezing them out.
- **Files knows whose files these are**: the footer says whether the session's sandbox can write to them, a **Changed** toggle lists only the changed files, and Open Quickly highlights its pick properly.
- **Hover a reply to Copy it or Fork to New Chat** from that point. File paths and links in a conversation are clickable — files open in Files at the line, even with spaces in the name.
- **Search goes deeper**: it reads up to 2,000 past conversations in this workspace, searches their latest text as well as their opening, and a conversation that was a chat comes back as a chat. The toolbar's Search button now shows up for everyone.
- **A session that can't start says why** (a kit that's gone, say) with Try Again and Edit Kits…, instead of retrying forever.
- **Fixes:** the Files inspector's tree could collapse to nothing at its narrowest width; one chat could start two copies of its agent; Settings ▸ Sandboxes ▸ Run now flips to Stop once the sandbox is up; rebuilding a custom agent's sandbox whose kit isn't registered no longer deletes it first; a kit that defines an agent, added under Kits, becomes an agent; chats that stop on a sign-in error say Stopped, not Ready; Open Quickly and @-mentions work in folders under /tmp.

## v0.2.21 — "Side By Side"
- **Know what's running in the background.** When Claude sends a subagent off, starts a background command or sets a Monitor, the session's title strip shows "2 running"; click it for each task's elapsed time, latest step and result, and a background command's output read straight from the sandbox. Sidebar rows say "1 in background", **Window ▸ Background Tasks** (⌥⌘B) lists every session's at once, and you get a notification as each one finishes (tap it to jump there). Works for terminal sessions and chats alike.
- **One Search for everything** (⇧⌘F, or the sidebar's Search button): open sessions and past conversations in this workspace together, ranked by title, folder, then text, with the match highlighted. Arrow keys and Return work; picking an open session focuses the pane it's already in.
- **Split the window.** ⌘D splits right, ⇧⌘D splits down, ⌥⌘W closes a pane, ⌥⌘[ / ⌥⌘] move between them and ⌃⌘= evens them out. Drag a session from the sidebar onto a pane's edge to open it there; dividers drag, and the layout comes back next launch.
- **Files, right next to your sessions.** The Files pane (⌥⌘0) shows the session's folder as a tree with git badges, an editor that saves with ⌘S and notices when Claude changes a file under you, a Markdown preview set in New York, and a Changes view with per-hunk **Stage**, **Unstage** and **Revert…**. Open it as a pane beside a chat or terminal with **View ▸ Open Files in Split** (⇧⌥⌘0). ⇧⌘O is Open Quickly, ⌘L is Go to Line, and `?query` in the filter searches file contents.
- **Codex and Gemini chats.** File ▸ New Codex Chat / New Gemini Chat run them natively over ACP, same as Claude. They sign in through Docker Sandboxes: if there's no `openai` / `google` secret yet, the chat says exactly which `sbx secret set` to run.
- **Bring your own agent.** Settings ▸ Agents registers any `kind: sandbox` kit as an agent with its own name, icon and color, and it shows up in the New Session menus.
- **Adding a kit no longer rebuilds the sandbox** when Docker Sandboxes can add it in place (`sbx kit add`); kits that can't be added that way still rebuild. If a sandbox picked up a kit outside Sandshell, a banner offers to adopt it into the workspace instead of silently dropping it on the next rebuild.
- **Fixes:** ⌘[ / ⌘] switch sessions again (they had started jumping panes); ⌘N in a plain-shell workspace makes a new shell instead of reselecting the first one; pressing Stop in a chat really stops the text; the sidebar's settings/terminal/log buttons and sandbox rows work with VoiceOver; Sandshell stops copying your Keychain sign-in into `~/.claude` when Docker Sandboxes already holds it.

## v0.2.20 — "Talk To Me"
- **Claude sessions can be a real chat now, not a terminal.** Press ⌃⌘N (or **+ ▸ New Claude Chat**) for a native chat: proper text, tool calls as tidy cards, images inline, code highlighted, tables lined up. Any Claude session flips between chat and terminal from the toolbar and keeps the same conversation either way.
- **The composer is a real Mac text field**: emacs keys, spelling, Writing Tools and undo all work. Return sends, ⇧Return adds a line, ⎋ stops Claude mid-answer. Type `/` for Claude's commands and skills, `@` to pick a file from the workspace, or just drop files and images in.
- **It plays well with the rest of your Mac.** Click an image for Quick Look or drag it out as a file. Select text anywhere and use **Services ▸ New Sandshell Chat**. Ask Shortcuts or Spotlight to start a Claude chat. Drop files on a session in the sidebar. Edit ▸ Find (⌘F/⌘G/⌘E) searches the conversation.
- **A notification when a chat finishes** while you're looking at something else, same as terminals.
- **Pick how current your sandboxes' Claude Code is**: Settings ▸ General ▸ Sandbox Image offers Stable (Docker's release), Nightly (rebuilt daily with the current Claude Code), or any custom image.
- **No more "Failed to refresh OAuth token".** When Docker Sandboxes holds your Claude sign-in (it does after `sbx login`), every sandboxed Claude now signs in through it, so sessions stop fighting over your `~/.claude` token.
- **Quitting cleans up.** Closing, restarting or quitting a session now stops its processes inside the sandbox; they used to keep running, and a relaunch could put two Claudes on one conversation.
- **Works with sbx 0.47**, which changed `sbx ls --json` and dropped `sbx create -q`. Both had broken listing and creating sandboxes.
- **Folders are back in the inspector**: Settings ▸ Folders renames, removes, trashes and adds working directories.
- **Fixes:** opening a workspace no longer starts two `sbx create`s for the same sandbox, and a resumed Claude conversation's cost no longer reads $0.
- **Install with Homebrew**: `brew install --cask docker/tap/sbx xmas/xmas/sandshell`. Sandshell now requires macOS 27 on Apple Silicon.

## v0.2.16 — "Know Your Tokens"
- **Claude's vitals live above the terminal.** Every Claude session's title strip now shows a context-window gauge and percent, session tokens in/out, cost, and the model — the same numbers Claude Code's own footer shows, fed straight from Claude Code. Colors come from your terminal theme (and turn red as the context window fills), and each piece can be switched off.
- **Pick the model from the strip.** The model name is a menu: Fable 5.1, Opus 5.5, Sonnet 5, Haiku 4.5, or Claude's default. The choice sticks for the workspace; changing it on a live session offers to restart it on the new model and pick the conversation right back up.
- **…and the effort level, right next to it**: Low, Medium, High, Extra High, Max, or Claude's default. It shows what the live session is actually running at, sticks for the workspace, and offers the same restart-and-resume when you change it.
- **Click the readout for everything else**: context breakdown (fresh vs. cached tokens), cost with wall and API time, lines changed, plan limits (5-hour and 7-day, with reset times), and the sandbox's host, memory and load.
- **How much have I actually spent?** The same popover totals every Claude conversation on this Mac for this week, month, year and all time, priced at Docker's effective rates (Fable is billed about 35% under list) with list prices kept current from a daily price feed. Contracted rates in Claude Code's `modelPricing` setting take precedence.
- **The in-terminal status line got quiet.** Sandshell sessions now show just the path and git branch there — no whale, no memory graph — since the strip carries the rest.
- **Readout colors are yours**: Settings ▸ Terminal ▸ Claude Readout has a picker for each gauge level and label, with a one-click reset to the theme.

## v0.2.15 — "The Sidebar Grows Up"
- **The sidebar is now a flat, chronological list**, closer to how Claude Desktop shows conversations — no more digging through a folder tree to find the session you were just in. It sorts by recency and re-sorts only on real events (a session starting or finishing work), not on every timer tick, so rows never jump under your cursor. Each row got roomier too: a smaller icon, a proper two-line title-plus-details block, and the working/ready indicator moved below the title instead of hogging a side rail.
- **Folder rename/remove/add lost its home** in this pass — a "Working Directories" pane is coming to replace it; for now those actions aren't reachable from the UI (tracked, not forgotten).
- **The "+ New Session" button actually works now.** It used to disable itself while a sandbox was still building and silently eat the click — meanwhile ⌘N had no such problem. Both behave the same now.
- **A blank sidebar during a first build now shows why** — the same "Building your-workspace…" text the terminal pane shows, instead of looking broken.
- **Agent identity stopped being a fixed list of 10.** Sandshell can now represent any agent a `kind: sandbox` kit introduces, not just the built-ins — and along the way we found and fixed a real bug where a single unrecognized agent string anywhere in a workspace's saved state silently wiped its entire session list on next launch.
- **No more false "done" notifications.** When Claude Code dispatches a background subagent, its own turn ends immediately (that's how the dispatch works) — Sandshell was reading that as "the whole session is idle" and notifying you up to a minute or more before the subagent actually finished. It now reads Claude Code's own "still waiting on background agents" signal instead.
- **Pick your sandbox image channel**: Settings ▸ General now lets a workspace use Stable (Docker's release cadence), Nightly (rebuilt daily with the current Claude Code), or a custom image reference — with a Rebuild Sandboxes Now button.
- **Show Log shows the log you asked for.** It used to dump every dispatcher run ever recorded for a sandbox, including stale ones from a previous boot; now it shows only the most recent run.
- Also: the setup wizard's Kits step was silently clipping every row's leading text against a too-wide fixed frame — fixed. ⌘O's Open Workspace browser now supports ↑/↓ and Esc, not just Return.

## v0.2.14 — "Kit Inspector"
- **Kits now tell you when they broke.** Every sandbox's startup log is read after it comes up, and each kit gets a verdict: ok, warning, failed, skipped (an earlier kit aborted the chain), or still installing. Problems show up as a banner above the terminal with the actual error line, **Show Log**, and **Rebuild Sandbox** — because kits are baked in at creation and rebuilding is the only way a kit update gets loaded. The Kits pane and the debug status window show the same per-kit status.
- **Browse Docker Hub for kits.** The Kits pane has a **Browse Docker Hub…** button listing everything in `docker.io/sbx` with descriptions and pull counts; one click adds it. Hand-typed OCI references get their name and summary filled in too.
- **Default kits.** Star a kit and it's preselected in every new workspace (and turned on in the current one — the toggle stays a per-workspace opt-out). Git SSH Commit Signing, GitHub SSH, and code-server come pre-starred, so in-sandbox commits are signed like your host commits.
- **Open Workspace grew up.** ⌘O lists every folder you've ever opened with its colored icon, sortable by recent or name, filtered as you type; Return opens the top match. The sidebar folder menu and a new **File ▸ Open Recent** submenu show the recent few plus **See More…**.
- **Open New on a folder you've used before** opens it directly instead of re-running the look/mounts/kits wizard.
- **Apply & Rebuild actually rebuilds** even when the kit list is unchanged — previously it quietly re-attached, so a kit whose *contents* changed never reloaded.
- **No more stale state.** Controller state is now published *after* it's stored, so the header status, the sidebar's New Session state, and the kit banner can't lag a step behind (that one is why shells never showed the banner).
- **Chrome, de-glassed.** Built with the macOS 27 SDK, the toolbar had sprouted Liquid Glass capsules and a stuck focus ring on the sidebar toggle. Items are borderless again, the sidebar toggle is our own, and the traffic lights are centered on the toolbar row. Window titles read "folder — session" so the Window menu is usable; the settings sheet is bigger.
- Also: the AppleScript UI test suite is now in the repo (`tests/ui`, `scripts/run-ui-tests.sh`), and the DMG builder picks a Python that actually has Pillow.

## v0.2.13 — "Toolbar Glow-Up"
- **The toolbar is now an actual toolbar.** The session actions (Reveal Folder, Stop, Restart) live in a real macOS `NSToolbar` — drag them around, add/remove them, and generally rearrange your furniture via the standard customize sheet.
- **Your agent came back to the toolbar** — the agent badge, session name, folder subtitle, and the live `Working ◷ 39m 16s` timer (green while it's grinding) now sit natively up top instead of in a bolted-on bar.
- **The folder button stopped being coy.** Clicking Reveal Folder now opens the project directory itself, instead of opening the *parent* with the folder merely highlighted. Baby steps.
- **Traffic lights are back where God (Apple) intended** — top-left, no longer wandering into the sidebar.
- **Debug builds wear hi-vis.** Local dev builds get construction-tape hazard stripes pinned behind the toolbar, so you'll never again ship a screenshot of the wrong window. (Release builds stay respectable.)

## v0.2.12 — "Right-Click Yourself Before You Wreck Yourself"
- **Right-click a file path in the terminal** → Reveal in Finder / Open / Open With…. Ghostty won't make bare paths clickable, so we built the escape hatch ourselves.
- **Login links open themselves.** When a sandboxed tool copies a device-code URL to your clipboard, Sandshell notices and opens it — but only when the *whole* clipboard is a bare URL, so it won't hijack your ⌘C.
- **Error messages are finally selectable.** That ominous grey `ERROR:` used to be look-but-don't-touch. Revolutionary, we know.
- **Dev builds wear red.** A red-washed Dock icon so you stop rage-clicking the dev whale when you meant the real one.

## v0.2.11 — "Everything Must Go (Into a Drop Folder)"
- **On-demand changed-drops scan** with Finder reveal and a terminal, for when you need to know what actually moved.
- **Copy-on-write cloning** of dropped folders into `.sbx/drops/` — instant, space-free, and slightly magical (thanks, APFS).
- Drag-and-drop now records provenance, so a dropped folder remembers where it came from.

## v0.2.10 — "A Fresh Coat of Paint"
- Migrated the app icon to the shiny new Icon Composer (`AppIcon.icon`) format. Same whale, better wardrobe.

## v0.2.9 — "On a Diet"
- **~25 MB slimmer.** Transcripts are read incrementally and history is cached in SQLite instead of being hoovered into memory wholesale.
- Fixed a cursor that forgot to change back after hovering a link. Small thing, big satisfaction.

## v0.2.8 — "Links, Actually"
- **Terminal links are clickable** at last.
- Smoother terminal activity detection and drag input.
- Codex resume now reads the JSONL history directly, so picking up where you left off actually works.

## v0.2.7 — "Codex Gets a Memory"
- **Resume Codex conversations** and browse them in the History view.
- **Open a plain shell** in an agent's sandbox straight from New Session.
- **⌘F search** across the full terminal scrollback.
- **Paste clipboard images** into the terminal as file paths (saved to `.sbx/` with a 7-day auto-cleanup, because nobody likes a hoarder).
- An OS notification when a sandbox finishes working, plus a pile of paste/selection/shortcut fixes.

## Earlier (0.1.x – 0.2.6) — "The Origin Story"
The foundational era, in which a native macOS app clawed its way out of a Tauri rewrite:
- A Finder-style sidebar of folders → sessions, in-window libghostty terminals, and full sandbox lifecycle (create / start / stop / remove).
- A 53-theme OKLCH color system with a searchable picker, light/dark/system appearance, per-session terminal colors, and a whale "working" indicator.
- Multi-folder windows, per-root settings, an MCP management pane, and a Sandboxes pane.
- A History browser that resumes non-live sessions from their transcripts.
- An in-app updater, a first-install assistant, and a properly styled DMG (the one you're reading this in).
- The `sandshell` CLI, precise end-of-work detection from transcript stop reasons, and more ⌘-shortcut wrangling than anyone should have to do.
