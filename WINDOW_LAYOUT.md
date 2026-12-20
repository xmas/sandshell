# Sandshell Window Layout

One window per folder: the accounts and their chats on the left, and beside
them a desk. The open chat and its apps (canvases, browsers, Files) lie on it
as cards. Design: `.sandshell/canvas/window-layout`, BD21.

## Structure

```
┌────┬──────────────────┬─────────────────────────────────────────────────┐
│●●● │              ☰   │ ╭───────────────╮ ╭──────────────╮ ╭───────────╮ │
│    │ you@home ▾    +  │ │ ✳ Chat    ⋯   │ │ ◍ Shop ▣ ⋯ ✕ │ │ Files ▣ ✕ │ │
│[R] │ ▭ This Mac       │ │               │ │              │ │ tree │ ed │ │
│[Y] │ [Search        ] │ │  transcript   │ ╰──────────────╯ │      │    │ │
│    │ ▾ folder         │ │  or terminal  │ ╭──────────────╮ │      │    │ │
│    │   ✳ Chat       ● │ │               │ │ ▤ Canvas     │ │      │    │ │
│    │     ◍ Shop  ✕ ▣  │ │ (Message…  ↑) │ │              │ │      │    │ │
│[+] │     + Open…      │ ╰───────────────╯ ╰──────────────╯ ╰───────────╯ │
└────┴──────────────────┴─────────────────────────────────────────────────┘
```

## The desk (`DeskGround`, `DeskSplitView` in `UI/TitleBarViews.swift`)

One ground behind the window's whole split: the sidebar's color fading out to
the right, the cards' soft edges, and a faint light behind the app an agent is
using (its title bar takes the color too). Everything over it is clear, so
nothing cuts a shadow off; never paint a piece of it anywhere else. Its colors
are `DeskColors` (`WorkspaceController.desk`). Cards are `DeskView.gap` apart,
and the whole gap is grabbed to resize (`DeskView.grabMargin` into each side).

**Layouts** (`DeskLayout`, `PaneTreeController.arrange`): the little map on an
app's title bar, or its row, picks how the chat and its apps are arranged
(beside the chat, columns, above the chat, a grid, one app large; the chat on
the right); a chat has them in ⋯ ▸ Layout. What's picked holds as apps come and
go, and is saved with the window's layout. Files' map sets how wide Files is.

## Title bars (`UI/PaneStrip.swift`)

No toolbar: the cards' bars are the title bar. A chat's has its name, branch,
a blue **Sandbox** or orange **This Mac** chip, Design, Chat | Terminal and ⋯.
An app's has its name, who's using it, its map, ⋯ and ✕ (Hide).

## Sidebar (`UI/SidebarOutlineController.swift`, `UI/SidebarRows.swift`)

- **Accounts** (`AccountRail`): a tile per Claude account and place (a cube: its
  sandbox; a laptop: this Mac), the one listed ringed; **Add Account** at its foot.
- **Header**: the account, where it runs, ▾ (the sandbox's Stop, Restart,
  Rebuild…, sign in, remove from this folder) and the window's one **+**.
- **Rows**: a chat is one line by default (View ▸ has the roomier densities);
  six states, one grammar (`UI/SidebarRowStatus.swift`). Under the open chat:
  its canvases and browsers, Files, and **Open…**. A click shows one or goes to
  it, ⌥-click only it; ✕ (on hover) puts it away; its map has the layouts.
- **Other folders** are listed under this one's chats; a click opens one.
- **Hidden (⌃⌘S)**: a slim rail stays, a tile per session, unless View ▸ Slim
  Rail When Sidebar Is Hidden is off.

## Content area (`UI/PaneTreeController.swift`)

Splits into panes (⌘D right, ⇧⌘D down, ⌥⌘W close; drag a session onto a pane
edge). Each pane is a `TerminalStackController` showing one session's chat or
terminal. Files is never a pane.

### Chat pane (`Chat/ChatSessionView.swift`, `Chat/ChatComposerView.swift`)

The transcript (centered, at most 800 pt wide), then the composer: a pill
input with one round button — Send, or Stop while a turn runs (the only
chat-turn stop). Below the pill: `+` (attach / @ files) and MCP on the left;
model · effort · approval mode · the cost/context readout (opens Session
details) on the right. A terminal pane has none of these.

### Status stack

Shown in a pane with nothing running yet: spinner and status ("Building…"),
the sandbox build log while a sandbox is made, Restart after a failure; an
empty pane offers New Session / Close.

## Files sidebar (`Files/FilesPaneController.swift`, `Files/FilesHeaderView.swift`)

The window's trailing split item: full height, one per window, its
visibility saved per window. No maximum width; its minimum is what its shown
columns need. Header `◧ Files · main · 6 changed`, its map and a close button.
Below it three columns side by side: the tree (filter, tree, Commits at its
foot) · the open file (tabs, editor) · the diff column (the open file's
changes, with Stage / Revert). The tree (◧, View ▸ File Tree ⌥⌘1) and the
diff column (◨, View ▸ Diff Column ⌥⌘2, hidden at first) hide and show, also
by double-clicking or dragging their divider to the edge; which show is saved
per window, their widths for every window. With the diff column showing, the
editor's Changes mode is off (the column has them).
