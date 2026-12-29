-- aVi.app: macOS puts the sending app's icon and name on a notification, so
-- avi sends its own through this. Clicking one opens the app again, without a
-- message: then it brings back the terminal avi was last in.
on run
	try
		set message to do shell script "printenv AVI_NOTIFY"
	on error
		try
			do shell script "open -b \"$(cat " & quoted form of (POSIX path of (path to me) & "/../notifier-terminal") & ")\""
		end try
		return
	end try
	display notification message with title "aVi"
end run
