# Publish vinylcurator.net from the latest sheet export.
#
# RUNS AUTOMATICALLY. Scheduled task "Vinyl Site Publish Queue" fires every
# 2 minutes (PT2M) via publish-launcher.vbs, which wscript runs windowless -
# that launcher is what replaced the bare powershell.exe task whose console
# flash the user found noisy. The task is not retired; only the flash is.
# The "Publish Vinyl Site" desktop shortcut runs this with -Manual for an
# immediate, visible run.
#
# It logs ONLY when it publishes or fails, so silence in autopublish.log
# means "nothing to do", never "not running". To check it is alive, ask the
# task: Get-ScheduledTaskInfo -TaskName 'Vinyl Site Publish Queue' reports
# LastRunTime and LastTaskResult: 0 = nothing to do or published, 1 = the
# build failed this time (it tries again), 2 = held after three failures
# (OI-275: the launcher now waits and hands this script's exit code on - with
# "0, False" it had always been wscript's own 0). Reading the log inside the
# 2-minute window and concluding the watcher is dead is a mistake already
# made once, at the cost of a redundant manual build.
#
# AND IT REPORTS INTO DRIVE, WHERE THE SHEET CAN READ IT (OI-275):
# publish-status.json beside the export - see Write-Status below.
#
# Reads the export's "generated" stamp; when it differs from the last
# published stamp, runs build.ps1 -Push. -Manual shows progress in the
# console, always attempts (ignores the automatic 3-strike hold), and
# waits for a key so the result can be read. Log: autopublish.log here.
# Delete .autopublish-state.json to force a republish.

param([switch]$Manual)

$Site = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataFile = 'G:\My Drive\Vinyl Curator Website\collection.json'
$RequestFile = 'G:\My Drive\Vinyl Curator Website\publish-request.json'
$StateFile = Join-Path $Site '.autopublish-state.json'
$LogFile = Join-Path $Site 'autopublish.log'
$StatusFile = 'G:\My Drive\Vinyl Curator Website\publish-status.json'
$BuildStamp = Join-Path $Site 'build.json'
$HeartbeatMinutes = 60

function Log([string]$msg) {
  Add-Content -Path $LogFile -Encoding UTF8 -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $msg)
  if ($Manual) { Write-Host $msg }
}
function Finish([int]$code) {
  if ($Manual) { Read-Host 'Press Enter to close' | Out-Null }
  exit $code
}
function Save-State {
  @{ published = $state.published; attempted = $state.attempted; attempts = $state.attempts
     failure = $state.failure; guide = $state.guide; alerted = $state.alerted; alertTries = $state.alertTries; alertNote = $state.alertNote } |
    ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
}

