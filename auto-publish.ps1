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
#
# ONE RUN, SEVERAL LANES (OI-118). The owner's site is the first lane, exactly
# as before. Then each PRIVATE site in the registry (tenants.json, in the
# private ops repo beside this one) gets its turn, through the same code:
#   on request   a site with an export of its own (collection-<id>.json) is
#                published when its sheet queues publish-request-<id>.json
#   daily        "publish": "daily" on a site showing the owner's own export: it
#                follows what the owner last PUBLISHED, at most once in 24 hours
#   never        "publish": "manual", a suspended or removed site, or one that
#                shows another site's export and says nothing
# At most one build a tick, and none in a tick that built the owner's site, so a
# run stays inside the task's 30-minute limit and the owner's publish never
# waits behind more than one other. The oldest request goes first. A lane keeps
# its own state, log, hold after three failures, alert email and
# publish-status-<id>.json, so one site's failure stops no other. A private
# lane's state and log live under %LOCALAPPDATA%\vinyl-private\.watch, never in
# this public repo; the task's exit code stays the owner's lane's.
#   .\auto-publish.ps1 -Manual -Tenant <id>   publishes one private site now
#
# A build cut off part way (the PC slept or restarted, or the run reached the
# time limit) is counted as a failed attempt on the next tick, so it is tried
# again and then held and emailed, never repeated for ever in silence.

param([switch]$Manual, [string]$Tenant = '')

$Site = Split-Path -Parent $MyInvocation.MyCommand.Path
$WebsiteDir = 'G:\My Drive\Vinyl Curator Website'
$PrivateRoot = Join-Path $env:LOCALAPPDATA 'vinyl-private'
$WatchDir = Join-Path $PrivateRoot '.watch'
$OwnerState = Join-Path $Site '.autopublish-state.json'
$OwnerLog = Join-Path $Site 'autopublish.log'
$HeartbeatMinutes = 60
$DailyHours = 24

# The lane being run: Set-Lane points every path below at it. $LaneCode is the lane's answer (0 nothing to do or
# published, 1 the build failed this time, 2 held); $LaneBuilt says a build ran in this process.
$Lane = $null; $LaneCode = 0; $LaneBuilt = $false
$DataFile = ''; $RequestFile = ''; $StateFile = ''; $LogFile = ''; $StatusFile = ''; $BuildStamp = ''; $state = @{}

function New-Lane([string]$id, [string]$kind, [string]$name, [string]$dataName) {
  $tail = if ($id) { "-$id" } else { '' }
  return [pscustomobject]@{ id = $id; kind = $kind; name = $name
    data = (Join-Path $WebsiteDir $dataName); request = (Join-Path $WebsiteDir "publish-request$tail.json")
    status = (Join-Path $WebsiteDir "publish-status$tail.json")
    state = $(if ($id) { Join-Path $WatchDir "$id.json" } else { $OwnerState })
    log = $(if ($id) { Join-Path $WatchDir "$id.log" } else { $OwnerLog })
    stamp = $(if ($id) { Join-Path $PrivateRoot "$id\build.json" } else { Join-Path $Site 'build.json' }) }
}
function Set-Lane($l) {
  $script:Lane = $l; $script:LaneCode = 0
  $script:DataFile = $l.data; $script:RequestFile = $l.request; $script:StatusFile = $l.status
  $script:StateFile = $l.state; $script:LogFile = $l.log; $script:BuildStamp = $l.stamp
  $script:state = @{ published = ''; publishedAt = ''; building = ''; attempted = ''; attempts = 0; failure = ''; guide = ''
                     alerted = ''; alertTries = 0; alertNote = '' }
  if ($l.id -and -not (Test-Path $WatchDir)) { New-Item -ItemType Directory $WatchDir -Force | Out-Null }
  if (Test-Path $l.state) {
    try {
      $s = Get-Content -Raw $l.state | ConvertFrom-Json
      foreach ($k in @('published', 'publishedAt', 'building', 'attempted', 'failure', 'guide', 'alerted', 'alertNote')) { $script:state[$k] = [string]$s.$k }
      $script:state.attempts = [int]$s.attempts
      $script:state.alertTries = [int]$s.alertTries
    } catch {}
  }
}

