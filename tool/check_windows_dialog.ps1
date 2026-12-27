# Quits the app while a folder dialog is open. The dialog has a thread of its
# own, which must not keep the app, and with it the lock on running only once.
# Takes a build of tool/dialog_app.dart.
param([Parameter(Mandatory)][string]$Folder)

$ErrorActionPreference = 'Stop'
$env:CI -or $(throw 'Run this on the build server only.') | Out-Null

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Win {
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern IntPtr FindWindow(string cls, string title);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr w, uint command);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr w);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr w, uint m, IntPtr a, IntPtr b);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern uint RegisterWindowMessage(string name);
}
'@

function Window { [Win]::FindWindow('FLUTTER_RUNNER_WIN32_WINDOW', 'localflies') }
function Wait-For([string]$what, [scriptblock]$check) {
  foreach ($i in 1..100) {
    if (& $check) { Write-Host "ok: $what"; return }
    Start-Sleep -Milliseconds 200
  }
  throw "Failed: $what"
}

$app = Start-Process (Join-Path (Resolve-Path $Folder) 'localflies.exe') -PassThru
try {
  Wait-For 'the window shows' { [Win]::IsWindowVisible((Window)) }
  # 6 is the dialog that belongs to the window, or the window itself.
  Wait-For 'the dialog shows' {
    $dialog = [Win]::GetWindow((Window), 6)
    $dialog -ne [IntPtr]::Zero -and $dialog -ne (Window) -and [Win]::IsWindowVisible($dialog)
  }
  [Win]::PostMessage((Window), [Win]::RegisterWindowMessage('localfiles-quit'), 0, 0) | Out-Null
  Wait-For 'the dialog closes' { [Win]::GetWindow((Window), 6) -in [IntPtr]::Zero, (Window) }
  Wait-For 'quitting ends it' { $app.HasExited }
} finally {
  Get-Process localflies -ErrorAction SilentlyContinue | Stop-Process -Force
}
