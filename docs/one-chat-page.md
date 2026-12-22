# One chat page

The chat a Remote Control device shows and the chat in Sandshell's window are
the same code: the page in `remote/web`. Today the window uses only its
transcript (`ChatWebTranscript`, transcript-only mode) and draws the rest
natively — the composer and its bar, the cards above it, the plan pin, the
queued messages, the empty state — so a device gets a second, plainer version
of each. This plan moves those into the page, one piece at a time, until the
window shows the page's whole chat and the native surround is deleted.

## Principles

- **The page is the chat.** Transcript, cards, pins, composer, bar, empty
  state: built once in `remote/web`, shown in the window and on devices. What
  stays native is the window's own: the sidebar, the pane strips (the title
  bar), the Files inspector, Session details' Mac-wide usage tables until
  they move too.
- **One way in.** Every command the page sends — from a device's POST or the
  window's script message — goes to `RemoteRoutes.command` with the chat. The
  window doesn't keep a second switch of chat commands; `ChatWebTranscript`
  handles only what a page in the window does beyond a device (open a file on
  the Mac, copy, Quick Look, an Open panel).
- **One state.** What the page draws comes from `RemoteWire.Status` and the
  items, through the chat's `ChatFeed`. A control the window has is a field on
  the wire, so a device has it too.
- **Capabilities, not modes.** Where the window can do more (run `&` on the
  Mac, attach any file from an Open panel, open Session details' usage), the
  Mac says so in the page's `config` (`can…` flags) and the page offers it;
  there's no separate window code path.
- **The Mac decides, the page draws.** Menus (the chooser's Model, Effort,
  Approvals sections) arrive as data built from the same Swift that built the
  native ones, so their rules (Default (Opus 5.5), Older, the catalog) live
  once.

## Slices

Each is useful on its own: a device gets it as soon as it lands. The window
shows it in debug builds, and in a release behind the `SandshellWebComposer`
default, until everything's there; `-SandshellWebComposer NO` gives a debug
build the window's own composer back (tests have that one unless they ask).

1. **Composer and bar.** The pill (Send/Stop inside, the stop's orbiting
   arc), and under it `+`, the status, one chooser ("Opus 5.5 · High") with
   Model / Effort / Approvals sections, the context ring (green, orange from
   70 %, red from 90 %; hover: % and cost). Wire: `Status.models` /
   `currentModel` (other agents' own; Claude's come in slice 2). Commands:
   `model`. The window routes chat commands to `RemoteRoutes.command`
   (`onMac`: `&` allowed, after the window's confirmation), and can show the
   page's composer.
2. **Claude's model and effort.** The catalog (Default, current, Older, Other
   model id…) and effort levels on the wire; a pick relaunches through the
   pane as the native chooser's does (a `ChatSession` hook the pane sets, so a
   device's pick works too). The cost the ring shows is the conversation's
   priced total (`ClaudeReadout.cost`), not the run's.
3. **Typing.** `/` commands (ghost text, the panel), `@` files (a search
   command answered from `WorkspaceFileIndex`; a mention chip that sends
   `@path` plus the file), ↑/↓ history, drafts kept on the Mac per chat (so a
   device and the window share one), the agent's suggested next message (Tab),
   file attachments (any file in the window; images on devices), the `!`/`&`
   hint, Esc to stop.
4. **Cards.** Questions in full (option details and previews, defaults,
   integers, 1–9 keys, focus), sign-in help (Send Again; Sign In… in the
   window), the browser and network questions, queued messages (their text,
   Edit, ×), the running turn's plan pinned, start details (Show Log in the
   window), Reconnect.
5. **Empty state.** What should Claude work on?, the facts (folder and access,
   branch, sandbox, mode), the tips.
6. **Session details.** The readout's popover as a sheet in the page; Compact.
7. **The switch.** The window shows the page's whole chat; the native
   surround (`ChatComposerView`, `ComposerBar`, the cards, `PlanPinView`,
   `QueuedPromptsView`, `ChatEmptyState`) is deleted, and the self-tests that
   drove them drive the page.
8. **The device's own chrome.** The list and the chat's header in the
   window's look: the sidebar's rows and colors, the pane strip's title,
   the folder's theme sent in `config`.

## Status

Epic xmas-sandshell-vfkt (slices .1–.9).

- **Slices 1 to 4: built** (4 not yet looked at in a debug run or on a phone). Devices use the page's pill, bar and chooser now
  (Account, Claude's Model with Older and Other model id…, Effort; the
  approval mode has a control of its own beside it), and so does the window in a debug build. A pick goes through
  `ChatSession.pickClaudeModel` / `pickClaudeEffort`, from the window or a
  device alike.
- **Still missing in the window with the page's composer**, until later
  slices: the empty state (hidden: it would cover the composer), and Session
  details with MCP servers (+ ▸ MCP Servers…).
- **Typing (slice 3).** What a `/…` or `@…` could be is the Mac's answer
  (`complete`); a mention is plain text in the field, tinted, and goes with the
  message as a file (`send`'s `files`: only from inside the chat's folder). The
  draft is the chat's (`ChatSession.draft`, on disk as `ComposerDrafts`): every
  page saves to it and shows it, unless it's being typed over there. Files the
  window attaches (drop, paste, Attach Files…) stay on the Mac
  (`ChatWebTranscript.attach`), the page showing their chips and naming them in
  its send; a device attaches pictures. While another app is mid-turn in the
  conversation a send is refused with its name (409 `busy`) and the page asks:
  wait, send anyway, or not.
- **The folder's color on devices: done** (.9, brought forward from slice 8).
  Each chat's summary carries its folder's (`RemoteWire.FolderColors`, from
  `DeskColors`): the list wears the open chat's, or the one all the chats
  share; every row has its folder's tile; Send is filled with it. The title
  stays plain, as the pane strip is.
- **Cards (slice 4).** What each says is on the wire (`Status.browser`,
  `network`, `signIn`, `start`, `plan`, `queue`, `canReconnect`; a question's
  option details, previews, defaults), worded once in `ChatSession`, whose
  hooks (`onBrowserAnswer`, `onNetworkAnswer`, `onReconnect`) the pane sets, so
  the native cards, the page and a device all answer the same way. The page
  keeps a card's element until what it's about changes, so a half-filled one
  keeps what's typed. **What a paired device can't do:** give the folder's
  agents a browser, or allow a host for every sandbox. Those outlast the chat,
  so the Mac refuses them from a device (`RemoteHub.answerBrowser`,
  `answerNetwork`); it can say not now, and allow a host for the chat's own
  sandbox. Sign In…, Show Log and Network Requests… are the window's
  (`config.canUseMac`). A device can reconnect only a chat some pane shows
  (xmas-sandshell-vfkt.10).
- **Next: slice 5, the empty state.**