function Log([string]$msg) {
  $stamped = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  '
  Add-Content -Path $LogFile -Encoding UTF8 -Value ($stamped + $msg)
  if ($Lane.id) { Add-Content -Path $OwnerLog -Encoding UTF8 -Value ($stamped + "[$($Lane.id)] " + $msg) }   # one line there, the build's output here
  if ($Manual) { Write-Host $msg }
}
function Finish([int]$code) {
  if ($Manual) { Read-Host 'Press Enter to close' | Out-Null }
  exit $code
}
function Save-State {
  $o = [ordered]@{}
  foreach ($k in @('published', 'publishedAt', 'building', 'attempted', 'attempts', 'failure', 'guide', 'alerted', 'alertTries', 'alertNote')) { $o[$k] = $state[$k] }
  ConvertTo-Json $o | Set-Content -Path $StateFile -Encoding UTF8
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
                     published = [string]$script:state.published; publishedAt = [string]$script:state.publishedAt   # Set-Status names its own $state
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
# A quiet tick: the heartbeat alone, at most once in $HeartbeatMinutes. The owner's lane speaks for the watcher; a
# private lane's status is written only when its state moves.
function Update-Heartbeat {
  if ($Lane.id) { return }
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
  $sheet = $(if ($Lane.id) { '' } else { Get-AlertSheetUrl })   # the saved link is the owner's sheet, never a private site's
  $mail = New-HoldAlert $gen $state.published $state.failure $state.guide $sheet $LogFile $Lane.name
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

# A build that failed, or was cut off: counted against this export, which is held after three.
function Add-Failure([string]$gen, [string]$why, [string]$guide) {
  if ($state.attempted -ne $gen) { $state.attempts = 0; $state.alertTries = 0 }   # a new export starts its own count
  $state.attempted = $gen; $state.attempts = $state.attempts + 1
  $state.failure = $why; $state.guide = $guide
}
function Get-FailureState { if ($state.attempts -ge 3) { 'holding' } else { 'failed' } }
function Get-Reasons { @(([string]$state.failure) -split "`r?`n" | Where-Object { $_ }) }

# One publish of one site at a time on this PC, whoever starts it (the task, the desktop shortcut): a named lock Windows
# lets go of by itself when its process ends. The site folder is in the name, so a copy of the site never waits on it.
function Get-LaneLock {
  $sha = [Security.Cryptography.SHA1]::Create()
  try { $h = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($Site + '|' + $Lane.id).ToLowerInvariant()))).Replace('-', '') } finally { $sha.Dispose() }
  $m = New-Object Threading.Mutex($false, "Local\VinylPublish-$h")
  $got = $false
  try { $got = $m.WaitOne(0) } catch [Threading.AbandonedMutexException] { $got = $true }   # its last holder died: it is ours
  if ($got) { return $m }
  $m.Dispose(); return $null
}

function Invoke-Lane($l) {
  Set-Lane $l
  $lock = Get-LaneLock
  if (-not $lock) {
    if ($Manual) { Write-Host "Another publish of $($Lane.name) is running - try again in a few minutes." }
    return
  }
  try { Step-Lane } finally { try { $lock.ReleaseMutex() } catch {}; $lock.Dispose() }
}

