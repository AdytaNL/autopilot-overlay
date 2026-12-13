' Starts AutopilotOverlay.ps1 without a visible console window and returns at once,
' so Explorer does not wait for it. Called by Active Setup at sign-in.
Set objShell = CreateObject("WScript.Shell")
objShell.Run "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File ""C:\ProgramData\AutopilotOverlay\AutopilotOverlay.ps1""", 0, False
