' Запуск Aegis TV без мелькающего консольного окна.
' Само окно приложения запросит права администратора.
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File """ & dir & "\TV-VPN-GUI.ps1""", 0, False