# One lane's tick. It leaves its answer in $LaneCode.
function Step-Lane {
  # Skip when Drive is not mounted or the file is mid-sync.
  try {
    if (-not (Test-Path $DataFile)) {
      if ($Manual) { Write-Host "Export file not found: $DataFile (is Google Drive running?)" }
      return
    }
    $json = [IO.File]::ReadAllText($DataFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $gen = [string]$json.generated
    if ($gen -eq '') { return }
  } catch {
    if ($Manual) { Write-Host 'Could not read the export (mid-sync?) - try again in a minute.' }
    return
  }

  # Scheduled (windowless) mode acts ONLY on a publish request queued by the
  # sheet's "Website > Publish Vinyl Site..." item; the desktop shortcut
  # (-Manual) publishes the latest export regardless.
  $reqGen = ''
  if (-not $Manual -and $Lane.kind -eq 'daily') {
    # A site showing the owner's export follows what the owner PUBLISHED - never an export still waiting for its own
    # publish, or one the build refused - and at most once in $DailyHours.
    $live = ''; try { $live = [string](Get-Content -Raw $OwnerState | ConvertFrom-Json).published } catch {}
    if ($live -eq '' -or $gen -ne $live) { return }
    try {
      $last = [DateTime]::Parse([string]$state.publishedAt, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
      if (([DateTime]::UtcNow - $last).TotalHours -lt $DailyHours) { return }
    } catch {}   # never published by the watcher: due
  } elseif (-not $Manual) {
    try {
      if (-not (Test-Path $RequestFile)) { Update-Heartbeat; return }
      $req = Get-Content -Raw $RequestFile | ConvertFrom-Json
      $reqGen = [string]$req.generated
    } catch { Update-Heartbeat; return }
    if ($reqGen -eq '' -or $reqGen -eq $state.published) { Update-Heartbeat; return }
    if ($reqGen -ne $gen) {   # export file still syncing - next tick
      Set-Status 'waiting' @{ requested = $reqGen; generated = $gen; reasons = @('the export asked for has not reached this PC yet (Drive for Desktop still syncing)') }
      return
    }
  }

  if ($gen -eq $state.published) {
    if ($Manual) { Write-Host "Site is already up to date with the latest export ($gen)." }
    return
  }
  $askedFor = $(if ($reqGen) { $reqGen } else { $gen })
  # The last build of this export never came back (the lock is ours, so it is not running): a failed attempt.
  if ($state.building -eq $gen) {
    $state.building = ''
    Add-Failure $gen "the build was cut off before it finished - the PC slept or restarted, or the run reached the task's 30-minute limit" ''
    Log ("BUILD CUT OFF (attempt " + $state.attempts + " of 3)")
    Set-Status (Get-FailureState) @{ requested = $askedFor; generated = $gen; attempts = $state.attempts; reasons = (Get-Reasons); warnings = @() }
    Save-State
  }
  if (-not $Manual -and $gen -eq $state.attempted -and $state.attempts -ge 3) {
    Send-HoldAlert $gen
    Update-Heartbeat
    $script:LaneCode = 2
    return
  }

  $script:LaneBuilt = $true
  Log "new export detected (generated $gen) - building"
  $state.building = $gen; Save-State
  Set-Status 'building' @{ requested = $askedFor; generated = $gen; attempts = $state.attempts; reasons = @(); warnings = @() }
  $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Site 'build.ps1'), '-Push')
  if ($Lane.id) { $argv += @('-Tenant', $Lane.id) }   # a private site is synced to its own bucket and touches no repo
  else { try { git -C $Site pull --rebase --autostash | Out-Null } catch {} }
  if ($Manual) {
    & powershell @argv *>&1 | Tee-Object -Variable buildOut | Out-Host
    $buildCode = $LASTEXITCODE
    $buildOut | Out-String -Stream | Out-File -FilePath $LogFile -Append -Encoding utf8
  } else {
    & powershell @argv *>&1 | Out-String -Stream | Tee-Object -Variable buildOut | Out-File -FilePath $LogFile -Append -Encoding utf8
    $buildCode = $LASTEXITCODE
  }
  $state.building = ''
  $warn = @(); try { $warn = Get-BuildWarnings $buildOut } catch {}
  if ($buildCode -eq 0) {
    $state.published = $gen; $state.publishedAt = (Get-UtcNow); $state.attempted = ''; $state.attempts = 0; $state.failure = ''; $state.guide = ''
    Log "published $gen"
    # a git that prints nothing gives $null, never '' (PowerShell 5.1) - read so that no answer is ''
    $commit = ''
    if (-not $Lane.id) { try { $c = @(git -C $Site rev-parse --short HEAD 2>$null) | Select-Object -First 1; if ($c) { $commit = ([string]$c).Trim() } } catch {} }
    $albums = 0; try { $albums = [int]([IO.File]::ReadAllText($BuildStamp) | ConvertFrom-Json).albums } catch {}
    try { Set-Status 'published' @{ requested = $askedFor; generated = $gen; attempts = 0; commit = $commit; albums = $albums; reasons = @(); warnings = $warn } } catch {}
  } else {
    $why = ''; try { $why = Get-FailureSummary $buildOut } catch {}
    $guide = ''; try { $guide = Get-ProseGuidance $buildOut $json.albums } catch {}
    Add-Failure $gen $why $guide
    Log ("BUILD/PUSH FAILED (attempt " + $state.attempts + " of 3) - see output above")
    if ($state.attempts -ge 3) { Log "holding until a new export appears" }
    try { Set-Status (Get-FailureState) @{ requested = $askedFor; generated = $gen; attempts = $state.attempts; reasons = (Get-Reasons); warnings = $warn } } catch {}
  }
  Save-State
  if ($buildCode -ne 0 -and $state.attempts -ge 3 -and -not $Manual) { Send-HoldAlert $gen }

  # Cap the log.
  try {
    $lines = @(Get-Content $LogFile)
    if ($lines.Count -gt 800) { $lines[-500..-1] | Set-Content $LogFile -Encoding UTF8 }
  } catch {}

  # 0 nothing to do or published, 1 the build failed this time, 2 held after three failures (OI-275).
  $script:LaneCode = $(if ($buildCode -eq 0) { 0 } elseif ($state.attempts -ge 3) { 2 } else { 1 })
}

