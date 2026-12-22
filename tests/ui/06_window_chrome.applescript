-- The window's chrome: the sidebar's account heading (the sandbox's status), the folder
-- heading and the open chat's apps (Files, Open…), Add Account at the foot; no footer
-- buttons, no toolbar (the cards' bars are the title bar), and the card's breadcrumb.
-- (How a bar condenses as its card narrows is checked by the title-strip self-test.)
--
-- argv: {bundleID, windowTitle}
on run argv
	set bundleID to item 1 of argv
	set windowTitle to item 2 of argv
	set thisDir to do shell script "dirname " & quoted form of (POSIX path of (path to me))
	set Helpers to load script POSIX file (thisDir & "/lib/Helpers.scpt")
	tell Helpers to waitUntilRunning(bundleID, 20)

	repeat with ident in {"sidebar-sandbox", "context-folder", "sidebar-folder", "session-files", "session-chat", "session-open"}
		Helpers's axWaitForIdentifier(windowTitle, ident as text, 30)
	end repeat
	set ids to Helpers's axIdentifiers(windowTitle)
	repeat with gone in {"pane-files", "pane-chat-mode"}
		if ids contains (gone as text) then error "the old pane buttons are still there: " & gone
	end repeat
	set tree to Helpers's axCommand("dump", windowTitle, "")
	if tree contains "label=Open a Terminal on This Mac" or tree contains "label=Status Debug" then error "the old sidebar footer is still there"
	if tree does not contain "label=Add Account" then error "the sidebar has no Add Account"
	if ids contains "toolbar-files" or ids contains "toolbar-sandbox" then error "the old toolbar is still there"
	return "PASS: 06_window_chrome — account and folder headings, the open chat's apps, Add Account, pane breadcrumb; no footer, no toolbar"
end run
