-- Folder Settings ▸ General. The folders sessions start in are listed there once
-- there's one besides the workspace itself; the test workspace has none, so the
-- list and its New Folder button aren't. Read-only: opens the tray, checks, and
-- closes it. Driven through the in-app `ax` bridge (works with the screen locked).
--
-- argv: {bundleID, windowTitle}
on run argv
	set windowTitle to item 2 of argv
	set thisDir to do shell script "dirname " & quoted form of (POSIX path of (path to me))
	set Helpers to load script POSIX file (thisDir & "/lib/Helpers.scpt")

	Helpers's axOpenFolderSettings(windowTitle, "general")
	try
		Helpers's axWaitForIdentifier(windowTitle, "folder-settings-close", 10)
		if Helpers's axIdentifierExists(windowTitle, "folders-new") then error "the folder list shows with only the workspace's own folder"
	on error msg
		try
			Helpers's axCloseFolderSettings(windowTitle)
		end try
		error msg
	end try
	Helpers's axCloseFolderSettings(windowTitle)
	return "PASS: 05_folders_pane — Folder Settings opens on General, with no folder list to show, and closes"
end run