# The private sites the watcher publishes, the oldest request first and the daily ones last; -All lists every one
# -Tenant can name. The registry is read afresh each tick, so a new site needs no change here. A public
# site's pages are committed with the owner's, so only a private one has a lane of its own.
function Get-PrivateLanes([switch]$All) {
  $f = Join-Path (Join-Path (Split-Path -Parent $Site) 'vinyl-archive-ops') 'tenants.json'
  if (-not (Test-Path $f)) { return @() }
  $reg = [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $lanes = foreach ($t in @($reg.tenants)) {
    $id = [string]$t.slug; $how = [string]$t.publish
    if ($t.private -ne $true -or $id -cnotmatch '^[a-z0-9][a-z0-9-]*$' -or $id -eq 'owner') { continue }
    $own = ([string]$t.dataFile -eq "collection-$id.json")
    $kind = if ($own) { 'request' } else { 'daily' }
    $label = [string]$t.name + " ($id.vinylcurator.net)"
    $lane = New-Lane $id $kind $label ([string]$t.dataFile)
    if (-not $All) {
      if (@('suspended', 'removed') -contains [string]$t.status -or $how -eq 'manual') { continue }
      if (-not $own -and $how -ne 'daily') { continue }
      if ($own -and -not (Test-Path $lane.request)) { continue }
    }
    $asked = ''
    if ($own) { try { $asked = [string](Get-Content -Raw $lane.request -ErrorAction Stop | ConvertFrom-Json).requested } catch {} }
    $lane | Add-Member -NotePropertyName order -NotePropertyValue $(if ($own) { "1 $asked" } else { '2' })
    $lane
  }
  return @($lanes | Sort-Object order, id)
}

if ($Tenant -and $Tenant -ne 'owner') {
  $one = $null
  try { $one = Get-PrivateLanes -All | Where-Object { $_.id -eq $Tenant } | Select-Object -First 1 } catch {}
  if (-not $one) { Write-Host "No private site '$Tenant' in tenants.json."; Finish 1 }
  Invoke-Lane $one
  Finish $LaneCode
}

Invoke-Lane (New-Lane '' 'owner' 'vinylcurator.net' 'collection.json')
$ownerCode = $LaneCode
if (-not $Manual -and -not $LaneBuilt) {
  # Nothing here may change the owner's answer: a lane that throws is logged and the next one gets its turn.
  $lanes = @()
  try { $lanes = @(Get-PrivateLanes) } catch { Log ('private sites skipped: the registry could not be read (' + $_.Exception.Message + ')') }
  foreach ($l in $lanes) {
    try { Invoke-Lane $l } catch { Log ('the watcher failed on this site: ' + $_.Exception.Message) }
    if ($LaneBuilt) { break }
  }
}
# The exit code the launcher hands to the task (OI-275) is the owner's lane's.
Finish $ownerCode
