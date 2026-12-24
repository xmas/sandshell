# Browser

A web browser beside a chat, on the Mac, that the chat's agent has full control
of and you can watch and take over. WebKit, with Safari's Web Inspector
(right-click ▸ Inspect Element). Modelled on Workbench's `bench page`.

## Where it shows

One browser is one page, and a child of its chat, like a canvas:

- a row under the chat in the sidebar (tick it to show it beside the chat with
  what's open, click it to show it alone), and a tile in the slim rail;
- a pane paired with the chat. Choosing another chat swaps in that chat's;
- hiding one keeps it and its page; Close Browser ends it. A page that opens
  another (a sign-in window) has the new one take its place, and comes back when
  that closes itself;
- a window of its own, in full screen (its title bar's button, or the row's
  menu). A page is in one place at a time, so the pane says where it went and
  has Bring It Back.

It's a `DeskApp` (`BrowserApp`), as a canvas is: the pane, its title bar,
dragging and the window are the same for both.

A page follows its pane's width. One of a fixed width that also stops sideways
scrolling would be cut off with no way to the rest, so it's shrunk to fit
(`BrowserPage.Zoom`), and at its actual size it scrolls sideways. The % at the
top says so and changes it, as do ⌘+ ⌘− ⌘0 and a pinch. In no pane, a page is
always its actual size.

`CanvasRef.browser` is how a chat remembers which are open
(`Session.openCanvases`); `PaneTreeController.syncCanvases` opens and closes the
panes. What browsers there are is `BrowserHub`'s, given to every window on the
folder as `WorkspaceController.browsers`.

## How an agent uses it

`sandshell-browser help` lists the commands. Both kits put it on the PATH, and
the Claude kit has a `browser` skill. The command leaves its arguments in
`.sandshell/browser` and waits for the answer there, so it knows none of the
commands itself: they're always the running app's (`BrowserCommand`).

Clicks, keys, drags and scrolls are Mac events sent straight to the web view, so
a page can't tell them from yours. They work while the window is behind others,
or the browser is in no pane at all.

## Limits, on purpose

- The first use in a folder asks you. The answer is kept in Application Support,
  not in the folder, which a sandbox can write.
- A sandbox's browser reaches the public web, that sandbox's own ports and the
  folder's files. Not this Mac's other servers, nor your network.
- Each folder has its own cookies, apart from your everyday browser's.
- Passwords, codes and card numbers are yours to type.
- An agent can't use your clipboard, and nothing it does opens a menu, picker or
  app of the Mac's.
- Clicking or typing in the page takes it over; Give Back returns it.

## Not done

- Local servers for chats that run on this Mac (xmas-sandshell-faey.1). They have
  `sandshell-browser`, with a sandbox's limits and no ports: a sandbox on the
  same folder can write its requests too, and must not pass for a Mac chat.
- The permission question and who's driving, in the chat and on Remote Control
  devices (xmas-sandshell-faey.2).
