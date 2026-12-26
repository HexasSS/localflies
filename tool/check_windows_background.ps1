# Tries the built Windows app for what no Dart test can reach: running only
# once, starting with Windows, and staying alive while its window is hidden.
# It changes the saved settings and the startup entry of whoever runs it, so it
# is meant for the build server.
param([Parameter(Mandatory)][string]$Folder)

$ErrorActionPreference = 'Stop'
$env:CI -or $(throw 'Run this on the build server only.') | Out-Null

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Win {
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern IntPtr FindWindow(string cls, string title);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr w);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr w, uint m, IntPtr a, IntPtr b);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern uint RegisterWindowMessage(string name);
}
'@

$exe = Join-Path (Resolve-Path $Folder) 'localflies.exe'
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$settings = Join-Path $env:APPDATA 'dev.localfiles\localfiles\windows.json'
$close = 0x0010

function Window { [Win]::FindWindow('FLUTTER_RUNNER_WIN32_WINDOW', 'localflies') }
function Entry { (Get-ItemProperty $run -ErrorAction SilentlyContinue).localflies }
function Wait-For([string]$what, [scriptblock]$check) {
  foreach ($i in 1..100) {
    if (& $check) { Write-Host "ok: $what"; return }
    Start-Sleep -Milliseconds 200
  }
  throw "Failed: $what"
}
function Start-App([string]$path, [string]$argument) {
  if ($argument) { Start-Process $path $argument -PassThru } else { Start-Process $path -PassThru }
}

try {
  # Both switches off, as at first.
  Remove-Item $settings -ErrorAction SilentlyContinue
  $first = Start-App $exe
  Wait-For 'the window shows' { [Win]::IsWindowVisible((Window)) }
  $second = Start-App $exe
  Wait-For 'a second start ends' { $second.HasExited }
  if ($first.HasExited) { throw 'The first one ended.' }
  if (Entry) { throw 'Starts with Windows without being asked.' }
  [Win]::PostMessage((Window), $close, 0, 0) | Out-Null
  Wait-For 'closing quits' { $first.HasExited }

  # A start while another copy holds on without a window waits for it.
  # A process counts as ended a moment before it has let go of everything, so
  # the lock is waited for, not just created.
  $held = New-Object Threading.Mutex($false, 'Local\localfiles-pc')
  try {
    if (-not $held.WaitOne(10000)) { throw 'The first one kept the lock.' }
  } catch [Threading.AbandonedMutexException] {
    # Ours now all the same.
  }
  $first = Start-App $exe
  Start-Sleep -Seconds 3
  if ($first.HasExited -or (Window) -ne [IntPtr]::Zero) {
    throw "Did not wait: ended=$($first.HasExited) code=$($first.ExitCode) window=$(Window)"
  }
  $held.ReleaseMutex()
  $held.Dispose()
  Wait-For 'it starts once the other lets go' { [Win]::IsWindowVisible((Window)) }

  # A start right after closing, while the old one may still be ending.
  [Win]::PostMessage((Window), $close, 0, 0) | Out-Null
  $second = Start-App $exe
  Wait-For 'a start during closing is not lost' {
    $first.HasExited -and -not $second.HasExited -and [Win]::IsWindowVisible((Window))
  }
  [Win]::PostMessage((Window), $close, 0, 0) | Out-Null
  Wait-For 'and closes again' { $second.HasExited }

  # Both switches on.
  New-Item -ItemType Directory -Force (Split-Path $settings) | Out-Null
  '{"start":true,"tray":true}' | Set-Content $settings -Encoding ascii
  $first = Start-App $exe '--tray'
  Wait-For 'the startup entry is written' { (Entry) -eq "`"$exe`" --tray" }
  Start-Sleep -Seconds 3
  if ([Win]::IsWindowVisible((Window))) { throw 'Started with a window.' }
  Write-Host 'ok: starts hidden'
  $second = Start-App $exe
  Wait-For 'opening it again shows it' { $second.HasExited -and [Win]::IsWindowVisible((Window)) }
  [Win]::PostMessage((Window), $close, 0, 0) | Out-Null
  Wait-For 'closing hides' { -not [Win]::IsWindowVisible((Window)) }
  Start-Sleep -Seconds 2
  if ($first.HasExited) { throw 'Closing ended it.' }

  # A newer version, extracted to another folder.
  $newer = Join-Path $env:RUNNER_TEMP 'newer'
  Copy-Item $Folder $newer -Recurse -Force
  $newExe = Join-Path $newer 'localflies.exe'
  $silent = Start-App $newExe '--tray'
  Wait-For 'at sign-in the other folder gives way' { $silent.HasExited }
  $second = Start-App $newExe
  Wait-For 'it asks' { [Win]::FindWindow('#32770', 'localflies') -ne [IntPtr]::Zero }
  # Yes.
  [Win]::PostMessage([Win]::FindWindow('#32770', 'localflies'), 0x0111, 6, 0) | Out-Null
  Wait-For 'the old one quits' { $first.HasExited }
  Wait-For 'the new one shows' { [Win]::IsWindowVisible((Window)) }
  Wait-For 'the entry follows it' { (Entry) -eq "`"$newExe`" --tray" }
  [Win]::PostMessage((Window), [Win]::RegisterWindowMessage('localfiles-quit'), 0, 0) | Out-Null
  Wait-For 'quit ends it' { $second.HasExited }

  # Switched off again.
  '{"start":false,"tray":false}' | Set-Content $settings -Encoding ascii
  $first = Start-App $exe
  Wait-For 'the entry is removed' { -not (Entry) }
} finally {
  Get-Process localflies -ErrorAction SilentlyContinue | Stop-Process -Force
  Remove-ItemProperty $run localflies -ErrorAction SilentlyContinue
  Remove-Item $settings -ErrorAction SilentlyContinue
}