# THE WATCHER REPORTS INTO DRIVE, WHERE THE SHEET CAN READ IT (OI-275; the owner, 2026-11-29: "All of it
# (Recommended)", then "Hourly, listed only (Recommended)"). publish-status.json beside the export and the request:
# the export it answers (requested, generated), its state (waiting | building | published | failed | holding | idle),
# when the state was reached, the attempts, the commit and album count of a publish, the build's reasons on a failure
# and its WARNING lines, and a heartbeat. Rewritten whenever the state moves and on every tick a request waits for its
# export to sync; otherwise only the heartbeat, at most hourly - so a dead task or a PC that stopped publishing shows in
# the sheet's daily audit (listed there, never counted: the PC off overnight is normal). Written without a byte-order
# mark (the sheet reads it with JSON.parse) and never fatal: a status that cannot be written leaves the publish as is.
function Get-UtcNow { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }
function Read-Status {
  try { if (Test-Path $StatusFile) { return ([IO.File]::ReadAllText($StatusFile, [Text.Encoding]::UTF8) | ConvertFrom-Json) } } catch {}
  return $null
}
function Get-StatusFrom($old) {
  $s = @{ requested = ''; generated = ''; state = ''; at = ''; attempts = 0; commit = ''; albums = 0; reasons = @(); warnings = @() }
  if ($old) {
    foreach ($k in @('requested', 'generated', 'state', 'at', 'commit')) { $s[$k] = [string]$old.$k }
    try { $s.attempts = [int]$old.attempts } catch {}
    try { $s.albums = [int]$old.albums } catch {}
    $s.reasons = @($old.reasons); $s.warnings = @($old.warnings)
  }
  return $s
}
function Write-Status([hashtable]$s) {
  try {
    $o = [ordered]@{ requested = [string]$s.requested; generated = [string]$s.generated; state = [string]$s.state
                     at = [string]$s.at; heartbeat = (Get-UtcNow); attempts = [int]$s.attempts
                     commit = [string]$s.commit; albums = [int]$s.albums
                     reasons = @(@($s.reasons) | Where-Object { $_ } | Select-Object -First 40)
                     warnings = @(@($s.warnings) | Where-Object { $_ } | Select-Object -First 40) }
    [IO.File]::WriteAllText($StatusFile, (ConvertTo-Json $o -Depth 4) + "`n", (New-Object Text.UTF8Encoding $false))
  } catch {}
}
# A state reached now: the old fields kept unless $over replaces them.
function Set-Status([string]$state, [hashtable]$over) {
  $s = Get-StatusFrom (Read-Status)
  $s.state = $state; $s.at = (Get-UtcNow)
  if ($over) { foreach ($k in $over.Keys) { $s[$k] = $over[$k] } }
  Write-Status $s
}
# A quiet tick: the heartbeat alone, at most once in $HeartbeatMinutes.
function Update-Heartbeat {
  $old = Read-Status
  if ($old -and $old.heartbeat) {
    try {
      $hb = [DateTime]::Parse([string]$old.heartbeat, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
      if (([DateTime]::UtcNow - $hb).TotalMinutes -lt $HeartbeatMinutes) { return }
    } catch {}
  }
  $s = Get-StatusFrom $old
  if (-not $s.state) { $s.state = 'idle'; $s.at = (Get-UtcNow) }
  Write-Status $s
}
# The build's WARNING lines, without the word.
function Get-BuildWarnings($lines) {
  @(@($lines | ForEach-Object { ([string]$_).TrimEnd() }) | Where-Object { $_ -match '^WARNING: ' } |
    ForEach-Object { $_.Substring(9) } | Select-Object -Unique -First 40)
}

# A held export (3 failed attempts) is emailed once - see publish-alert.ps1.
# An email that does not go is tried again on the next ticks, five times in all.
try { . (Join-Path $Site 'publish-alert.ps1') } catch {}
function Send-HoldAlert([string]$gen) {
  if (-not (Get-Command Send-PublishAlert -ErrorAction SilentlyContinue)) { return }
  if ($state.alerted -eq $gen -or $state.alertTries -ge 5) { return }
  if (-not (Test-Path $AlertFile)) {   # not set up: say so once per export, keep the tries
    if ($state.alertNote -ne $gen) {
      $state.alertNote = $gen; Save-State
      Log "ALERT EMAIL NOT SENT: not set up - run setup-publish-alert.ps1"
    }
    return
  }
  $mail = New-HoldAlert $gen $state.published $state.failure $state.guide (Get-AlertSheetUrl) $LogFile
  $why = Send-PublishAlert $mail.Subject $mail.Body
  if ($why -eq '') {
    $state.alerted = $gen; $state.alertTries = 0
    Log "alert email sent for $gen"
  } else {
    $state.alertTries = $state.alertTries + 1
    Log ("ALERT EMAIL NOT SENT (try " + $state.alertTries + " of 5): " + $why)
  }
  Save-State
}

# Skip when Drive is not mounted or the file is mid-sync.
try {
  if (-not (Test-Path $DataFile)) {
    if ($Manual) { Write-Host "Export file not found: $DataFile (is Google Drive running?)" }
    Finish 0
  }
  $json = [IO.File]::ReadAllText($DataFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $gen = [string]$json.generated
  if ($gen -eq '') { Finish 0 }
} catch {
  if ($Manual) { Write-Host 'Could not read the export (mid-sync?) - try again in a minute.' }
  Finish 0
}

$state = @{ published = ''; attempted = ''; attempts = 0; failure = ''; guide = ''; alerted = ''; alertTries = 0; alertNote = '' }
if (Test-Path $StateFile) {
  try {
    $s = Get-Content -Raw $StateFile | ConvertFrom-Json
    $state.published = [string]$s.published
    $state.attempted = [string]$s.attempted
    $state.attempts = [int]$s.attempts
    $state.failure = [string]$s.failure
    $state.guide = [string]$s.guide
    $state.alerted = [string]$s.alerted
    $state.alertTries = [int]$s.alertTries
    $state.alertNote = [string]$s.alertNote
  } catch {}
}
# Scheduled (windowless) mode acts ONLY on a publish request queued by the
# sheet's "Website > Publish Vinyl Site..." item; the desktop shortcut
# (-Manual) publishes the latest export regardless.
$reqGen = ''
if (-not $Manual) {
  try {
    if (-not (Test-Path $RequestFile)) { Update-Heartbeat; exit 0 }
    $req = Get-Content -Raw $RequestFile | ConvertFrom-Json
    $reqGen = [string]$req.generated
  } catch { Update-Heartbeat; exit 0 }
  if ($reqGen -eq '' -or $reqGen -eq $state.published) { Update-Heartbeat; exit 0 }
  if ($reqGen -ne $gen) {   # export file still syncing - next tick
    Set-Status 'waiting' @{ requested = $reqGen; generated = $gen; reasons = @('the export asked for has not reached this PC yet (Drive for Desktop still syncing)') }
    exit 0
  }
}

if ($gen -eq $state.published) {
  if ($Manual) { Write-Host "Site is already up to date with the latest export ($gen)." }
  Finish 0
}
if (-not $Manual -and $gen -eq $state.attempted -and $state.attempts -ge 3) {
  Send-HoldAlert $gen
  Update-Heartbeat
  exit 2
}

Log "new export detected (generated $gen) - building"
Set-Status 'building' @{ requested = $(if ($reqGen) { $reqGen } else { $gen }); generated = $gen; attempts = $state.attempts; reasons = @(); warnings = @() }
try { git -C $Site pull --rebase --autostash | Out-Null } catch {}
if ($Manual) {
  & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Site 'build.ps1') -Push *>&1 |
    Tee-Object -Variable buildOut | Out-Host
  $buildOut | Out-String -Stream | Out-File -FilePath $LogFile -Append -Encoding utf8
} else {
  & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Site 'build.ps1') -Push *>&1 |
    Out-String -Stream | Tee-Object -Variable buildOut | Out-File -FilePath $LogFile -Append -Encoding utf8
}
$buildCode = $LASTEXITCODE
$warn = @(); try { $warn = Get-BuildWarnings $buildOut } catch {}
$askedFor = $(if ($reqGen) { $reqGen } else { $gen })
if ($buildCode -eq 0) {
  $state.published = $gen; $state.attempted = ''; $state.attempts = 0; $state.failure = ''; $state.guide = ''
  Log "published $gen"
  # a git that prints nothing gives $null, never '' (PowerShell 5.1) - read so that no answer is ''
  $commit = ''; try { $c = @(git -C $Site rev-parse --short HEAD 2>$null) | Select-Object -First 1; if ($c) { $commit = ([string]$c).Trim() } } catch {}
  $albums = 0; try { $albums = [int]([IO.File]::ReadAllText($BuildStamp) | ConvertFrom-Json).albums } catch {}
  try { Set-Status 'published' @{ requested = $askedFor; generated = $gen; attempts = 0; commit = $commit; albums = $albums; reasons = @(); warnings = $warn } } catch {}
} else {
  if ($state.attempted -ne $gen) { $state.attempts = 0; $state.alertTries = 0 }   # a new export starts its own count
  $state.attempted = $gen; $state.attempts = $state.attempts + 1
  try { $state.failure = Get-FailureSummary $buildOut } catch { $state.failure = '' }
  try { $state.guide = Get-ProseGuidance $buildOut $json.albums } catch { $state.guide = '' }
  Log ("BUILD/PUSH FAILED (attempt " + $state.attempts + " of 3) - see output above")
  if ($state.attempts -ge 3) { Log "holding until a new export appears" }
  $why = @(([string]$state.failure) -split "`r?`n" | Where-Object { $_ })
  try { Set-Status $(if ($state.attempts -ge 3) { 'holding' } else { 'failed' }) @{ requested = $askedFor; generated = $gen; attempts = $state.attempts; reasons = $why; warnings = $warn } } catch {}
}
Save-State
if ($buildCode -ne 0 -and $state.attempts -ge 3 -and -not $Manual) { Send-HoldAlert $gen }

# Cap the log.
try {
  $lines = @(Get-Content $LogFile)
  if ($lines.Count -gt 800) { $lines[-500..-1] | Set-Content $LogFile -Encoding UTF8 }
} catch {}

# The exit code the launcher hands to the task (OI-275): 0 nothing to do or published, 1 the build failed this time,
# 2 held after three failures.
Finish $(if ($buildCode -eq 0) { 0 } elseif ($state.attempts -ge 3) { 2 } else { 1 })
