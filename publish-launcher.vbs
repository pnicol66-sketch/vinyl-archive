' Windowless launcher for the publish watcher - wscript.exe runs this with
' zero console flash (the reason a bare powershell.exe task was retired).
' It WAITS for the watcher and hands its exit code on (OI-275), so the task's Last Run Result is the
' watcher's own - 0 nothing to do or published, 1 the build failed this time, 2 held after three
' failures. With "0, False" it had always been wscript's own 0. The task ignores a new run while this
' one waits, and a publish takes 1-4 minutes against the task's 30-minute limit.
Dim code
code = CreateObject("Wscript.Shell").Run("powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""C:\Users\User\.claude\Code Projects\vinyl-archive\auto-publish.ps1""", 0, True)
WScript.Quit code
