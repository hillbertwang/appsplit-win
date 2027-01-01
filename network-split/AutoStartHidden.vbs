Option Explicit

Dim shell, files, directory, powershell, script, command, exitCode
Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
directory = files.GetParentFolderName(WScript.ScriptFullName)
powershell = shell.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
script = files.BuildPath(directory, "AutoStart.ps1")
shell.CurrentDirectory = directory
command = """" & powershell & """ -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & script & """"

' Keep the scheduled task alive for the lifetime of the PowerShell controller.
exitCode = shell.Run(command, 0, True)
WScript.Quit exitCode
