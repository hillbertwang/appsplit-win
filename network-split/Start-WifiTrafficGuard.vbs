Option Explicit

Dim shell, files, directory, powershell, script, command
Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
directory = files.GetParentFolderName(WScript.ScriptFullName)
powershell = shell.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
script = files.BuildPath(directory, "WifiTrafficGuard.ps1")
shell.CurrentDirectory = directory
command = """" & powershell & """ -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & script & """"

' Launch the Wi-Fi hotspot traffic guard hidden without waiting.
shell.Run command, 0, False
