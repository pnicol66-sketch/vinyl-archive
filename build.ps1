# Vinyl Curator archive site builder (PowerShell 5.1, no dependencies).
#
# Reads the sheet's whitelisted export (collection.json on the Drive mount)
# plus the album photo folders, resizes photos to web size (which also strips
# EXIF/GPS - required), and renders the static site into this repo.
#
#   .\build.ps1           build only (eyeball locally via serve.ps1)
#   .\build.ps1 -Push     build, then git add/commit/push (publishes)
#   .\build.ps1 -Force    ignore the per-album manifests AND the source folder
#                         scan cache: re-scan every folder, rebuild every photo
#   .\build.ps1 -CheckOnly [-Data <file>]
#                         run the export guards below and stop - nothing is
#                         built or written. -Data checks another export file
#                         (a copy) and is refused without -CheckOnly, so a
#                         stray file can never be built or published.
#   .\build.ps1 -PlanFolder <album photo folder>
#                         print the gallery a build would publish from that one
#                         folder (output names in order, captions, sources, what
#                         is left out and why) and stop - no export is read and
#                         nothing is built or written.
#
# PRICE GUARD: the export already whitelists fields, but this script refuses
# to build if any price-like key or any $-amount appears anywhere in the
# data - album pages double as marketplace link targets and must stay
# price-free.

param([switch]$Push, [switch]$Force, [switch]$AllowEmpty, [string]$Tenant = 'owner', [switch]$All,
      [switch]$CheckOnly, [string]$Data, [string]$PlanFolder)

$ErrorActionPreference = 'Stop'
if ($Data -and -not $CheckOnly) { throw '-Data is for -CheckOnly runs only: a build publishes the sheet export, never another file.' }
if ($CheckOnly -and ($Push -or $All)) { throw '-CheckOnly builds nothing, so it takes neither -Push nor -All.' }
if ($PlanFolder -and ($Push -or $All -or $CheckOnly -or $Data)) { throw '-PlanFolder reads one photo folder and builds nothing, so it takes no other switch.' }
Add-Type -AssemblyName System.Drawing
$Elapsed = [Diagnostics.Stopwatch]::StartNew()

# ---------- config ----------
# The Website export folder on the Drive mount. Each tenant's data file lives
# here (owner: collection.json; a client: collection-<slug>.json); the specific
# file is chosen from the tenant registry below. $DataFile is set there.
$WebsiteDataDir = 'G:\My Drive\Vinyl Curator Website'
# My Drive on the Drive mount: an album's folderPath in the export (its folder's names from below My Drive down to
# the folder itself, OI-101) is opened under it, exactly.
$MyDriveRoot = 'G:\My Drive'
# Where a folder is looked for by NAME, for an album the export gives no path (an export written before OI-101, or a
# folder whose path the sheet could not read): the import folder only. The DEV sheet's folder ('Vinyl Curator Dev')
# was the second root until 2026-11-19, and held older copies of three published albums' folders, which a build
# would have published had the production folder been missing.
$PhotoRoots = @('G:\My Drive\Vinyl Curator')
$WebEdge    = 1600   # max long edge, web size
$ThumbEdge  = 480    # max long edge, thumbnails
$JpegQ      = 82
$ShotNums   = @('01','03','05','06','08','10','12','14','16','18','20','22','23','24','25')
# Gallery order (mirrors websiteImageUrls_ in the sheet script): covers,
# then each side's label followed by its vinyl surface shot (22-25),
# matrix close-ups last. A box set's LP files take their places in the same
# order (THE GALLERY ORDER, $ShotPlace, beside Get-FolderScan below).
$ShotOrder  = @('01','03','05','06','22','08','23','10','24','12','25','14','16','18','20')

# Corner ownership watermark, on both the web-size images and the thumbs.
# Sized to stay inside eBay's attribution-watermark rule (<=5% of image
# area, <=50% opacity, corner placement). Discogs listing photo uploads
# must use the CLEAN full-res originals from Drive - Discogs allows no
# watermarks of any kind on item photos.
$Watermark  = 'vinylcurator.net'

# Sold records have their own index page (/sold/, 2026-08-21) - the archive
# keeps the documentation of records it no longer holds. Their matrix
# transcriptions are archive content and stay indexable by default; every
# record eventually sells, so noindexing them would progressively remove the
# archive from search. Flip to $true only if Sold pages should be hidden from
# crawlers - note that also drops them from /sold/, since the card dispatch
# treats a noindexed row as unlisted.
$NoindexSold = $false

# Contact address, split so the raw HTML never contains the assembled
# address (site.js joins the parts at load - keeps scrapers off it).
# contact@vinylcurator.net is a Porkbun forward to the owner's Gmail.
$MailUser   = 'contact'
$MailDomain = 'vinylcurator.net'

# Image host. Album photos are served from Cloudflare R2 at this origin, NOT
# from GitHub Pages: the generated HTML references absolute URLs here, and
# -Push syncs the photos up to the bucket instead of committing them (Pages
# cannot hold the collection at scale - see vinyl-site-multitenancy-design.md).
# The sheet export can override per-build via site.assetBaseUrl; this is the
# fallback for a build whose export predates that field.
$AssetBaseDefault = 'https://img.vinylcurator.net'
$R2Remote         = 'r2:vinyl-img/albums'
# Private client sites (Phase P) sync their whole tree to this bucket, keyed by
# the client's subdomain label. The rclone `r2` remote's token must have access
# to it (broaden the token to cover both buckets, or use an account-scoped one).
$ClientBucket     = 'vinyl-client'

$Site   = Split-Path -Parent $MyInvocation.MyCommand.Path
# $Albums (this tenant's album output dir) is set from the tenant registry below.

# Middle dot as a code point: PS 5.1 reads BOM-less .ps1 files as ANSI, so a
# literal multi-byte character here would mojibake into the output.
$mid = [string][char]0x00B7
# Em dash, same reason - used in the section-header ledes below.
$dash = [string][char]0x2014

# Local config (gitignored - machine paths, and the prose guard's patterns):
# extra photo roots, per-album folder overrides for albums whose photos don't
# resolve, and "proseGuard" (see PROSE GUARD below - required, the build
# refuses without it):
#   { "photoRoots": ["D:\\More Albums"],
#     "folderOverrides": { "<album slug>": "C:\\full\\path\\to\\album folder" },
#     "proseGuard": { "source": "...", "domain": "...", "process": "...", "shops": "...", "ids": "...",
#                     "short": "...", "shortFields": [ "year", ... ],
#                     "check": "...", "checkFields": [ "lpNotes", ... ], "checkOn": false } }
$ConfigFile = Join-Path $Site 'build.config.json'
$FolderOverrides = @{}
if (Test-Path $ConfigFile) {
  $cfg = [IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
  if ($cfg.photoRoots) { $PhotoRoots = @($PhotoRoots) + @($cfg.photoRoots) }
  if ($cfg.folderOverrides) {
    foreach ($p in $cfg.folderOverrides.PSObject.Properties) {
      $FolderOverrides[$p.Name] = [string]$p.Value
    }
  }
}
# The owner's choice of divider for an artist, where the count of their
# records' genres does not give the right answer (a tie, or a majority the
# owner files differently): artist-genres.json, "artists": { "Bo Diddley":
# "Rock" }. COMMITTED, unlike build.config.json (machine-local paths,
# gitignored), so the choice reaches every machine and build. Keyed by the
# name the artist files under (case ignored); the value must be one of the
# $LeadGenres family names or Other, and is applied after the tally.
$ArtistGenreFile = Join-Path $Site 'artist-genres.json'
$ArtistGenreOverrides = @{}
if (Test-Path $ArtistGenreFile) {
  $ag = [IO.File]::ReadAllText($ArtistGenreFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
  if ($ag.artists) {
    foreach ($p in $ag.artists.PSObject.Properties) {
      $ArtistGenreOverrides[$p.Name.Trim().ToLowerInvariant()] = ([string]$p.Value).Trim()
    }
  }
}

# ---------- tenant registry ----------
# Each collection published to this site is a tenant: its own URL prefix, data
# file, asset base and watermark (tenants.json, in the private ops repo). The owner is tenant
# zero with an EMPTY prefix, so every path and URL below is exactly what it was.
# This step scopes the data file, the album output dir, the asset base, the
# watermark and the prune to the chosen tenant; the per-tenant nav / {{ROOT}}
# depth and the multi-tenant build loop are later Phase B steps (B3, B5).
if ([string]::IsNullOrWhiteSpace($Tenant)) { $Tenant = 'owner' }
# The registry describes the private client hosting, so it lives in the PRIVATE
# vinyl-archive-ops repo beside this one (moved 2026-11-12). A build never falls
# back to a guessed owner entry: without the registry it stops and says why. A
# -CheckOnly run builds and writes nothing, so it keeps the owner entry below
# when the registry is not beside it (a copy of this file run on its own).
$TenantsFile = Join-Path (Join-Path (Split-Path -Parent $Site) 'vinyl-archive-ops') 'tenants.json'
if (-not $CheckOnly -and -not $PlanFolder -and -not (Test-Path $TenantsFile)) {
  throw ("tenants.json not found at $TenantsFile - the tenant registry lives in the private " +
    "vinyl-archive-ops repo; clone it beside vinyl-archive.")
}

# -All: build every active tenant, each in its own process. A per-tenant build
# is self-contained (it writes only its own prefix / private staging tree), so
# looping child processes is simpler than threading one pass through N tenants.
# With -Push, each PRIVATE tenant publishes ITSELF to its own private bucket
# (the child's own -Push runs its private-sync branch and returns), and the
# parent does ONE owner image-sync + git push covering the owner + any public
# tenants' committed pages.
if ($All) {
  if (-not (Test-Path $TenantsFile)) { throw 'tenants.json not found - cannot -All.' }
  $regAll = [IO.File]::ReadAllText($TenantsFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $activeTenants = @($regAll.tenants | Where-Object {
    [string]$_.status -ne 'suspended' -and [string]$_.status -ne 'removed' })
  if ($activeTenants.Count -eq 0) { throw 'No active tenants in tenants.json.' }
  foreach ($t in $activeTenants) {
    # Private tenants publish themselves to their own bucket - pass -Push down to
    # them. Public/owner tenants stay build-only; the parent syncs + commits below.
    $pushPrivate = ($Push -and $t.private -eq $true)
    $verb = if ($pushPrivate) { 'Publishing' } else { 'Building' }
    Write-Host ("=== $verb tenant: " + $t.slug + " ===") -ForegroundColor Cyan
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Tenant', [string]$t.slug)
    if ($Force)       { $argv += '-Force' }
    if ($AllowEmpty)  { $argv += '-AllowEmpty' }
    if ($pushPrivate) { $argv += '-Push' }
    & powershell @argv
    if ($LASTEXITCODE -ne 0) { throw ("Tenant build failed: " + $t.slug + " (exit $LASTEXITCODE)") }
  }
  if ($Push) {
    $rclone = (Get-Command rclone -ErrorAction SilentlyContinue).Source
    if (-not $rclone) {
      $rclone = (Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Recurse -Filter rclone.exe -ErrorAction SilentlyContinue |
        Select-Object -First 1).FullName
    }
    if (-not $rclone) { throw 'rclone not found - install it (winget install Rclone.Rclone).' }
    Write-Host "Syncing owner photos to $R2Remote ..." -ForegroundColor DarkGray
    & $rclone sync (Join-Path $Site 'albums') $R2Remote --include '**/*.jpg' --s3-no-check-bucket --transfers 16 --checkers 16 --stats-one-line
    if ($LASTEXITCODE -ne 0) { throw "rclone sync to R2 failed (exit $LASTEXITCODE) - not committing." }
    Push-Location $Site
    try {
      git add -A
      git commit -m ("publish " + (Get-Date -Format 'yyyy-MM-dd') + " (all tenants)")
      git push
    } finally { Pop-Location }
  }
  return
}

$ownerDefault = [pscustomobject]@{ slug = 'owner'; urlPrefix = ''
  dataFile = 'collection.json'; assetBase = $AssetBaseDefault; watermark = 'vinylcurator.net' }
$tenantCfg = $ownerDefault
if (Test-Path $TenantsFile) {
  $reg = [IO.File]::ReadAllText($TenantsFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $tenantCfg = @($reg.tenants) | Where-Object { $_.slug -eq $Tenant } | Select-Object -First 1
  if (-not $tenantCfg) {
    throw ("Unknown tenant '$Tenant' - not in tenants.json (have: " +
      ((@($reg.tenants).slug) -join ', ') + ').')
  }
}
# A PRIVATE tenant (a login-gated client site, Phase P) is served from its own
# subdomain root, with relative image/asset URLs, and is built into a gitignored
# per-client STAGING tree that never enters the public repo - then synced to the
# private R2 bucket. Owner and public tenants build into the site repo itself.
$private = ($tenantCfg.private -eq $true)
$urlPrefix = if ($private) { '' } else { [string]$tenantCfg.urlPrefix }
$DataFile  = Join-Path $WebsiteDataDir ([string]$tenantCfg.dataFile)
if ($Data) { $DataFile = $Data }
if ($private) {
  $OutRoot = Join-Path $env:LOCALAPPDATA ('vinyl-private\' + [string]$tenantCfg.slug)
  if (-not $CheckOnly -and -not $PlanFolder -and -not (Test-Path $OutRoot)) { New-Item -ItemType Directory $OutRoot -Force | Out-Null }
} else {
  $OutRoot = $Site
}
# This tenant's three section output dirs, under its prefix, within the output
# root. Owner (empty prefix, OutRoot = the repo) keeps /albums, /available,
# /sold at the site root exactly as before.
if ($urlPrefix -ne '') {
  $pfx = $urlPrefix -replace '/', '\'
  $Albums       = Join-Path $OutRoot ($pfx + '\albums')
  $AvailableDir = Join-Path $OutRoot ($pfx + '\available')
  $SoldDir      = Join-Path $OutRoot ($pfx + '\sold')
} else {
  $Albums       = Join-Path $OutRoot 'albums'
  $AvailableDir = Join-Path $OutRoot 'available'
  $SoldDir      = Join-Path $OutRoot 'sold'
}
# Watermark comes from the tenant ('' = clean images, the white-label option).
if ($null -ne $tenantCfg.watermark) { $Watermark = [string]$tenantCfg.watermark }

# Per-tenant photo roots. A client's albums live in the client's OWN folder, so a
# client build must search only that folder - never the owner's or another
# client's - or a shared album folder-name could pull the wrong copy. When
# build.config.json defines "tenants": { "<slug>": { "photoRoots": [...] } } for
# this (non-owner) tenant, REPLACE the global roots with the client's; likewise
# folderOverrides. The owner always uses the global roots (unchanged).
#
# A PRIVATE SITE WITH AN EXPORT OF ITS OWN TAKES PHOTOS FROM ITS OWN FOLDERS OR NOT AT ALL (OI-118: the watcher now
# publishes it with nobody looking). $OwnPhotosOnly: with no folder registered the build stops, where it had fallen back
# to the owner's; and the photo folder guard refuses an album whose folder is outside them, whatever path the export
# gives. A site showing the owner's own export (a demo) uses the owner's folders, as before.
#
# And a folder somebody shares reaches this PC as a Drive SHORTCUT, which Drive for Desktop shows as a .lnk file, never
# a folder - so an album could not be opened through it. Expand-PhotoRoots follows each shortcut directly inside a
# registered folder (or standing in its place) to the folder it names.
$OwnPhotosOnly = ($private -and [string]$tenantCfg.dataFile -ne 'collection.json')
function Get-ShortcutFolder([string]$lnk) {
  try {
    $dir = (New-Object -ComObject Shell.Application).NameSpace([IO.Path]::GetDirectoryName($lnk))
    $target = [string]$dir.ParseName([IO.Path]::GetFileName($lnk)).GetLink.Path
    if ($target -and (Test-Path -LiteralPath $target -PathType Container)) { return $target }
  } catch { }
  return ''
}
function Expand-PhotoRoots($roots) {
  $out = New-Object System.Collections.Generic.List[string]
  foreach ($r in @($roots)) {
    $here = [string]$r
    if (-not (Test-Path -LiteralPath $here -PathType Container)) {
      $via = if (Test-Path -LiteralPath "$here.lnk" -PathType Leaf) { Get-ShortcutFolder "$here.lnk" } else { '' }
      if (-not $via) { $out.Add($here); continue }   # kept, so the guard names the folder it looked for
      $here = $via
    }
    $out.Add($here)
    foreach ($l in @(Get-ChildItem -LiteralPath $here -Filter '*.lnk' -File | Sort-Object Name)) {
      $t = Get-ShortcutFolder $l.FullName
      if ($t -and -not $out.Contains($t)) { $out.Add($t) }
    }
  }
  return $out.ToArray()
}
function Test-InPhotoRoots([string]$folder) {
  $f = [IO.Path]::GetFullPath($folder).TrimEnd('\') + '\'
  foreach ($r in $PhotoRoots) {
    if ($f.StartsWith([IO.Path]::GetFullPath($r).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
  }
  return $false
}
$ownRoots = $false
if ($tenantCfg.slug -ne 'owner' -and $cfg -and $cfg.tenants) {
  $tcfg = $cfg.tenants.PSObject.Properties[[string]$tenantCfg.slug]
  if ($tcfg) {
    $tcfg = $tcfg.Value
    if ($tcfg.photoRoots) { $PhotoRoots = @(Expand-PhotoRoots $tcfg.photoRoots); $ownRoots = $true }
    if ($tcfg.folderOverrides) {
      $FolderOverrides = @{}
      foreach ($o in $tcfg.folderOverrides.PSObject.Properties) { $FolderOverrides[$o.Name] = [string]$o.Value }
    }
  }
}
if ($OwnPhotosOnly -and -not $ownRoots) {
  throw ("No photo folder is registered for '$($tenantCfg.slug)' (build.config.json, tenants.$($tenantCfg.slug).photoRoots), " +
    "so its albums would be looked for in the owner's folders. Nothing was built.")
}
# One build of a private site at a time: two at once would write one staging folder. The second waits for the first
# (the onboarding command and the watcher can start together), then builds, mostly from what the first made. A named
# lock Windows lets go of when the process ends; released here as well, for a build run inside an open console.
$BuildLock = $null
function Exit-BuildLock { if ($script:BuildLock) { try { $script:BuildLock.ReleaseMutex() } catch { }; $script:BuildLock.Dispose(); $script:BuildLock = $null } }
trap { if ($script:BuildLock) { try { $script:BuildLock.ReleaseMutex() } catch { } }; break }   # a trap covers the whole script, lines above it too: no function here
if ($private -and -not $CheckOnly -and -not $PlanFolder) {
  $sha = [Security.Cryptography.SHA1]::Create()
  try { $h = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($OutRoot.ToLowerInvariant()))).Replace('-', '') } finally { $sha.Dispose() }
  $BuildLock = New-Object Threading.Mutex($false, "Local\VinylPrivateBuild-$h")
  $mine = $false
  try { $mine = $BuildLock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true }
  if (-not $mine) {
    Write-Host 'Another build of this site is running - waiting for it to finish ...' -ForegroundColor Cyan
    try { $mine = $BuildLock.WaitOne([TimeSpan]::FromMinutes(20)) } catch [Threading.AbandonedMutexException] { $mine = $true }
  }
  if (-not $mine) { $BuildLock.Dispose(); $BuildLock = $null; throw 'Another build of this site has been running for over 20 minutes. Nothing was built.' }
}

# Depth of this tenant's pages below the site root, for the '../' asset/nav
# prefixes ({{ROOT}}). Owner (empty prefix): an album page sits at
# albums/<slug>/ (2 deep) and an index/about at <section>/ (1 deep), so these
# come out '../../' and '../' - exactly as the hardcoded values they replace. A
# client at collections/<slug>/ is two segments deeper.
$prefixDepth = @($urlPrefix -split '/' | Where-Object { $_ -ne '' }).Count
$RootAlbum = '../' * ($prefixDepth + 2)   # album page + withdrawn tombstone
$RootIndex = '../' * ($prefixDepth + 1)   # section index + about

# ---------- helpers ----------
function HtmlEnc([string]$s) { return [System.Net.WebUtility]::HtmlEncode($s) }

# The main genre an index files a record under, for the genre dividers in the
# card grid (owner, 2026-09-22: "just do main/lead genres and consolidate").
# The Genre cell is free text ("jazz/soul", "blues / r&b-soul", "vocal/jazz-soul
# (reggae, soft rock, gospel)"), 28 distinct strings over 178 records, so a
# divider per string would be mostly one-card sections. The LEAD genre decides:
# the cell's parts are read in order (split on "/" and ",", brackets dropped)
# and the first part that names a main genre wins, so "blues/jazz" is Blues and
# "jazz/soul" is Jazz; a part naming none ("vocal") passes to the next. Within
# a part the tests run in this order, so a compound files under the family it
# is a style of: "soul-jazz" and "jazz-funk" are Jazz, "rock & roll" is Rock.
# Stage & screen, soundtrack and spoken word say where or how a record was
# used, not what the music is (owner, 2026-09-22), so they are no family: the
# part passes and the record files under the genre of its music ("stage &
# screen / jazz" is Jazz). A cell naming no main genre at all (a bare
# "Soundtrack") returns '' and counts toward nothing. The CARD files under its
# ARTIST'S main genre - the family most of the artist's records carry, tallied
# over the whole export by $ArtistLead before the card loop - so one artist
# never splits across dividers (owner, 2026-09-22); a bare soundtrack goes
# with its artist the same way, and an artist with nothing to go on is Other.
$LeadGenres = @(
  @('Jazz',           '\bjazz'),
  @('Soul & Funk',    '\bsoul\b|\bfunk|r\s*&\s*b|rhythm\s*(&|and)\s*blues|\bgospel|\bdisco'),
  @('Blues',          '\bblues'),
  # "rock" is bounded so the reggae styles Rocksteady and Rockers reach Reggae
  # (rockabilly stays Rock), and hardcore techno reaches Electronic.
  @('Rock',           '\brock(?!steady|ers\b)|\bpunk|\bhardcore\b(?!\s*techno)|\bmetal|\bgrunge|\bindie|psychedel'),
  @('Pop',            '\bpop\b'),
  @('Classical',      'classical|\bopera|baroque|orchestral|symphon|chamber'),
  @('Folk & Country', '\bfolk|\bcountry|bluegrass|americana'),
  @('Reggae',         'reggae|\bska\b|\bdub\b|rocksteady|\brockers\b'),
  @('Hip Hop',        'hip[\s-]?hop|\brap\b'),
  @('Electronic',     'electronic|techno|\bhouse\b|ambient'),
  @('Latin',          '\blatin|salsa|bossa|samba|mambo'),
  @('World',          '\bworld\b|\bafro|african'))
function LeadGenre([string]$genre) {
  $g = ($genre.ToLowerInvariant() -replace '\([^)]*\)', ' ')
  foreach ($part in ($g -split '[/,]')) {
    foreach ($fam in $LeadGenres) {
      if ($part -match $fam[1]) { return $fam[0] }
    }
  }
  return ''
}
# The name an artist's records file under on the index, lower-cased: the
# sheet's file-under name, else the credit with a leading "The" dropped. The
# card's data-artist sort key and the $ArtistLead tally share it.
function ArtistFileKey($album) {
  $fu = ([string]$album.fileUnder).Trim()
  if (-not $fu) { $fu = ([string]$album.artist).Trim() -replace '^(?i)the\s+', '' }
  return $fu.ToLowerInvariant()
}
function MainGenreCell([string]$genre) {
  return (($genre.Trim() -split ' - ', 2)[0].Trim())
}

function Write-Utf8([string]$path, [string]$text) {
  # LF only: StringBuilder.AppendLine writes the platform's CRLF on Windows, and
  # this repo keeps core.autocrlf off (the asset hashes are of the content), so
  # an unnormalised page would commit every line of every page as changed.
  $text = $text -replace "`r`n", "`n"
  [IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

# The site root's public collection.json: the export with albumId, folderId, folderName and folderPath taken off
# every album (and nothing else changed). Read as JSON and written back, so the keys are removed wherever they sit in
# an album, never matched as text; the album count is checked against the export before anything is written.
$PublicDropKeys = @('albumId', 'folderId', 'folderName', 'folderPath')
function Write-PublicCollection([string]$from, [string]$to) {
  $pub = [IO.File]::ReadAllText($from, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $n = @($pub.albums).Count
  foreach ($a in @($pub.albums)) { foreach ($k in $PublicDropKeys) { $a.PSObject.Properties.Remove($k) } }
  $text = $pub | ConvertTo-Json -Depth 32
  $back = $text | ConvertFrom-Json
  if (@($back.albums).Count -ne $n) { throw "public collection.json: $n albums read, $(@($back.albums).Count) written - not written." }
  foreach ($a in @($back.albums)) {
    foreach ($k in $PublicDropKeys) {
      if ($a.PSObject.Properties.Name -contains $k) { throw "public collection.json: '$k' is still on an album - not written." }
    }
  }
  Write-Utf8 $to $text
}

function Slugify([string]$s) {
  $t = $s.ToLowerInvariant() -replace '[^a-z0-9]+', '-'
  $t = $t.Trim('-')
  if ($t -eq '') { $t = 'x' }
  return $t
}

# Resize + re-encode (drops EXIF incl. GPS). Honors the EXIF orientation tag
# before it is lost so rotated phone shots come out upright. A non-empty $wm
# draws the corner watermark (text height ~3% of the long edge, white at
# ~45% opacity over a faint shadow so it reads on light and dark shots).
#
# A scriptblock rather than a function because it also runs inside worker
# runspaces (Invoke-ResizeBatch below), and a runspace inherits nothing from
# this one - no functions, no variables, no loaded assemblies. Everything it
# needs is a parameter or loaded here. Keep it self-contained.
# One job is one SOURCE photo and produces both of its outputs: the source is
# read off the Drive mount once and JPEG-decoded once, then scaled twice. That
# halves both the reads and the decodes against a job-per-output split.
$ResizeScript = {
  param($jobs, [int]$webEdge, [int]$thumbEdge, [int]$quality, [string]$wm)
  $ErrorActionPreference = 'Stop'
  Add-Type -AssemblyName System.Drawing
  $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() |
    Where-Object { $_.MimeType -eq 'image/jpeg' }
  $ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
  $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter(
    [System.Drawing.Imaging.Encoder]::Quality, [long]$quality)

  # Scale an already-decoded, already-oriented image to $maxEdge and write it
  # out as JPEG. A non-empty $mark draws the corner watermark.
  function Save-Scaled($img, [string]$dst, [int]$maxEdge, [string]$mark, $codec, $ep) {
    $scale = [Math]::Min(1.0, $maxEdge / [double][Math]::Max($img.Width, $img.Height))
    $nw = [int][Math]::Max(1, [Math]::Round($img.Width * $scale))
    $nh = [int][Math]::Max(1, [Math]::Round($img.Height * $scale))
    $bmp = New-Object System.Drawing.Bitmap($nw, $nh)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.DrawImage($img, 0, 0, $nw, $nh)
    if ($mark -ne '') {
      $fs = [Math]::Max(13, [int][Math]::Round([Math]::Max($nw, $nh) * 0.030))
      $font = New-Object System.Drawing.Font('Segoe UI', $fs,
        [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
      $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
      $sz = $g.MeasureString($mark, $font)
      $pad = [Math]::Round($fs * 0.8)
      $x = [float]($nw - $sz.Width - $pad)
      $y = [float]($nh - $sz.Height - $pad)
      $off = [Math]::Max(1, [int][Math]::Round($fs / 14))
      $shadow = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(90, 0, 0, 0))
      $ink = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(115, 255, 255, 255))
      $g.DrawString($mark, $font, $shadow, ($x + $off), ($y + $off))
      $g.DrawString($mark, $font, $ink, $x, $y)
      $font.Dispose(); $shadow.Dispose(); $ink.Dispose()
    }
    $g.Dispose()
    $outStream = New-Object IO.MemoryStream
    $bmp.Save($outStream, $codec, $ep)
    [IO.File]::WriteAllBytes('\\?\' + $dst, $outStream.ToArray())
    $outStream.Dispose()
    $bmp.Dispose()
  }

  foreach ($j in $jobs) {
    # Byte-stream IO with \\?\ paths: long classical titles push source paths
    # past the 260-char Windows limit, which plain GDI+ file calls refuse.
    $srcStream = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes('\\?\' + $j.Src))
    $img = [System.Drawing.Image]::FromStream($srcStream)
    try {
      # Honor the EXIF orientation tag before re-encoding drops it, so rotated
      # phone shots come out upright. Applied once, to the shared decode.
      if ($img.PropertyIdList -contains 274) {
        $o = ($img.GetPropertyItem(274)).Value[0]
        if ($o -eq 3) { $img.RotateFlip([System.Drawing.RotateFlipType]::Rotate180FlipNone) }
        elseif ($o -eq 6) { $img.RotateFlip([System.Drawing.RotateFlipType]::Rotate90FlipNone) }
        elseif ($o -eq 8) { $img.RotateFlip([System.Drawing.RotateFlipType]::Rotate270FlipNone) }
      }
      Save-Scaled $img $j.Web $webEdge $wm $codec $ep
      Save-Scaled $img $j.Thumb $thumbEdge $wm $codec $ep
    } finally { $img.Dispose(); $srcStream.Dispose() }
  }
}
$ResizeScriptText = $ResizeScript.ToString()

# What a worker process runs. Single-quoted here-string: every $ below belongs
# to the worker, not to this script. Kept ASCII-only and written out with a BOM
# so PS 5.1 cannot mis-read it as ANSI.
$WorkerScript = @'
param([string]$lib, [string]$cfgFile, [string]$listFile, [string]$progressFile, [string]$errFile)
$ErrorActionPreference = 'Stop'
try {
  . $lib
  $cfg = Get-Content -Raw $cfgFile | ConvertFrom-Json
  $done = 0
  foreach ($line in [IO.File]::ReadAllLines($listFile)) {
    if ($line -eq '') { continue }
    # '|' is illegal in Windows paths, so it is a safe field separator here.
    $p = $line.Split([char]124)
    & $ResizeScript @([pscustomobject]@{ Src = $p[0]; Web = $p[1]; Thumb = $p[2] }) `
      ([int]$cfg.webEdge) ([int]$cfg.thumbEdge) ([int]$cfg.quality) ([string]$cfg.watermark)
    $done++
    [IO.File]::WriteAllText($progressFile, "$done")
  }
} catch {
  [IO.File]::WriteAllText($errFile, $_.Exception.Message)
  exit 1
}
'@

# Run every pending photo across the worker pool and wait for all of them.
# The wait is the point: the caller writes the manifests immediately after, and
# a manifest is the record that says "these outputs are current". A failure has
# to throw BEFORE that write, exactly as the old sequential path did, so the
# next build retries the work instead of skipping it.
function Invoke-ResizeBatch($jobs) {
  $all = @($jobs)
  if ($all.Count -eq 0) { return }

  # Small batches - the normal incremental publish, a handful of new shots -
  # run right here: starting workers costs more than the work does.
  if ($MaxWorkers -le 1 -or $all.Count -le 8) {
    & $ResizeScript $all $WebEdge $ThumbEdge $JpegQ $Watermark
    return
  }

  # Bigger batches go to child PROCESSES, not threads. GDI+ serializes on a
  # process-wide lock, so a runspace pool measured only 1.26x on 7 threads for
  # exactly this work; separate processes measured 2.7x over the same 40
  # photos and pull further ahead as the batch grows, which is the case
  # -Force exists for. Output is byte-identical either way - verified by
  # rebuilding all 224 photos and diffing against the committed tree.
  $work = Join-Path $env:TEMP ('vinyl-build-' + $PID)
  if (Test-Path $work) { [IO.Directory]::Delete((Convert-Path $work), $true) }
  New-Item -ItemType Directory $work -Force | Out-Null
  $utf8bom = New-Object System.Text.UTF8Encoding($true)
  $lib = Join-Path $work 'resize-lib.ps1'
  [IO.File]::WriteAllText($lib, ('$ResizeScript = {' + $ResizeScriptText + '}'), $utf8bom)
  $cfgFile = Join-Path $work 'config.json'
  [IO.File]::WriteAllText($cfgFile, (ConvertTo-Json @{ webEdge = $WebEdge; thumbEdge = $ThumbEdge
    quality = $JpegQ; watermark = $Watermark } -Compress), $utf8bom)
  $workerPs = Join-Path $work 'worker.ps1'
  [IO.File]::WriteAllText($workerPs, $WorkerScript, $utf8bom)

  # Round-robin: consecutive photos are usually the same album shot on the
  # same day at the same size, so dealing them out keeps the workers even.
  $slices = [Math]::Min($all.Count, $MaxWorkers)
  $lists = @()
  for ($i = 0; $i -lt $slices; $i++) { $lists += , (New-Object System.Collections.ArrayList) }
  for ($i = 0; $i -lt $all.Count; $i++) {
    [void]$lists[$i % $slices].Add($all[$i].Src + '|' + $all[$i].Web + '|' + $all[$i].Thumb)
  }

  $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
  $procs = @()
  for ($i = 0; $i -lt $slices; $i++) {
    $listFile = Join-Path $work "list$i.txt"
    [IO.File]::WriteAllLines($listFile, [string[]]$lists[$i].ToArray())
    $prog = Join-Path $work "prog$i.txt"
    $errFile = Join-Path $work "err$i.txt"
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.UseShellExecute = $false
    # Publishing runs from a deliberately windowless launcher - a worker must
    # never flash a console window.
    $psi.CreateNoWindow = $true
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" "{1}" "{2}" "{3}" "{4}" "{5}"' -f
      $workerPs, $lib, $cfgFile, $listFile, $prog, $errFile)
    $procs += [pscustomobject]@{ P = [Diagnostics.Process]::Start($psi); Prog = $prog; Err = $errFile }
  }

  # Progress is read from the workers' own counters, so a worker that dies
  # part way through reports what it actually finished, not what it was given.
  function Get-BatchProgress($ps) {
    $n = 0
    foreach ($p in $ps) {
      # The worker rewrites this file as it goes, so a read can collide with a
      # write. Progress is cosmetic - never fail the build over it.
      try { if (Test-Path $p.Prog) { $n += [int](Get-Content -Raw $p.Prog) } } catch { }
    }
    return $n
  }
  while (@($procs | Where-Object { -not $_.P.HasExited }).Count -gt 0) {
    Start-Sleep -Milliseconds 500
    Write-Host ("`r  photos: " + (Get-BatchProgress $procs) + '/' + $all.Count + '  ') -NoNewline
  }
  foreach ($p in $procs) { $p.P.WaitForExit() }
  Write-Host ("`r  photos: " + (Get-BatchProgress $procs) + '/' + $all.Count + '  ')

  $failures = New-Object System.Collections.Generic.List[string]
  foreach ($p in $procs) {
    if ($p.P.ExitCode -ne 0) {
      $msg = "a photo worker exited with code $($p.P.ExitCode)"
      if (Test-Path $p.Err) { $msg = (Get-Content -Raw $p.Err).Trim() }
      $failures.Add($msg)
    }
    $p.P.Dispose()
  }
  [IO.Directory]::Delete((Convert-Path $work), $true)
  if ($failures.Count -gt 0) {
    throw ("Photo processing failed:`n  " + ($failures -join "`n  "))
  }
}

function Section([string]$id, [string]$title, [string]$bodyHtml) {
  if ($bodyHtml -eq '') { return '' }
  return "  <section class=""$id"">`n    <h2>$title</h2>`n$bodyHtml`n  </section>`n"
}

function Prose([string]$text) {
  if ($text.Trim() -eq '') { return '' }
  return '    <div class="prose">' + (HtmlEnc $text.Trim()) + '</div>'
}

# The site nav, built per tenant (the {{NAV}} token in album.html /
# archive-index.html). LF-joined to match those (LF) templates exactly.
#   $current : 'album' | 'archive' | 'available' | 'sold'
#   $root    : the page's '../' prefix to the site root
#   $albumTab: the album's tab, only read when $current is 'album'
# The OWNER nav is reproduced byte-for-byte from the old template markup: album
# pages carry no aria-current, the Sold sublink shows on a Sold album page and
# inside Available/Sold on the indexes. A CLIENT tenant shows ONLY its own
# collection(s) from its `indexes` - never the owner's sections or About.
function Build-Nav([string]$current, [string]$root, [string]$albumTab) {
  $nl = "`n"
  if ($tenantCfg.slug -eq 'owner') {
    $curA = ''; $curV = ''; $curS = ''; $curC = ''
    if ($current -eq 'archive')   { $curA = ' aria-current="page"' }
    if ($current -eq 'available') { $curV = ' aria-current="page"' }
    if ($current -eq 'sold')      { $curS = ' aria-current="page"' }
    if ($current -eq 'client')    { $curC = ' aria-current="page"' }
    $sold = ''
    if ($current -eq 'album') {
      if ($albumTab -eq 'Sold') { $sold = '<a class="sub" href="' + $root + 'sold/">Sold</a>' }
    } elseif ($current -eq 'available' -or $current -eq 'sold') {
      $sold = '<a class="sub" href="' + $root + 'sold/"' + $curS + '>Sold</a>'
    }
    return '  <nav>' + $nl +
      '    <a class="brand" href="' + $root + '">Vinyl Curator</a>' + $nl +
      '    <a href="' + $root + 'albums/"' + $curA + '>Archive</a>' + $nl +
      '    <span class="nav-sec"><a href="' + $root + 'available/"' + $curV + '>Available</a>' + $sold + '</span>' + $nl +
      '    <a href="' + $root + 'client-collection/"' + $curC + '>Services</a>' + $nl +
      '    <a href="' + $root + 'about/">About</a>' + $nl +
      '  </nav>'
  }
  # Client tenant: brand + only its own indexes.
  $nav = '  <nav>' + $nl +
    '    <a class="brand" href="' + $root + '">' + (HtmlEnc ([string]$tenantCfg.name)) + '</a>' + $nl
  foreach ($ix in @($tenantCfg.indexes)) {
    $ipath = ([string]$ix.path).Trim('/')
    $cur = ''
    if ($current -eq $ipath -or ($current -eq 'archive' -and $ipath -eq 'albums')) { $cur = ' aria-current="page"' }
    $nav += '    <a href="' + $root + $ipath + '/"' + $cur + '>' + (HtmlEnc ([string]$ix.title)) + '</a>' + $nl
  }
  return $nav + '  </nav>'
}

# ---------- source folder scan cache ----------
# Enumerating every album's source folder on the Drive stream mount costs
# minutes at collection scale, and between two builds almost nothing has
# changed. Cache each folder's parsed shot list.
#
# A cache hit is checked three ways, and any difference re-scans the folder:
# - the folder's own LastWriteTimeUtc;
# - the NAMES of the files the scan reads (the photos, the typed runout files
#   and album.json), listed afresh and equal to the names the entry saw (kept
#   as a count and a SHA-1, Get-ScanNames). On the Drive mount a folder's time
#   does NOT move when files are added to it (2026-11-15: a box set's folder
#   still read 23 October after about 117 photos and runout files were added
#   that day, and its cached two-photo list would have been published), so the
#   time alone never proves a folder unchanged;
# - each cached file's own time and size (Test-ShotsUnchanged), since an
#   existing file can be overwritten in place - the sheet's Rotate writes the
#   turned picture into the SAME file.
# Measured 2026-11-15 on the Drive mount, 340 folders and 4,292 photos, timed
# part by part in one process: the names check costs 1.3-1.4 s a pass and
# album.json's own time and size 0.3-0.5 s, beside 6-8.5 s for the folder
# times and the photo and runout checks that were already there; a whole pass
# of cache hits took 9-17 s against 7-17 s before (the mount's own spread).
# -Force still re-scans all.
#
# The entry also keeps the folder's typed runout files ("NN Side N Matrix
# Runout.txt", and a box set's "LPn Side s Matrix Runout.txt": path, time, size
# and text) for the folder guard below, and album.json's time, size and disc
# marks, checked the same way, so the guard costs no second walk of the
# folders. Each entry carries $ScanCacheVersion; an entry written by an older
# build (no names, no LP files, no album.json) is re-scanned once.
# Version 3 (2026-11-29, OI-275): the entry leaves a same-byte copy of a photo out and names two DIFFERENT files of one
# photo (dups), so every folder is scanned once afresh.
# A private site keeps its own, beside its staged pages (never uploaded): written to the owner's, a private build would
# leave it holding only that site's folders, and the owner's next publish would scan every folder afresh (OI-118).
$ScanCacheVersion = 3
$ScanCacheFile = Join-Path $(if ($private) { $OutRoot } else { $Site }) '.foldercache.json'
$ScanCache = @{}
if ((Test-Path $ScanCacheFile) -and -not $Force -and -not $PlanFolder) {
  try {
    $rawCache = [IO.File]::ReadAllText($ScanCacheFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
    foreach ($p in $rawCache.PSObject.Properties) { $ScanCache[$p.Name] = $p.Value }
  } catch {
    # A corrupt or half-written cache is a re-scan, never a failed build.
    $ScanCache = @{}
  }
}
$ScanCacheNew = @{}
$scanHits = 0; $scanMisses = 0

# Parsed, filtered and ordered shot list for one album source folder. Shape is
# flat on purpose (no FileInfo) so it round-trips through the cache file.
# A file at 260 characters or more is opened through the long-path form, as the
# scan reads it (OI-220: the two album folders whose paths pass Windows' limit,
# One From The Heart and the Barber / Eastman-Rochester, failed this check by
# their plain path and were scanned afresh on every build).
function Get-LongPathForm([string]$p) {
  if ($p.Length -ge 260 -and -not $p.StartsWith('\\?\')) { return '\\?\' + $p }
  return $p
}
function Test-ShotsUnchanged($files) {
  foreach ($f in @($files)) {
    $fi = New-Object IO.FileInfo (Get-LongPathForm ([string]$f.Path))
    if (-not $fi.Exists) { return $false }
    if ([string]$fi.LastWriteTimeUtc.Ticks -ne [string]$f.Ticks) { return $false }
    if ([long]$fi.Length -ne [long]$f.Length) { return $false }
  }
  return $true
}

# One folder's scan - { v, stamp, names, files (the shots), runouts, album, left }
# - from this build's own scans, else the cache, else the folder itself. A
# runout file or an album.json that could not be read is kept as Unread and
# never cached as read.
$RunoutFileRx = [regex]' - (14|16|18|20) Side ([1-4]) Matrix Runout\.txt$'
# A photo is "Artist - Title - NN Shot Name.jpg": the shot number opens the
# LAST " - " part, so a title starting with two digits ("10 New Songs", "21")
# is never read as the shot.
$ShotFileRx = ' - (\d\d)(?!.* - ) (.+)\.[^.]+$'
# A BOX SET's LP files (the phone app, 2026-11-13) carry an LP token where the
# two-digit number would be: "Artist - Title - LP3 Side 5 Label.jpg", "... -
# LP3 Side 5 Vinyl.jpg", "... - LP3 Side 5 Matrix Runout 1.jpg" (a runout
# photo's slot, 1-4), "... - LP3 Side 5 Matrix Runout.txt", "... - LP3 Jacket.jpg"
# and "... - LP8 Gatefold Inside.jpg". One reader, the twin of the app's own
# (reimportJobs): the token opens the LAST " - " part; Jacket and Gatefold
# Inside belong to any LP from 1; the side files only to LP 3 on, and only for
# its own two sides, 2n-1 and 2n (LP 1 and LP 2's sides are the numbered files
# above). None of these names is read by $ShotFileRx or $RunoutFileRx.
$LpFileRx   = [regex]' - LP(\d{1,2}) (?!.* - )(.+?)(?:\.[^.]+)?$'
$LpSideRx   = [regex]'^Side (\d+) (Label|Vinyl)$'
$LpGradeRx  = [regex]'^Vinyl Grade Side (\d+)$'
$LpRunoutRx = [regex]'^Side (\d+) Matrix Runout(?: ([1-4]))?$'
# { Lp, Rest, Kind (jacket | gatefold | label | vinyl | runout | runouttext |
# grade), Side, Slot } for an LP file name, else $null. A grade file is read
# here only so it is known; it is never published.
function Get-LpFile([string]$name) {
  $m = $LpFileRx.Match($name)
  if (-not $m.Success) { return $null }
  $n = [int]$m.Groups[1].Value; $rest = $m.Groups[2].Value
  $img = $name -match '(?i)\.(jpe?g|png)$'; $txt = $name -match '(?i)\.txt$'
  $o = [pscustomobject]@{ Lp = $n; Rest = $rest; Kind = ''; Side = 0; Slot = 0 }
  if ($rest -ceq 'Jacket') { if ($img -and $n -ge 1) { $o.Kind = 'jacket'; return $o }; return $null }
  if ($rest -ceq 'Gatefold Inside') { if ($img -and $n -ge 1) { $o.Kind = 'gatefold'; return $o }; return $null }
  if ($n -lt 3) { return $null }
  $sm = $LpSideRx.Match($rest)
  $gm = $LpGradeRx.Match($rest)
  $rm = $LpRunoutRx.Match($rest)
  $sd = if ($sm.Success) { $sm.Groups[1].Value } elseif ($gm.Success) { $gm.Groups[1].Value } elseif ($rm.Success) { $rm.Groups[1].Value } else { '' }
  # the LP's own two sides only (a number too long to be a side is none)
  $s = if ($sd -and $sd.Length -le 4) { [int]$sd } else { -1 }
  if ($s -ne 2 * $n - 1 -and $s -ne 2 * $n) { return $null }
  $o.Side = $s
  if ($sm.Success) { if ($img) { $o.Kind = $sm.Groups[2].Value.ToLowerInvariant(); return $o }; return $null }
  if ($gm.Success) { if ($txt) { $o.Kind = 'grade'; return $o }; return $null }
  if (-not $rm.Groups[2].Success) { if ($txt) { $o.Kind = 'runouttext'; return $o }; return $null }
  if ($img) { $o.Kind = 'runout'; $o.Slot = [int]$rm.Groups[2].Value; return $o }
  return $null
}
# The names the scan reads in one folder - the numbered photos, the typed runout
# files, the LP photos and runout files, album.json - sorted, as a count and one
# SHA-1. The cache's names check compares these, so a file the scan never reads
# (a grade text) moves nothing. This runs on every folder of every build, so the
# folder is listed by name only (a quarter of Get-ChildItem's time on the Drive
# mount), the same listing on a hit and on a scan, and the common names take
# no call.
$ImageNameRx = [regex]'(?i)\.(jpe?g|png)$'
function Get-FolderNames([string]$folder) {
  try { $paths = [IO.Directory]::GetFiles($folder) }
  catch { return @(Get-ChildItem -LiteralPath $folder -File -Force | ForEach-Object { $_.Name }) }
  $n = New-Object string[] $paths.Length
  for ($i = 0; $i -lt $paths.Length; $i++) { $n[$i] = [IO.Path]::GetFileName($paths[$i]) }
  return ,$n
}
function Get-ScanNames([string]$folder) {
  $keep = New-Object System.Collections.Generic.List[string]
  foreach ($nm in (Get-FolderNames $folder)) {
    if ($nm -eq 'album.json' -or $RunoutFileRx.IsMatch($nm) -or
        ($ImageNameRx.IsMatch($nm) -and [regex]::IsMatch($nm, $ShotFileRx))) { $keep.Add($nm); continue }
    if ($nm.IndexOf(' - LP', [StringComparison]::Ordinal) -lt 0) { continue }
    $lf = Get-LpFile $nm
    if ($lf -and $lf.Kind -ne 'grade') { $keep.Add($nm) }
  }
  $arr = $keep.ToArray()
  [Array]::Sort($arr, [StringComparer]::Ordinal)
  $sha = [Security.Cryptography.SHA1]::Create()
  try { $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($arr -join '|')) } finally { $sha.Dispose() }
  return ($arr.Count.ToString() + ':' + [BitConverter]::ToString($h).Replace('-', '').ToLowerInvariant())
}

# THE GALLERY ORDER. Every shot has a place: the box covers and Other (01, 03,
# 05); then each LP k from 1 up - its Jacket, its Gatefold Inside, then its
# labels and vinyl surfaces side by side (LP 1 = 06, 22, 08, 23; LP 2 = 10, 24,
# 12, 25; LP 3 on = Side 2k-1 Label, Side 2k-1 Vinyl, Side 2k Label, Side 2k
# Vinyl); then the runout photos by side (14, 16, 18, 20 are sides 1-4, then a
# box set's sides 5 up), by slot. Numbers are compared as numbers, so Side 10
# never sorts before Side 9. An album with no LP files gets exactly $ShotOrder,
# checked below on every run.
$ShotPlace = @{
  '01' = @{ Kind = 'cover';  Lp = 0; Side = 0 }; '03' = @{ Kind = 'cover';  Lp = 0; Side = 0 }
  '05' = @{ Kind = 'other';  Lp = 0; Side = 0 }
  '06' = @{ Kind = 'label';  Lp = 1; Side = 1 }; '22' = @{ Kind = 'vinyl';  Lp = 1; Side = 1 }
  '08' = @{ Kind = 'label';  Lp = 1; Side = 2 }; '23' = @{ Kind = 'vinyl';  Lp = 1; Side = 2 }
  '10' = @{ Kind = 'label';  Lp = 2; Side = 3 }; '24' = @{ Kind = 'vinyl';  Lp = 2; Side = 3 }
  '12' = @{ Kind = 'label';  Lp = 2; Side = 4 }; '25' = @{ Kind = 'vinyl';  Lp = 2; Side = 4 }
  '14' = @{ Kind = 'runout'; Lp = 1; Side = 1 }; '16' = @{ Kind = 'runout'; Lp = 1; Side = 2 }
  '18' = @{ Kind = 'runout'; Lp = 2; Side = 3 }; '20' = @{ Kind = 'runout'; Lp = 2; Side = 4 } }
# A shot's place as three numbers (group, then two within it); ties keep the
# shot name's order, as $ShotOrder always did ("Side 1 Matrix Runout A1", "A2").
function Get-ShotPlace($f) {
  switch ([string]$f.Kind) {
    'cover'    { return @(0, [int]$f.Num, 0) }
    'other'    { return @(0, [int]$f.Num, 0) }
    'jacket'   { return @(1, [int]$f.Lp, 0) }
    'gatefold' { return @(1, [int]$f.Lp, 1) }
    'label'    { return @(1, [int]$f.Lp, (2 + 2 * ([int]$f.Side - (2 * [int]$f.Lp - 1)))) }
    'vinyl'    { return @(1, [int]$f.Lp, (3 + 2 * ([int]$f.Side - (2 * [int]$f.Lp - 1)))) }
    'runout'   { return @(2, [int]$f.Side, [int]$f.Slot) }
  }
  return @(3, 0, 0)
}
# (An array in, an array out: Windows PowerShell's @() over a generic List can
# throw "Argument types do not match", so callers pass .ToArray().)
function Sort-Shots([object[]]$shots) {
  $keyed = foreach ($x in $shots) {
    if (-not $x) { continue }
    $k = @(Get-ShotPlace $x)
    [pscustomobject]@{ G = $k[0]; A = $k[1]; B = $k[2]; S = [string]$x.Shot; F = $x }
  }
  return @($keyed | Sort-Object @{ e = { $_.G } }, @{ e = { $_.A } }, @{ e = { $_.B } }, @{ e = { $_.S } } |
    ForEach-Object { $_.F })
}
# The numbered shots in their places must come out in $ShotOrder (the sheet's
# websiteImageUrls_ mirrors it): one table, never two orders.
if (@($ShotPlace.Keys | Where-Object { $ShotNums -notcontains $_ }).Count -or @($ShotNums | Where-Object { -not $ShotPlace.ContainsKey($_) }).Count -or
    ((@(Sort-Shots @($ShotOrder | ForEach-Object { [pscustomobject]@{ Num = $_; Shot = ''; Kind = $ShotPlace[$_].Kind; Lp = $ShotPlace[$_].Lp; Side = $ShotPlace[$_].Side; Slot = 0 } }) |
        ForEach-Object { $_.Num }) -join ',') -cne ($ShotOrder -join ','))) {
  throw 'The gallery places ($ShotPlace) do not give $ShotOrder for the numbered shots - put the two back in step. Nothing was built.'
}

# A number as the app's Number() reads it, or NaN.
function Get-BoxNum($v) {
  if ($null -eq $v) { return [double]::NaN }
  if ($v -is [bool]) { return [double][int]$v }
  if ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) { return [double]$v }
  $d = 0.0
  if ([double]::TryParse(([string]$v).Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
  return [double]::NaN
}
# A DOUBLE LP IN A BOX (the app, 2026-11-15): album.json's discOf marks a
# later disc of one album, slot -> the slot of that album's first disc ({"9":
# 8}). The app's boxFirst and boxAlbumDiscs: slot k continues only the album
# of the slot right before it. Returns { n, first[k], size[k] } over n LPs.
function Get-BoxShape([bool]$box, $discOf, [int]$n) {
  $first = @{}; $size = @{}
  for ($k = 1; $k -le $n; $k++) {
    $first[$k] = $k
    if ($box -and $null -ne $discOf -and $k -ge 2) {
      $pp = $discOf.PSObject.Properties[[string]$k]
      if ($pp -and (Get-BoxNum $pp.Value) -eq $first[$k - 1]) { $first[$k] = $first[$k - 1] }
    }
  }
  for ($j = 1; $j -le $n; $j++) {
    $c = 1
    while ($j + $c -le $n -and $first[$j + $c] -eq $j) { $c++ }
    $size[$j] = $c
  }
  return [pscustomobject]@{ n = $n; first = $first; size = $size }
}

function Read-RunoutFile($rfile, [string]$side) {
  $text = ''; $unread = $false
  try { $text = [IO.File]::ReadAllText($rfile.FullName, [Text.Encoding]::UTF8).Trim() }
  catch {
    # A path past the old 260-character limit (two album folders' names
    # carry their whole title) opens only through its long-path form.
    try { $text = [IO.File]::ReadAllText('\\?\' + $rfile.FullName, [Text.Encoding]::UTF8).Trim() } catch { $unread = $true }
  }
  return [pscustomobject]@{ Path = $rfile.FullName; Name = $rfile.Name
                            Length = $rfile.Length; Ticks = [string]$rfile.LastWriteTimeUtc.Ticks
                            Side = $side; Text = $text; Unread = $unread }
}

# A photo file's MD5, read by its long-path form where the plain path fails (OI-220); '' when it cannot be read.
function Get-ShotHash([string]$path) {
  try { return [string](Get-FileHash -LiteralPath $path -Algorithm MD5 -ErrorAction Stop).Hash } catch {}
  try { return [string](Get-FileHash -LiteralPath ('\\?\' + $path) -Algorithm MD5 -ErrorAction Stop).Hash } catch {}
  return ''
}

# ONE PHOTO SHOWN ONCE (OI-275; the prevention scope's issue e). Drive for Desktop shows two Drive files of one name as
# "name" and "name (1)" - a re-upload the phone app's name lookup could not see - and the site published both (measured
# 2026-11-29: 11 such groups in 358 album folders, 7 of them photos). Files whose names differ only by that " (n)" are
# one photo's: the plain name is kept (else the first), a copy with the same bytes (length, then MD5) is left out and
# said so, and a copy whose bytes DIFFER is kept and named (dups), for the build's warnings.
function Remove-ShotCopies($keep, $left, $dups) {
  $groups = [ordered]@{}
  foreach ($c in $keep) {
    $base = [regex]::Replace([string]$c.Name, ' \(\d+\)(\.[^.]+)$', '$1')
    if (-not $groups.Contains($base)) { $groups[$base] = New-Object System.Collections.Generic.List[object] }
    $groups[$base].Add($c)
  }
  $out = New-Object System.Collections.Generic.List[object]
  foreach ($base in $groups.Keys) {
    $g = $groups[$base]
    if ($g.Count -lt 2) { $out.Add($g[0]); continue }
    $first = @($g | Where-Object { $_.Name -eq $base })[0]
    if (-not $first) { $first = $g[0] }
    $out.Add($first)
    $fh = $null
    foreach ($c in $g) {
      if ($c -eq $first) { continue }
      $same = $false
      if ([long]$c.Length -eq [long]$first.Length) {
        if ($null -eq $fh) { $fh = Get-ShotHash $first.Path }
        $ch = Get-ShotHash $c.Path
        $same = ($fh -ne '' -and $ch -eq $fh)
      }
      if ($same) {
        $left.Add([pscustomobject]@{ Name = $c.Name; Why = ('the same bytes as ' + $first.Name + ' - one photo, shown once') })
      } else {
        $out.Add($c)
        $dups.Add([pscustomobject]@{ Name = $c.Name; Of = $first.Name })
      }
    }
  }
  return ,$out
}

function Get-FolderScan([string]$folder) {
  if ($script:ScanCacheNew.ContainsKey($folder)) { return $script:ScanCacheNew[$folder] }
  $stamp = [string](Get-Item -LiteralPath $folder).LastWriteTimeUtc.Ticks
  $names = Get-ScanNames $folder
  $hit = $ScanCache[$folder]
  if ($hit -and [int]$hit.v -eq $ScanCacheVersion -and ([string]$hit.stamp) -eq $stamp -and
      ([string]$hit.names) -ceq $names -and ($null -ne $hit.runouts) -and
      -not @(@($hit.runouts) | Where-Object { $_.Unread }).Count -and
      -not ($hit.album -and $hit.album.Unread) -and
      (Test-ShotsUnchanged $hit.files) -and (Test-ShotsUnchanged $hit.runouts) -and
      (-not $hit.album -or (Test-ShotsUnchanged @($hit.album)))) {
    $script:scanHits++
    $script:ScanCacheNew[$folder] = $hit
    return $hit
  }
  $script:scanMisses++
  $all = @(Get-ChildItem -LiteralPath $folder -File)
  # album.json: whether this is a box set, its LP count and its disc marks.
  $album = $null; $box = $false; $discs = 0; $discOf = $null
  $aj = @($all | Where-Object { $_.Name -eq 'album.json' })
  if ($aj.Count) {
    $ajf = $aj[0]; $ajText = $null; $ajObj = $null; $ajUnread = $false
    try { $ajText = [IO.File]::ReadAllText($ajf.FullName, [Text.Encoding]::UTF8) }
    catch {
      try { $ajText = [IO.File]::ReadAllText('\\?\' + $ajf.FullName, [Text.Encoding]::UTF8) } catch { $ajUnread = $true }
    }
    if (-not $ajUnread) {
      try { $ajObj = $ajText | ConvertFrom-Json } catch { $ajObj = $null }
      if (-not ($ajObj -is [System.Management.Automation.PSCustomObject])) { $ajUnread = $true; $ajObj = $null }
    }
    if ($ajObj) {
      $box = ($ajObj.box -is [bool]) -and $ajObj.box
      $dn = Get-BoxNum $ajObj.discs
      if (-not [double]::IsNaN($dn) -and $dn -ge 1 -and $dn -le 99) { $discs = [int][Math]::Floor($dn) }
      if ($ajObj.discOf -is [System.Management.Automation.PSCustomObject]) { $discOf = $ajObj.discOf }
    }
    $album = [pscustomobject]@{ Path = $ajf.FullName; Name = $ajf.Name
                                Length = $ajf.Length; Ticks = [string]$ajf.LastWriteTimeUtc.Ticks
                                Unread = $ajUnread; Box = $box; Discs = $discs; Marks = '' }
  }
  $cand = New-Object System.Collections.Generic.List[object]
  $runouts = New-Object System.Collections.Generic.List[object]
  $lpTop = 0
  foreach ($f in $all) {
    $isImg = $f.Extension -match '(?i)^\.(jpe?g|png)$'
    $m = [regex]::Match($f.Name, $ShotFileRx)
    if ($isImg -and $m.Success) {
      $num = $m.Groups[1].Value
      if ($ShotNums -notcontains $num) { continue }
      $pl = $ShotPlace[$num]
      $cand.Add([pscustomobject]@{ Path = $f.FullName; Name = $f.Name
                                   Length = $f.Length; Ticks = [string]$f.LastWriteTimeUtc.Ticks
                                   Num = $num; Shot = $m.Groups[2].Value
                                   Lp = $pl.Lp; Side = $pl.Side; Kind = $pl.Kind; Slot = 0
                                   OutName = $num + '-' + (Slugify $m.Groups[2].Value) + '.jpg' })
      continue
    }
    $rm = $RunoutFileRx.Match($f.Name)
    if ($rm.Success) {
      if ([int]$rm.Groups[1].Value -eq 12 + 2 * [int]$rm.Groups[2].Value) {
        $runouts.Add((Read-RunoutFile $f ('abcd'.Substring([int]$rm.Groups[2].Value - 1, 1))))
      }
      continue
    }
    if ($f.Name.IndexOf(' - LP', [StringComparison]::Ordinal) -lt 0) { continue }
    $lf = Get-LpFile $f.Name
    if (-not $lf) { continue }
    if ($lf.Lp -gt $lpTop) { $lpTop = $lf.Lp }
    if ($lf.Kind -eq 'runouttext') { $runouts.Add((Read-RunoutFile $f ([string]$lf.Side))); continue }
    if ($lf.Kind -eq 'grade') { continue }
    # Published as "lp3-side-5-label.jpg", captioned "LP3 Side 5 Label".
    $shot = 'LP' + $lf.Lp + ' ' + $lf.Rest
    $cand.Add([pscustomobject]@{ Path = $f.FullName; Name = $f.Name
                                 Length = $f.Length; Ticks = [string]$f.LastWriteTimeUtc.Ticks
                                 Num = ''; Shot = $shot
                                 Lp = $lf.Lp; Side = $lf.Side; Kind = $lf.Kind; Slot = $lf.Slot
                                 OutName = (Slugify $shot) + '.jpg' })
  }
  # The disc marks, as the app reads them: any LP file makes the folder a box
  # set (as the app's "Bring back into this app" does), and the LP count is
  # album.json's or the highest LP a file names. A later disc of an album has
  # no jacket of its own - an "LP9 Jacket.jpg" taken before LP 9 was marked as
  # disc 2 of LP 8 stays in Drive and out of the gallery - and a Gatefold
  # Inside belongs only to the first disc of an album of two or more discs.
  $shape = Get-BoxShape ($box -or $lpTop -gt 0) $discOf ([Math]::Max(1, [Math]::Max($discs, $lpTop)))
  if ($album) {
    $album.Marks = (@(2..([Math]::Max(2, $shape.n)) | Where-Object { $_ -le $shape.n -and $shape.first[$_] -lt $_ } |
      ForEach-Object { [string]$_ + '>' + $shape.first[$_] }) -join ' ')
  }
  $left = New-Object System.Collections.Generic.List[object]
  $keep = New-Object System.Collections.Generic.List[object]
  foreach ($c in $cand) {
    if ($c.Kind -eq 'jacket' -or $c.Kind -eq 'gatefold') {
      $k = [int]$c.Lp
      if ($shape.first[$k] -ne $k) {
        $left.Add([pscustomobject]@{ Name = $c.Name; Why = ('LP ' + $k + ' is a later disc of the album that begins at LP ' + $shape.first[$k] + ', whose jacket it shares') })
        continue
      }
      if ($c.Kind -eq 'gatefold' -and $shape.size[$k] -lt 2) {
        $why = if ($album -and $album.Unread) { 'album.json could not be read, so no LP is known to be the first of two or more discs' }
               else { 'LP ' + $k + ' is an album of one disc, so it has no gatefold' }
        $left.Add([pscustomobject]@{ Name = $c.Name; Why = $why })
        continue
      }
    }
    $keep.Add($c)
  }
  $dups = New-Object System.Collections.Generic.List[object]
  $keep = Remove-ShotCopies $keep $left $dups
  $entry = [pscustomobject]@{ v = $ScanCacheVersion; stamp = $stamp; names = $names
                              files = @(Sort-Shots $keep.ToArray()); runouts = $runouts.ToArray(); album = $album
                              left = $left.ToArray(); dups = $dups.ToArray() }
  $script:ScanCacheNew[$folder] = $entry
  return $entry
}

function Get-SourceShots([string]$folder) {
  return @(@((Get-FolderScan $folder).files) | Where-Object { $_ } | ForEach-Object {
    [pscustomobject]@{ Path = [string]$_.Path; Name = [string]$_.Name
                       Length = [long]$_.Length; Ticks = [string]$_.Ticks
                       Num = [string]$_.Num; Shot = [string]$_.Shot
                       Lp = [int]$_.Lp; Side = [int]$_.Side; Kind = [string]$_.Kind; Slot = [int]$_.Slot
                       OutName = [string]$_.OutName }
  })
}

# -PlanFolder <folder>: the gallery a build would publish from one photo folder
# - each output file in order, its caption and its source file - then what was
# left out and why, album.json's disc marks and the typed runout files; then
# stop. Read from the folder itself, never the cache; nothing is written.
if ($PlanFolder) {
  if (-not (Test-Path -LiteralPath $PlanFolder -PathType Container)) { throw "-PlanFolder: no folder at $PlanFolder" }
  $pf = (Resolve-Path -LiteralPath $PlanFolder).ProviderPath
  $plan = Get-FolderScan $pf
  Write-Output ("Gallery planned for " + $pf)
  $pi = 0
  foreach ($s in (Get-SourceShots $pf)) {
    $pi++
    Write-Output ("{0,3}  {1}  [{2}]  <- {3}" -f $pi, $s.OutName, $s.Shot, $s.Name)
  }
  foreach ($l in @($plan.left)) { if ($l) { Write-Output ("left out: " + $l.Name + " - " + $l.Why) } }
  foreach ($d in @($plan.dups)) { if ($d) { Write-Output ("two different files for one photo, both kept: " + $d.Of + " and " + $d.Name) } }
  if ($plan.album) {
    $pa = $plan.album
    Write-Output ("album.json: " + $(if ($pa.Unread) { 'could not be read' } else {
      $(if ($pa.Box) { 'box set' } else { 'not a box set' }) + ', ' + $pa.Discs + $(if ($pa.Box) { ' LP(s)' } else { ' disc(s)' }) +
      $(if ($pa.Marks) { ', later discs (slot>first disc): ' + $pa.Marks } else { '' }) }))
    $lpHigh = @(@($plan.files) | Where-Object { $_ -and [int]$_.Lp -gt [int]$pa.Discs -and $_.Kind -ne 'cover' -and $_.Kind -ne 'other' } | ForEach-Object { [int]$_.Lp } | Sort-Object -Unique)
    if ($pa.Box -and $pa.Discs -gt 0 -and $lpHigh.Count) { Write-Output ("note: files of LP " + ($lpHigh -join ', ') + " are past album.json's " + $pa.Discs + " LP(s)") }
  } else { Write-Output 'album.json: none' }
  foreach ($r in @($plan.runouts | Sort-Object @{ e = { if ([string]$_.Side -match '^\d+$') { [int]$_.Side } else { 'abcd'.IndexOf([string]$_.Side) + 1 } } })) {
    if ($r) { Write-Output ("runout file, side " + $r.Side + ": " + $(if ($r.Unread) { '(could not be read)' } else { $r.Text })) }
  }
  return
}

# ---------- load + guard ----------
if (-not (Test-Path $DataFile)) { throw "Data file not found: $DataFile (run the sheet's Website export first)" }
$json = [IO.File]::ReadAllText($DataFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
# The export says which collection wrote it (site.tenant: '' for the owner's), and its file is named for the same one.
# One that says another is never published here: another site's albums under this site's name (OI-118).
$wantId = if ([string]$tenantCfg.dataFile -match '^collection-(.+)\.json$') { $Matches[1] } else { '' }
if ($json.site -and $json.site.PSObject.Properties['tenant'] -and ([string]$json.site.tenant).Trim() -ne $wantId) {
  throw ("The export in $DataFile was written by the sheet with collection ID '" + ([string]$json.site.tenant).Trim() +
    "', and this build is for '$wantId'. Set the sheet's collection ID and export again. Nothing was built.")
}

$priceRx = [regex]'\$\s?\d'
# Historical narrative amounts ("a $26 million flop") are not listing/value
# data - strip them before the test. Everything else $-shaped stays fatal.
$narrativeRx = [regex]'(?i)\$\s?\d+(\.\d+)?\s*(million|billion)\b'
$keyRx = [regex]'(?i)price|estimate|delta|supplement|valuation'
$violations = New-Object System.Collections.Generic.List[string]
function Test-Node($node, [string]$path) {
  if ($null -eq $node) { return }
  if ($node -is [string]) {
    if ($priceRx.IsMatch($narrativeRx.Replace($node, ''))) {
      $violations.Add("$path contains a `$ amount")
    }
    return
  }
  if ($node -is [System.Collections.IEnumerable] -and -not ($node -is [string])) {
    $i = 0
    foreach ($item in $node) { Test-Node $item "$path[$i]"; $i++ }
    return
  }
  if ($node -is [System.Management.Automation.PSCustomObject]) {
    foreach ($p in $node.PSObject.Properties) {
      if ($keyRx.IsMatch($p.Name)) { $violations.Add("$path.$($p.Name) is a price-like key") }
      Test-Node $p.Value "$path.$($p.Name)"
    }
  }
}
$ai = 0
foreach ($a in $json.albums) { Test-Node $a "albums[$ai]"; $ai++ }
if ($violations.Count -gt 0) {
  $violations | ForEach-Object { Write-Host "GUARD: $_" -ForegroundColor Red }
  throw 'Price guard failed - fix the export (or the sheet cells) and re-export. Nothing was built.'
}

# ESCAPE GUARD (2026-09-23): a literal unicode escape - a backslash, "u" and
# four hex digits - is six characters of text, never the character it names.
# Nine album pages published them on 2026-09-22 (a Year reading "... the
# backslash-u2117 1972 GRT Corp. copyright", rim text with backslash-u2022
# where the bullet belongs): the text had reached the sheet with its
# characters still escaped. Every published string is checked, the whole
# export and not a named list, like the price guard. The fix is the sheet's
# cell, then a re-export.
$escapeRx = [regex]'\\u[0-9a-fA-F]{4}'
$escapeHits = New-Object System.Collections.Generic.List[string]
function Test-Escape($node, [string]$path, [string]$slug) {
  if ($null -eq $node) { return }
  if ($node -is [string]) {
    $em = $escapeRx.Match($node)
    if ($em.Success) {
      $es = [Math]::Max(0, $em.Index - 30); $ee = [Math]::Min($node.Length, $em.Index + $em.Length + 30)
      $escapeHits.Add(("{0}.{1}: {2} escape(s) ...{3}..." -f $slug, $path, $escapeRx.Matches($node).Count,
        $node.Substring($es, $ee - $es).Replace("`n", ' ')))
    }
    return
  }
  if ($node -is [System.Collections.IEnumerable]) {
    $i = 0
    foreach ($item in $node) { Test-Escape $item "$path[$i]" $slug; $i++ }
    return
  }
  if ($node -is [System.Management.Automation.PSCustomObject]) {
    foreach ($p in $node.PSObject.Properties) {
      Test-Escape $p.Value $(if ($path) { "$path.$($p.Name)" } else { $p.Name }) $slug
    }
  }
}
foreach ($top in $json.PSObject.Properties) {
  if ($top.Name -eq 'albums') { foreach ($a in @($top.Value)) { Test-Escape $a '' ([string]$a.slug) } }
  else { Test-Escape $top.Value $top.Name '(export)' }
}
if ($escapeHits.Count -gt 0) {
  $escapeHits | ForEach-Object { Write-Host "ESCAPE: $_" -ForegroundColor Red }
  throw ("Escape guard failed - " + $escapeHits.Count + " field(s) carry a literal unicode escape " +
    "(a backslash, u and four hex digits) where a character belongs. Repair the listed cells " +
    "in the sheet and re-export. Nothing was built.")
}

# PROSE GUARD (2026-09-18): the published text describes the record itself.
# An export whose text says where a fact came from (a site, a database, a
# forum, a release number, a web address the record does not print) or how it
# was checked is refused, like a price. Keep the patterns in step with the
# sheet's own check.
#
# THE PATTERNS ARE NOT IN THIS REPO (2026-09-23). They have to name what they
# refuse, so they live in build.config.json (gitignored, machine-local) under
# "proseGuard" - source, domain, process, shops, and short + shortFields (a
# stricter pattern read over the short fields only - year, country, credits -
# where a qualifier must be a fact, never a hedge) - installed there from a
# private copy. Without every one of them the build REFUSES rather than skip
# the guard: a guard that quietly stops running is how this one went four days
# refusing nothing.
$pg = if ($cfg) { $cfg.proseGuard } else { $null }
$pgMissing = @(@('source', 'domain', 'process', 'shops', 'short', 'shortFields', 'ids', 'check', 'checkFields') | Where-Object { -not ($pg -and ([string]$pg.$_).Trim()) })
# "checkOn" (2026-11-12) is a switch, true or false - missing or anything else is refused like a missing pattern.
if ($pg -and -not ($pg.checkOn -is [bool])) { $pgMissing += 'checkOn (true or false)' }
if ($pgMissing.Count -gt 0) {
  throw ('build.config.json carries no prose guard patterns (' + ($pgMissing -join ', ') + ' missing under "proseGuard"), ' +
    'so the prose guard cannot run - refusing to build. Install them from the private copy. Nothing was built.')
}
$proseSourceRx  = [regex]([string]$pg.source)
$proseDomainRx  = [regex]([string]$pg.domain)
$proseProcessRx = [regex]([string]$pg.process)
$proseShopRx    = [regex]('^(?i)(' + [string]$pg.shops + ')$')
$proseShortRx   = [regex]([string]$pg.short)
# "ids" (2026-10-16): a CASE-SENSITIVE pattern read over every published string - its lower-case form is the one
# refused while the upper-case form of the same letters is a catalogue number the record prints - so it is used as
# written, never with (?i); a copy that carries (?i) is refused below like an empty one.
$proseIdRx      = [regex]([string]$pg.ids)
if (([string]$pg.ids) -match '^\(\?i\)') {
  throw ('The prose guard pattern "ids" in build.config.json is case-blind, so it would refuse catalogue numbers - ' +
    'refusing to build. Reinstall the patterns from the private copy. Nothing was built.')
}
$proseShortFields = @{}
foreach ($sf in @($pg.shortFields)) { if ([string]$sf) { $proseShortFields[[string]$sf] = $true } }
# The short field list is a hand-kept list, so it is checked against the export
# (2026-09-23): an entry that is not a plain name, or a name no album carries (a
# typo, a renamed export key), would leave that field unread and say nothing.
$sfBad = @(@($pg.shortFields) | Where-Object { -not ($_ -is [string]) -or -not $_.Trim() })
$sfKnown = @{}
foreach ($a in @($json.albums)) { if ($a) { foreach ($p in $a.PSObject.Properties) { $sfKnown[$p.Name] = $true } } }
$sfUnknown = @(@($pg.shortFields) | Where-Object { ($_ -is [string]) -and $_.Trim() -and $sfKnown.Count -gt 0 -and -not $sfKnown.ContainsKey($_) })
if (-not ($pg.shortFields -is [array]) -or $sfBad.Count -gt 0 -or $sfUnknown.Count -gt 0) {
  throw ('The prose guard''s shortFields in build.config.json must be a list of export field names' +
    $(if ($sfUnknown.Count) { ' (no album carries: ' + ($sfUnknown -join ', ') + ')' } elseif ($sfBad.Count -or -not ($pg.shortFields -is [array])) { ' (an entry is not a name)' } else { '' }) +
    ' - refusing to build. Reinstall the patterns from the private copy. Nothing was built.')
}
# "check" + "checkFields" + "checkOn" (2026-11-12): a third pattern, read over the listed fields only (the notes,
# the fidelity, the hierarchy) and only while checkOn is true - it is installed false and switched on once the
# published text has been rewritten to meet it, so the build never refuses that text in between. The field list is
# checked against the export like shortFields.
$proseCheckRx = [regex]([string]$pg.check)
$proseCheckOn = [bool]$pg.checkOn
$proseCheckFields = @{}
foreach ($cf in @($pg.checkFields)) { if ([string]$cf) { $proseCheckFields[[string]$cf] = $true } }
$cfBad = @(@($pg.checkFields) | Where-Object { -not ($_ -is [string]) -or -not $_.Trim() })
$cfUnknown = @(@($pg.checkFields) | Where-Object { ($_ -is [string]) -and $_.Trim() -and $sfKnown.Count -gt 0 -and -not $sfKnown.ContainsKey($_) })
if (-not ($pg.checkFields -is [array]) -or $cfBad.Count -gt 0 -or $cfUnknown.Count -gt 0) {
  throw ('The prose guard''s checkFields in build.config.json must be a list of export field names' +
    $(if ($cfUnknown.Count) { ' (no album carries: ' + ($cfUnknown -join ', ') + ')' } else { ' (an entry is not a name)' }) +
    ' - refusing to build. Reinstall the patterns from the private copy. Nothing was built.')
}
# A pattern that matches empty text matches EVERY field, and would spin the
# shop-name loop below on a zero-length match - refuse it like a missing one.
foreach ($rxk in @(@('source', $proseSourceRx), @('domain', $proseDomainRx), @('process', $proseProcessRx), @('shops', $proseShopRx), @('short', $proseShortRx), @('ids', $proseIdRx), @('check', $proseCheckRx))) {
  if ($rxk[1].IsMatch('')) {
    throw ('The prose guard pattern "' + $rxk[0] + '" in build.config.json matches empty text, so it would ' +
      'match every field - refusing to build. Reinstall the patterns from the private copy. Nothing was built.')
  }
}
# EVERY PUBLISHED STRING, NOT A NAMED LIST (2026-09-19). This guard began as an
# INCLUDE list of six fields while the price guard above walks every property
# of every album recursively, so a field that was not on the list published
# whatever it held. Three did - countryOfOrigin, year and monoStereo, all
# rendered onto the album page and its subtitle - and eight such strings were
# live on the site on 2026-09-19. So the guard is now structural like its
# neighbour, with an EXCLUDE list for the fields that carry a link on purpose.
$proseSkip = @{ 'discogsListingUrl' = $true; 'ebayItemUrl' = $true; 'discogsUrl' = $true;
                'slug' = $true; 'folderId' = $true; 'folderName' = $true; 'folderPath' = $true; 'albumId' = $true;
                'images' = $true; 'photos' = $true; 'status' = $true }
$proseHits = New-Object System.Collections.Generic.List[string]
function Test-Prose($node, [string]$path, [string]$slug) {
  if ($null -eq $node) { return }
  if ($node -is [string]) {
    # A SHOP'S NAME IS NOT ALWAYS A CITATION (2026-09-19), and this guard has
    # to agree with the sheet's own check or the two disagree about the same
    # album: the three names below are also EDITIONS and COMPANIES in a
    # record's own history. After "under", "owned by" or a label and a slash,
    # or before "series", "edition", "reissue" and the like, the name is a
    # fact of the record, not a source.
    # A SHORT field (year, country, the credits) also answers to the short
    # pattern; the long prose never does (2026-09-23).
    $rxs = @($proseSourceRx, $proseDomainRx, $proseProcessRx, $proseIdRx)
    if ($proseShortFields.ContainsKey(($path -split '[.\[]')[0])) { $rxs += $proseShortRx }
    if ($proseCheckOn -and $proseCheckFields.ContainsKey(($path -split '[.\[]')[0])) { $rxs += $proseCheckRx }
    foreach ($prx in $rxs) {
      $pm = $prx.Match($node)
      while ($pm.Success -and $pm.Length -gt 0 -and $prx -eq $proseSourceRx -and $proseShopRx.IsMatch($pm.Value)) {
        $b = $node.Substring([Math]::Max(0, $pm.Index - 40), [Math]::Min(40, $pm.Index))
        $a2 = $node.Substring([Math]::Min($node.Length, $pm.Index + $pm.Length), [Math]::Min(24, [Math]::Max(0, $node.Length - $pm.Index - $pm.Length)))
        if ($b -match "(?i)(?:[A-Za-z][A-Za-z.'-]*/|\b(?:under|owned by|bought by|acquired by|relaunch(?:ed)? under|part of|division of|imprint of)\s+(?:[A-Za-z][A-Za-z.'-]*[\s/])?)$" -or
            $a2 -match '(?i)^\s*(?:series|edition|reissue|pressing|release|remaster|180 ?g|200 ?g|audiophile)\b') {
          $pm = $prx.Match($node, $pm.Index + $pm.Length)
          continue
        }
        break
      }
      # RECORD THE HIT, THEN STOP (restored 2026-09-23). An edit on 2026-09-19
      # dropped the two lines below and kept only the return, so this guard
      # refused nothing for four days and every build passed it. It is now
      # proven by running it on a planted copy (build.ps1 -CheckOnly -Data),
      # never by reading this file.
      if ($pm.Success) {
        $ps = [Math]::Max(0, $pm.Index - 30); $pe = [Math]::Min($node.Length, $pm.Index + $pm.Length + 30)
        $proseHits.Add(("{0}.{1}: ...{2}..." -f $slug, $path, $node.Substring($ps, $pe - $ps).Replace("`n", ' ')))
        return
      }
    }
    return
  }
  if ($node -is [System.Collections.IEnumerable] -and -not ($node -is [string])) {
    $i = 0
    foreach ($item in $node) { Test-Prose $item "$path[$i]" $slug; $i++ }
    return
  }
  if ($node -is [System.Management.Automation.PSCustomObject]) {
    foreach ($p in $node.PSObject.Properties) {
      if ($proseSkip.ContainsKey($p.Name)) { continue }
      Test-Prose $p.Value $(if ($path) { "$path.$($p.Name)" } else { $p.Name }) $slug
    }
  }
}
foreach ($a in $json.albums) {
  if ([string]$a.status -eq 'withdrawn') { continue }
  Test-Prose $a '' ([string]$a.slug)
}
if ($proseHits.Count -gt 0) {
  $proseHits | ForEach-Object { Write-Host "PROSE: $_" -ForegroundColor Red }
  throw ("Prose guard failed - " + $proseHits.Count + " field(s) say where a fact came from or how it was checked. " +
    "Rewrite the listed fields in the sheet and re-export. Nothing was built.")
}

# EMPTY-EXPORT GUARD: an export carrying zero albums is almost always a failed
# or half-synced export, not a deliberate decision to unpublish everything.
# Building one would regenerate empty index pages AND stage every existing
# album directory into _removed\ - one bad export would take the whole site
# down in a single push. Refuse unless the caller says otherwise.
if (@($json.albums).Count -eq 0 -and -not $AllowEmpty) {
  throw ('The export contains 0 albums - refusing to build, because this ' +
    'would empty the site. Re-export from the sheet (Website > Publish Vinyl ' +
    'Site...). If you really do mean to publish an empty site, re-run with ' +
    '-AllowEmpty.')
}

# An album's photo folder: its folderOverrides entry while that path exists,
# else the folder its export's folderPath names under My Drive - exactly that
# folder, or none (OI-101) - else, for an album the export gives no path, its
# folder name under the first photo root holding it. ONE resolution for the
# photo folder guard, the folder guard and the build, so the folder the guards
# read is the one whose photos are published. -Quiet: the guard says nothing of
# a folder it cannot find; the build warns once. $script:FolderHow says which
# way it was found ('override', 'path' or 'name'; 'path' or 'name' for one not
# found, saying where it was looked for).
function Resolve-AlbumFolder($album, [switch]$Quiet) {
  $slug = [string]$album.slug
  $script:FolderHow = ''
  if ($FolderOverrides.ContainsKey($slug)) {
    if (Test-Path -LiteralPath $FolderOverrides[$slug]) { $script:FolderHow = 'override'; return $FolderOverrides[$slug] }
    if (-not $Quiet) {
      $warnings.Add("$($album.artist) - $($album.title): folderOverrides path does not exist: $($FolderOverrides[$slug])")
    }
  }
  $fp = Get-AlbumFolderPath $album
  if ($fp) {
    $script:FolderHow = 'path'
    if (Test-Path -LiteralPath $fp -PathType Container) { return $fp }
    return $null
  }
  $script:FolderHow = 'name'
  if (-not [string]$album.folderName) { return $null }
  foreach ($root in $PhotoRoots) {
    $candidate = Join-Path $root $album.folderName
    if (Test-Path -LiteralPath $candidate -PathType Container) { return $candidate }
  }
  return $null
}

# The folder an album's export folderPath names on the Drive mount, or '' when it
# gives none. A path of names only: an empty name, '.' or '..', or one carrying a
# path separator, is no path, and is refused by the photo folder guard below.
function Get-AlbumFolderPath($album) {
  $segs = @($album.folderPath | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
  if (-not $segs.Count) { return '' }
  $p = $MyDriveRoot
  foreach ($s in $segs) {
    if ($s -eq '' -or $s -eq '.' -or $s -eq '..' -or $s.IndexOfAny([char[]]'\/') -ge 0) { return '?' }
    $p = Join-Path $p $s
  }
  return $p
}

# THE PHOTO FOLDER GUARD (OI-101; the owner, 2026-11-19: "Refuse the build (Recommended)"). An album whose photo folder
# cannot be found was republished with an EMPTY gallery under a printed warning, and the unattended publish went on;
# now every album whose export names a folder (a folderPath, or a folderName for an export written before the path)
# must resolve to one, and no two albums to the same one, or nothing is built - the auto-publish watcher tries three
# times, two minutes apart (time for a new folder to reach the Drive mount), then holds the export and emails once,
# like the prose and folder guards. A withdrawn album has no folder. A copy of the export carrying no folder keys (the
# site root's public copy, which -CheckOnly probes read) names none and is never refused for it; the sheet's export
# names one for every published album, so a real build refuses an album naming none.
function Test-PhotoFolders($albums) {
  $miss = New-Object System.Collections.Generic.List[string]
  $twice = New-Object System.Collections.Generic.List[string]
  $seen = @{}; $how = @{ path = 0; name = 0; override = 0 }
  foreach ($a in @($albums)) {
    if ([string]$a.status -eq 'withdrawn') { continue }
    $label = "$([string]$a.slug) ($([string]$a.artist) - $([string]$a.title))"
    $names = ([string]$a.folderName -ne '') -or (Get-AlbumFolderPath $a) -or $FolderOverrides.ContainsKey([string]$a.slug)
    if (-not $names) {
      if (-not $CheckOnly) { $miss.Add("${label}: the export names no photo folder for it") }
      continue
    }
    $rf = Resolve-AlbumFolder $a -Quiet
    if (-not $rf) {
      $fp = Get-AlbumFolderPath $a
      if ($fp -eq '?') {
        $miss.Add("${label}: the export's folder path is not a plain path of folder names: " + (@($a.folderPath) -join ' / '))
      } elseif ($script:FolderHow -eq 'path') {
        $miss.Add("${label}: its photo folder is not on the Drive mount at the export's path: $fp")
      } else {
        $miss.Add("${label}: its photo folder '$([string]$a.folderName)' is not in " + ($PhotoRoots -join ' or '))
      }
      continue
    }
    if ($OwnPhotosOnly -and $script:FolderHow -ne 'override' -and -not (Test-InPhotoRoots $rf)) {
      $miss.Add("${label}: its photo folder is outside this collection's own photo folders: $rf")
      continue
    }
    $how[$script:FolderHow] = 1 + [int]$how[$script:FolderHow]
    $key = $rf.TrimEnd('\').ToLowerInvariant()
    try { $key = [IO.Path]::GetFullPath($rf).TrimEnd('\').ToLowerInvariant() } catch { }
    # Two entries of ONE album (the same Album ID) are the same album, never two albums sharing a folder - as the
    # runout guard below never takes the same album as a witness against itself.
    $aid = [string]$a.albumId
    if ($seen.ContainsKey($key)) {
      $prev = $seen[$key]
      if (-not ($aid -and ($aid -ceq $prev.id))) { $twice.Add("${label} and $($prev.label) both take their photos from $rf") }
    }
    else { $seen[$key] = @{ label = $label; id = $aid } }
  }
  return [pscustomobject]@{ miss = $miss; twice = $twice; how = $how }
}

# FOLDER GUARD (2026-10-13): a photo folder holding ANOTHER record is never
# published as this album's. On 10 October one album's folder was overwritten
# with the photos of another copy of the same title - another pressing, its
# runout MFSL2-380 A2 20596.1(3) KW@MOFI where the album's own reads
# XLP-79421-1C 0 A - and the next builds published those photos on the
# album's page, because the build takes its photos from the folder. So the
# album's own runout (the export's "matrix", side by side; a box set's sides 5
# and up are its "boxRunouts", against the folder's "LPn Side s Matrix
# Runout.txt", 2026-11-15) is compared with
# the runout file the folder holds for that side ("NN Side N Matrix
# Runout.txt"), the sheet's own comparison ported line for line: upper case,
# letters and digits only; equal is the same record; differing within the
# first eight characters - or either shorter than four - is ANOTHER record;
# agreeing there and differing after is one record typed twice (a typo, never
# refused: "OWL 044A1 MPO" against "OWL 044A1 MPO TL"). Another record on any
# side refuses the build, like the guards above; nothing to compare on a side,
# or a file that could not be read, refuses nothing. Proven by running
# -CheckOnly -Data on a copy of the export with one album's runout changed to
# another record's.
# The first eight characters were too blunt both ways (review, 2026-10-13), so
# side by side (Get-RunoutPair), in this order: a folder runout that EQUALS
# another album's own runout for that side in this export and not this album's
# is ANOTHER RECORD ("PRLP-7094-A RVG" against "PRLP 7094-A KEVIN GRAY",
# another copy of the same title) - that album named - even within slip
# distance of this album's ("PRLP-7005-A-1 RVG" against "PRLP-7005-A-1 A
# RVG"); then a SLIP is never another record - the same digit runs with at
# most two characters' difference, or one digit run with one digit dropped or
# added ("XLP11068-1A" against "XLP110638-1A"), or one digit dropped or added
# in the first digit run with the rest of the head equal, whatever trails
# after ("XLP11068-1A 0" against "XLP110638-1A 0 TL"), never on a runout under
# four characters; then ANOTHER RECORD is the eight-character call, or a first
# digit run of the same length that differs ("BNST-84226A" against
# "BNST-84229.A", "PHM200202A" against "PHM200207A": another catalogue
# number); anything else agreeing at the head stays a typo.
function Get-RunoutNorm([string]$s) { return ([string]$s).ToUpperInvariant() -creplace '[^A-Z0-9]', '' }
function Get-RunoutVerdict([string]$a, [string]$b) {
  if ($a -ceq $b) { return '' }
  $head = [Math]::Min(8, [Math]::Min($a.Length, $b.Length))
  if ($head -lt 4) { return 'different' }
  if ($a.Substring(0, $head) -ceq $b.Substring(0, $head)) { return 'typo' }
  return 'different'
}
function Get-RunoutDigitRuns([string]$s) { return @([regex]::Matches($s, '[0-9]+') | ForEach-Object { $_.Value }) }
# Insert, drop or change one character at a time; given up once past $cap.
function Get-RunoutEditDistance([string]$a, [string]$b, [int]$cap) {
  if ([Math]::Abs($a.Length - $b.Length) -gt $cap) { return $cap + 1 }
  $prev = New-Object int[] ($b.Length + 1)
  for ($j = 0; $j -le $b.Length; $j++) { $prev[$j] = $j }
  for ($i = 1; $i -le $a.Length; $i++) {
    $cur = New-Object int[] ($b.Length + 1)
    $cur[0] = $i; $lo = $i
    for ($j = 1; $j -le $b.Length; $j++) {
      $cost = if ($a[$i - 1] -ceq $b[$j - 1]) { 0 } else { 1 }
      $v = [Math]::Min([Math]::Min($prev[$j] + 1, $cur[$j - 1] + 1), $prev[$j - 1] + $cost)
      $cur[$j] = $v
      if ($v -lt $lo) { $lo = $v }
    }
    if ($lo -gt $cap) { return $cap + 1 }
    $prev = $cur
  }
  return [Math]::Min($prev[$b.Length], $cap + 1)
}
# The dropped digit with a trailing mark (review, 2026-10-13): "XLP11068-1A 0"
# against "XLP110638-1A 0 TL" is one digit dropped in the matrix number AND a
# mark the other typing left off - three characters apart, past the slip
# below, and the eight-character call read it as another record. The first
# digit runs start at the same place, one is the other with ONE digit taken
# out, and with it taken out the two agree over the head (the first eight
# characters, and at least through the first digit run), whatever trails after.
function Test-RunoutFirstRunSlip([string]$a, [string]$b) {
  $ma = [regex]::Match($a, '[0-9]+'); $mb = [regex]::Match($b, '[0-9]+')
  if (-not $ma.Success -or -not $mb.Success -or ($ma.Index -ne $mb.Index) -or ([Math]::Abs($ma.Value.Length - $mb.Value.Length) -ne 1)) { return $false }
  if ($ma.Value.Length -gt $mb.Value.Length) { $longer = $a; $shorter = $b; $hi = $ma.Value; $lo = $mb.Value }
  else { $longer = $b; $shorter = $a; $hi = $mb.Value; $lo = $ma.Value }
  $at = $ma.Index
  $head = [Math]::Min([Math]::Max(8, $at + $lo.Length), [Math]::Min($longer.Length - 1, $shorter.Length))
  if ($head -lt 4) { return $false }
  for ($k = 0; $k -lt $hi.Length; $k++) {
    if (($hi.Substring(0, $k) + $hi.Substring($k + 1)) -cne $lo) { continue }
    $cut = $longer.Substring(0, $at + $k) + $longer.Substring($at + $k + 1)
    if ($cut.Substring(0, $head) -ceq $shorter.Substring(0, $head)) { return $true }
  }
  return $false
}
# One runout typed twice with a slip: never another record.
function Test-RunoutSlip([string]$a, [string]$b) {
  if (($a -ceq $b) -or [Math]::Min($a.Length, $b.Length) -lt 4) { return $false }
  if (Test-RunoutFirstRunSlip $a $b) { return $true }
  if ((Get-RunoutEditDistance $a $b 2) -gt 2) { return $false }
  $da = @(Get-RunoutDigitRuns $a); $db = @(Get-RunoutDigitRuns $b)
  if (($da -join ',') -ceq ($db -join ',')) { return $true }
  if ($da.Count -ne $db.Count) { return $false }
  $at = -1
  for ($i = 0; $i -lt $da.Count; $i++) {
    if ($da[$i] -ceq $db[$i]) { continue }
    if ($at -ge 0) { return $false }
    $at = $i
  }
  $lo = if ($da[$at].Length -lt $db[$at].Length) { $da[$at] } else { $db[$at] }
  $hi = if ($da[$at].Length -lt $db[$at].Length) { $db[$at] } else { $da[$at] }
  if ($hi.Length - $lo.Length -ne 1) { return $false }
  for ($k = 0; $k -lt $hi.Length; $k++) {
    if (($hi.Substring(0, $k) + $hi.Substring($k + 1)) -ceq $lo) { return $true }
  }
  return $false
}
# One side, both normalised. $other names the album (not this one) whose own
# runout for this side equals the folder's, or ''. Another album's own runout
# ranks FIRST (review, 2026-10-13): it is that album's file even within slip
# distance of this one's - the two copies of one title typed a letter apart
# ("PRLP-7005-A-1 RVG" against "PRLP-7005-A-1 A RVG").
function Get-RunoutPair([string]$r, [string]$f, [string]$other) {
  if ($r -ceq $f) { return [pscustomobject]@{ verdict = 'same'; why = ''; other = '' } }
  if ($other) { return [pscustomobject]@{ verdict = 'different'; why = 'other'; other = $other } }
  if (Test-RunoutSlip $r $f) { return [pscustomobject]@{ verdict = 'typo'; why = 'slip'; other = '' } }
  if ((Get-RunoutVerdict $r $f) -ceq 'different') { return [pscustomobject]@{ verdict = 'different'; why = 'head'; other = '' } }
  $dr = @(Get-RunoutDigitRuns $r); $df = @(Get-RunoutDigitRuns $f)
  if ($dr.Count -and $df.Count -and ($dr[0].Length -eq $df[0].Length) -and ($dr[0] -cne $df[0])) {
    return [pscustomobject]@{ verdict = 'different'; why = 'number'; other = '' }
  }
  return [pscustomobject]@{ verdict = 'typo'; why = ''; other = '' }
}
# A BOX SET's sides 5 and up (2026-11-15): the export's boxRunouts, keyed by the
# box's side number ("5", "6" ...), beside matrix a-d for sides 1-4. Its sides
# in number order, each with the key it is written under; any other key is no
# side of the box and is read by nothing here.
function Get-BoxRunoutSides($album) {
  $br = $album.boxRunouts
  if (-not ($br -is [System.Management.Automation.PSCustomObject])) { return @() }
  return @(@($br.PSObject.Properties | Where-Object { $_.Name -match '^\d{1,3}$' -and [int]$_.Name -ge 5 } |
    ForEach-Object { [pscustomobject]@{ Side = [int]$_.Name; Key = $_.Name } }) | Sort-Object Side)
}
# ...and its track lists past side 4 (2026-11-16): the export's boxTracks, keyed
# the same way, printed after the Side 1-4 lists.
function Get-BoxTrackSides($album) {
  $bt = $album.boxTracks
  if (-not ($bt -is [System.Management.Automation.PSCustomObject])) { return @() }
  return @(@($bt.PSObject.Properties | Where-Object { $_.Name -match '^\d{1,3}$' -and [int]$_.Name -ge 5 } |
    ForEach-Object { [pscustomobject]@{ Side = [int]$_.Name; Key = $_.Name } }) | Sort-Object Side)
}
# An album's own runouts by side: a-d from matrix, then "5" up from boxRunouts.
function Get-AlbumRuns($album) {
  $runs = @{}
  foreach ($s in 'a', 'b', 'c', 'd') { $runs[$s] = $(if ($album.matrix) { [string]$album.matrix.$s } else { '' }) }
  foreach ($bs in @(Get-BoxRunoutSides $album)) {
    if (-not $runs.ContainsKey([string]$bs.Side)) { $runs[[string]$bs.Side] = [string]$album.boxRunouts.($bs.Key) }
  }
  return $runs
}
# The sides a runout map carries, in order: a-d, then the numbered sides as numbers.
function Get-RunoutSides($runs) {
  return @(@('a', 'b', 'c', 'd') + @(@($runs.Keys | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^\d{1,3}$' }) |
    Sort-Object { [int]$_ }))
}
# Every album's own runouts in the export, by side: norm -> the albums typing it.
$RunoutOwners = @{ a = @{}; b = @{}; c = @{}; d = @{} }
foreach ($ao in $json.albums) {
  if (-not $ao.matrix -and -not @(Get-BoxRunoutSides $ao).Count) { continue }
  $aoRuns = Get-AlbumRuns $ao
  foreach ($s in (Get-RunoutSides $aoRuns)) {
    $n = Get-RunoutNorm ([string]$aoRuns[$s])
    if (-not $n) { continue }
    if (-not $RunoutOwners.ContainsKey($s)) { $RunoutOwners[$s] = @{} }
    if (-not $RunoutOwners[$s].ContainsKey($n)) { $RunoutOwners[$s][$n] = New-Object System.Collections.Generic.List[object] }
    $RunoutOwners[$s][$n].Add($ao)
  }
}
# The other album whose own runout for side $s equals $f, as "slug (artist -
# title)"; else ''. Asked only where $f is not this album's own runout for that
# side, so this album can never answer; an entry carrying its Album ID (a
# duplicate of the same album) is never another album.
function Get-RunoutOther($album, [string]$s, [string]$f) {
  if (-not $RunoutOwners.ContainsKey($s) -or -not $RunoutOwners[$s].ContainsKey($f)) { return '' }
  foreach ($o in $RunoutOwners[$s][$f]) {
    if ([string]$album.albumId -and ([string]$o.albumId -ceq [string]$album.albumId)) { continue }
    return ("{0} ({1} - {2})" -f [string]$o.slug, [string]$o.artist, [string]$o.title)
  }
  return ''
}
# The album's runouts against its folder's, by side (A only with A, a box set's
# side 5 only with side 5). Returns
# { verdict: same | typo | different | unknown; side; row; folder; why; other }.
function Get-RunoutBind($rowRuns, $folderRuns, $unread, $album) {
  $diff = $null; $typo = $null; $gap = $false; $compared = 0
  foreach ($s in (Get-RunoutSides $rowRuns)) {
    $r = Get-RunoutNorm ([string]$rowRuns[$s])
    $f = Get-RunoutNorm ([string]$folderRuns[$s])
    if (-not $r) { continue }
    if ($unread[$s]) { $gap = $true; continue }
    if (-not $f) { continue }
    $compared++
    if ($r -ceq $f) { continue }
    $other = if ($album) { Get-RunoutOther $album $s $f } else { '' }
    $pv = Get-RunoutPair $r $f $other
    $at = [pscustomobject]@{ side = $s; row = ([string]$rowRuns[$s]).Trim(); folder = ([string]$folderRuns[$s]).Trim(); why = $pv.why; other = $pv.other }
    if ($pv.verdict -ceq 'different' -and -not $diff) { $diff = $at }
    elseif ($pv.verdict -ceq 'typo' -and -not $typo) { $typo = $at }
  }
  $verdict = if ($diff) { 'different' } elseif ($gap -or $compared -eq 0) { 'unknown' } elseif ($typo) { 'typo' } else { 'same' }
  $pick = if ($diff) { $diff } else { $typo }
  return [pscustomobject]@{ verdict = $verdict; side = $(if ($pick) { $pick.side } else { '' })
    row = $(if ($pick) { $pick.row } else { '' }); folder = $(if ($pick) { $pick.folder } else { '' })
    why = $(if ($pick) { $pick.why } else { '' }); other = $(if ($pick) { $pick.other } else { '' }) }
}
$photoFolders = Test-PhotoFolders $json.albums
if ($photoFolders.miss.Count -gt 0 -or $photoFolders.twice.Count -gt 0) {
  $photoFolders.miss | ForEach-Object { Write-Host "PHOTO FOLDER: $_" -ForegroundColor Red }
  $photoFolders.twice | ForEach-Object { Write-Host "PHOTO FOLDER: $_" -ForegroundColor Red }
  throw ("Photo folder guard failed - " + $photoFolders.miss.Count + " album(s) whose photo folder cannot be found, " +
    $photoFolders.twice.Count + " pair(s) taking their photos from one folder: each page would be published without " +
    "its photographs, or with another album's. Put the folder back, or re-export if it was moved or renamed in Drive " +
    "(the export reads each folder's path afresh). Nothing was built.")
}
Write-Host ("Photo folders: " + $photoFolders.how['path'] + " found by the export's path, " + $photoFolders.how['name'] +
  " by name in " + ($PhotoRoots -join ' / ') + ", " + $photoFolders.how['override'] + " by folderOverrides.") -ForegroundColor DarkGray

$runoutHits = New-Object System.Collections.Generic.List[string]
$runoutRead = 0; $runoutCounts = @{}
foreach ($a in $json.albums) {
  if ([string]$a.status -eq 'withdrawn' -or (-not $a.matrix -and -not @(Get-BoxRunoutSides $a).Count)) { continue }
  $rowRuns = Get-AlbumRuns $a; $anyRun = $false
  foreach ($s in (Get-RunoutSides $rowRuns)) {
    if (([string]$rowRuns[$s]).Trim()) { $anyRun = $true }
  }
  if (-not $anyRun) { continue }
  $rf = Resolve-AlbumFolder $a -Quiet
  if (-not $rf) { continue }
  $scan = Get-FolderScan $rf
  $folderRuns = @{}; $unreadRuns = @{}
  foreach ($ro in @($scan.runouts)) {
    if (-not $ro) { continue }
    $side = [string]$ro.Side
    if ($folderRuns.ContainsKey($side) -or $unreadRuns.ContainsKey($side)) { continue }
    if ($ro.Unread) { $unreadRuns[$side] = $true } else { $folderRuns[$side] = [string]$ro.Text }
  }
  $runoutRead++
  $rb = Get-RunoutBind $rowRuns $folderRuns $unreadRuns $a
  $runoutCounts[$rb.verdict] = 1 + [int]$runoutCounts[$rb.verdict]
  if ($rb.verdict -ceq 'different') {
    # side A-D is matrix a-d, Side 1-4; a box set's side 5 up is named by its number both times
    $sideNo = if ([string]$rb.side -match '^\d+$') { [string]$rb.side } else { [string]('abcd'.IndexOf($rb.side) + 1) }
    $runoutHits.Add(("{0} ({1} - {2}): side {3} of the export reads ""{4}"" but the Side {5} runout file in its photo folder ""{6}"" reads ""{7}""{8}" -f
      [string]$a.slug, [string]$a.artist, [string]$a.title, ([string]$rb.side).ToUpper(), $rb.row, $sideNo, $rf, $rb.folder,
      $(if ($rb.other) { " - the runout of " + $rb.other } else { '' })))
  }
}
if ($runoutHits.Count -gt 0) {
  $runoutHits | ForEach-Object { Write-Host "RUNOUT: $_" -ForegroundColor Red }
  throw ("Folder guard failed - " + $runoutHits.Count + " album(s) whose photo folder holds another record: " +
    "its runout file is not the same pressing as the album's own runout, so its photos would be published " +
    "on the wrong page. Settle each with its Side 1 Label photo, never with the names, put the folder right " +
    "and re-export. Nothing was built.")
}
Write-Host ("Folder guard: $runoutRead photo folder(s) read against their album's runouts - " +
  [int]$runoutCounts['same'] + " the same, " + [int]$runoutCounts['typo'] + " typed slightly differently, " +
  [int]$runoutCounts['unknown'] + " with nothing to compare.") -ForegroundColor DarkGray

if ($CheckOnly) {
  Write-Host ("Export passes every guard: " + @($json.albums).Count + " album(s) in $DataFile. Nothing was built.") -ForegroundColor Green
  return
}

# Per-album crawler policy. Absent "listed" (the current export shape) leaves
# a page indexable; the unpublish work adds "listed": false for unlisted rows.
function Test-Noindex($album) {
  if ([string]$album.status -eq 'withdrawn') { return $true }
  if ($NoindexSold -and $album.tab -eq 'Sold') { return $true }
  if ($album.listed -eq $false) { return $true }
  return $false
}

$generated = [datetime]::Parse($json.generated, $null,
  [System.Globalization.DateTimeStyles]::RoundtripKind)
if (((Get-Date).ToUniversalTime() - $generated.ToUniversalTime()).TotalDays -gt 7) {
  Write-Host "WARNING: collection.json is over 7 days old ($($json.generated)) - re-export from the sheet?" -ForegroundColor Yellow
}
$genDate = $generated.ToString('yyyy-MM-dd')
$year = (Get-Date).Year
$base = $json.site.baseUrl.TrimEnd('/')
# Canonical URL base for THIS tenant: the owner's is the site root; a client's
# is the site root plus its collection prefix. Used for canonical + sitemap URLs.
if ($private) { $tenantBase = ($base -replace '^https?://', ('https://' + [string]$tenantCfg.slug + '.')) }
elseif ($urlPrefix -ne '') { $tenantBase = "$base/$urlPrefix" }
else { $tenantBase = $base }
# Where photos are served from (R2). Prefer the export's own value so the sheet
# stays the single source of truth once it emits it; fall back otherwise.
$assetBase = [string]$json.site.assetBaseUrl
if ([string]::IsNullOrWhiteSpace($assetBase)) { $assetBase = [string]$tenantCfg.assetBase }
if ([string]::IsNullOrWhiteSpace($assetBase)) { $assetBase = $AssetBaseDefault }
$assetBase = $assetBase.TrimEnd('/')

# ---------- templates ----------
$tplAlbum = [IO.File]::ReadAllText((Join-Path $Site 'templates\album.html'), [Text.Encoding]::UTF8)
$tplIndex = [IO.File]::ReadAllText((Join-Path $Site 'templates\archive-index.html'), [Text.Encoding]::UTF8)
$tplLanding = [IO.File]::ReadAllText((Join-Path $Site 'templates\landing.html'), [Text.Encoding]::UTF8)
$tplAbout = [IO.File]::ReadAllText((Join-Path $Site 'templates\about.html'), [Text.Encoding]::UTF8)
$tplWithdrawn = [IO.File]::ReadAllText((Join-Path $Site 'templates\withdrawn.html'), [Text.Encoding]::UTF8)
$tplNotFound = [IO.File]::ReadAllText((Join-Path $Site 'templates\404.html'), [Text.Encoding]::UTF8)
$tplClientCollection = [IO.File]::ReadAllText((Join-Path $Site 'templates\client-collection.html'), [Text.Encoding]::UTF8)
$tplCatalogue = [IO.File]::ReadAllText((Join-Path $Site 'templates\catalogue.html'), [Text.Encoding]::UTF8)

# ---------- asset versions ----------
# The stylesheet and script are linked with a short content hash, so a changed
# asset is a NEW URL that no cache can answer from an old copy. GitHub Pages
# serves /assets/ with max-age=600 and there is no way to set headers on it,
# so without this a returning visitor spends up to ten minutes rendering new
# HTML against the previous stylesheet - which does not look like a stale
# cache, it looks like the layout is broken.
#
# Hashed per file, not one version for both: a CSS edit should not also make
# every visitor re-fetch the JS.
#
# The cost lands on the album pages, which are otherwise written to be
# byte-stable across publishes (see the note in album.html): a CSS edit now
# rewrites all of them, one fresh git blob each. That is per CSS CHANGE, not
# per publish - rare enough to be worth it, where a per-publish timestamp was
# not. The hash is of the content, so reverting a CSS edit restores the old
# URL rather than churning to a third value.
function AssetVer([string]$rel) {
  $p = Join-Path $Site $rel
  if (-not (Test-Path $p)) { return '0' }
  return (Get-FileHash $p -Algorithm MD5).Hash.Substring(0, 8).ToLowerInvariant()
}
$vCss = AssetVer 'assets\site.css'
$vJs  = AssetVer 'assets\site.js'

# ---------- analytics ----------
# Cloudflare Web Analytics on the PUBLIC site only: the beacon is cookieless
# and aggregate (page views, referrers, countries, web vitals), which is what
# the privacy page promises. A client's private archive gets no beacon at
# all - the placeholder is emptied for every tenant but the owner. The token
# is public by design (it is in the served HTML); the site is
# dash.cloudflare.com > Analytics > Web analytics. Hand-maintained pages
# (privacy, terms) carry the tag verbatim.
$analytics = ''
if ($Tenant -eq 'owner') {
  $analytics = "<!-- Cloudflare Web Analytics: cookieless, aggregate only, public site only -->`n" +
    "<script defer src=`"https://static.cloudflareinsights.com/beacon.min.js`" " +
    "data-cf-beacon='{`"token`": `"4e699adda94b479c8c0ebb9567167811`"}'></script>`n"
}
foreach ($n in 'tplAlbum','tplIndex','tplLanding','tplAbout','tplWithdrawn','tplNotFound','tplClientCollection','tplCatalogue') {
  Set-Variable $n ((Get-Variable $n -ValueOnly).Replace('{{ANALYTICS}}', $analytics))
}

if (-not (Test-Path $Albums)) { New-Item -ItemType Directory $Albums | Out-Null }

# ---------- workers ----------
# Measured on this machine: ~190 ms of CPU per photo (decode + two scales) and
# ~11 ms to read it off the Drive mount, so a full rebuild is CPU-bound and
# scales with cores. Cores minus one leaves the machine usable - publishing
# runs on the owner's desktop while they are using it.
$MaxWorkers = [Math]::Max(1, [Math]::Min(8, [Environment]::ProcessorCount - 1))

# (The source folder scan cache - Get-FolderScan, Get-SourceShots - sits above
# the folder guard, which reads every album's folder first.)

# Photos are collected across the whole build and processed in one batch after
# the album loop (see below), not album by album: 25 albums of nine photos
# would otherwise mean 25 barriers, the pool draining at the tail of each.
$ResizeJobs = New-Object System.Collections.ArrayList
$PendingManifests = New-Object System.Collections.ArrayList

$built = 0; $photosDone = 0; $photosSkipped = 0
$warnings = New-Object System.Collections.Generic.List[string]
# Three index pages: Personal Archive (/albums/, Collection tab), Available
# from Archive (/available/, For Sale tab) and Sold (/sold/, Sold tab). The
# sold index carries no prices and no listing links - it is the record of what
# the archive has documented and passed on, not a storefront.
# Collection cards are held as rows, not appended HTML: the Personal Archive
# is ordered by genre then artist after the loop (see below).
$collectionRows = New-Object System.Collections.ArrayList
$cardsAvailable = New-Object System.Text.StringBuilder
# Sold cards are held as rows, not appended HTML: they are ordered by the
# sheet's Date Sold column after the loop, newest sale first.
$soldRows = New-Object System.Collections.ArrayList
$collectionCount = 0; $availableCount = 0; $soldCount = 0; $unlistedCount = 0
$withdrawnCount = 0; $photosPurged = 0
$slugSet = @{}

# Each artist's main genre, which every card of that artist files under (see
# LeadGenre): the family most of the artist's records name as their lead, over
# every tab of the export; a tie goes to the family listed first in
# $LeadGenres, so the answer never depends on row order.
$leadTally = @{}
foreach ($a in $json.albums) {
  if ([string]$a.status -eq 'withdrawn') { continue }
  $l = LeadGenre (MainGenreCell ([string]$a.genre))
  if (-not $l) { continue }
  $k = ArtistFileKey $a
  # "Various Artists" is not an artist with a usual genre: every compilation
  # shares the credit, so a various-artists soundtrack would otherwise take
  # the genre of unrelated compilations. It gets no entry and files as Other.
  if ($k -match '^(various( artists)?|v\.?\s?a\.?)$') { continue }
  if (-not $leadTally.ContainsKey($k)) { $leadTally[$k] = @{} }
  $leadTally[$k][$l] = 1 + [int]$leadTally[$k][$l]
}
$ArtistLead = @{}
foreach ($k in $leadTally.Keys) {
  $best = ''; $bestN = 0
  foreach ($fam in $LeadGenres) {
    $n = [int]$leadTally[$k][$fam[0]]
    if ($n -gt $bestN) { $best = $fam[0]; $bestN = $n }
  }
  $ArtistLead[$k] = $best
}
# The owner's overrides (artist-genres.json) win over the tally.
# A value that is no family name is refused with a warning, never invented as
# a new divider; an artist not in the export is named too (a typo or a rename).
$famNames = @($LeadGenres | ForEach-Object { $_[0] }) + @('Other')
foreach ($k in $ArtistGenreOverrides.Keys) {
  $v = $ArtistGenreOverrides[$k]
  $fam = $famNames | Where-Object { $_ -eq $v } | Select-Object -First 1
  if (-not $fam) {
    $warnings.Add("artist-genres.json: '$v' for '$k' is not a genre divider (use one of: $($famNames -join ', ')) - ignored")
    continue
  }
  if (-not ($json.albums | Where-Object { [string]$_.status -ne 'withdrawn' -and (ArtistFileKey $_) -eq $k })) {
    $warnings.Add("artist-genres.json: no record in the export files under '$k' - check the spelling")
  }
  $ArtistLead[$k] = $fam
}

foreach ($album in $json.albums) {
  $slug = $album.slug
  $slugSet[$slug] = $true
  $dir = Join-Path $Albums $slug

  # ----- withdrawn: tombstone, photos deleted, URL preserved -----
  # The slug stays in $slugSet so the prune leaves the directory alone: the
  # address must keep resolving, because it may sit in a Discogs listing
  # comment. The export carries only artist/title/slug for these rows, so
  # there is nothing here to render but the notice.
  if ([string]$album.status -eq 'withdrawn') {
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory $dir | Out-Null }
    $wImg = Join-Path $dir 'img'
    if (Test-Path $wImg) {
      [IO.Directory]::Delete((Convert-Path $wImg), $true)
      $photosPurged++
    }
    $t = $tplWithdrawn.Replace('{{ROOT}}', $RootAlbum)
    $t = $t.Replace('{{YEAR}}', "$year")
    $t = $t.Replace('{{MAIL_U}}', $MailUser).Replace('{{MAIL_D}}', $MailDomain)
    $t = $t.Replace('{{VCSS}}', $vCss).Replace('{{VJS}}', $vJs)
    Write-Utf8 (Join-Path $dir 'index.html') $t
    $withdrawnCount++
    $built++
    continue
  }

  $imgDir = Join-Path $dir 'img'
  $thumbDir = Join-Path $imgDir 't'
  # Absolute R2 base for this album's photos - the page HTML points here, not
  # at its own img/ directory (which is no longer published to Pages).
  # Public/owner: absolute R2 URLs. Private client: relative (served from the
  # private bucket via the Worker, behind Access), so the tree is host-portable.
  $imgUrl = if ($private) { 'img' } else { "$assetBase/albums/$slug/img" }
  foreach ($d in @($dir, $imgDir, $thumbDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory $d | Out-Null }
  }

  # ----- photos -----
  # The folder the folder guard read (Resolve-AlbumFolder): one resolution for both.
  $srcFolder = Resolve-AlbumFolder $album
  $shots = @()
  if ($null -eq $srcFolder) {
    $warnings.Add("$($album.artist) - $($album.title): photo folder '$($album.folderName)' not found under any photo root - point to it in build.config.json: ""folderOverrides"": { ""$slug"": ""<full path>"" } (or add its parent folder to ""photoRoots"")")
  } else {
    $files = Get-SourceShots $srcFolder
    $scanOf = Get-FolderScan $srcFolder
    if ($scanOf.album -and $scanOf.album.Unread) {
      $warnings.Add("$($album.artist) - $($album.title): album.json in its photo folder could not be read, so its LP photos were placed without its disc marks this build (it is read again next build)")
    }
    foreach ($d in @($scanOf.dups)) {
      if ($d) { $warnings.Add("$($album.artist) - $($album.title): two different files for one photo in its folder ('$($d.Of)' and '$($d.Name)') - both shown; trash the wrong one in Drive") }
    }

    # incremental manifest: "name|length|mtimeticks" per source file, plus a
    # cfg entry - changing sizes/quality/watermark rebuilds every photo.
    $cfgKey = "cfg|$WebEdge|$ThumbEdge|$JpegQ|$Watermark|wm2"
    $maniFile = Join-Path $imgDir 'manifest.json'
    $old = @{}
    if ((Test-Path $maniFile) -and -not $Force) {
      (ConvertFrom-Json ([IO.File]::ReadAllText($maniFile))) | ForEach-Object { $old[$_] = $true }
    }
    if (-not $old.ContainsKey($cfgKey)) { $old = @{} }
    $newMani = @($cfgKey)
    $wanted = @{}
    foreach ($s in $files) {
      # "NN-<shot>.jpg" for a numbered shot, "lpN-<shot>.jpg" for a box set's LP file (Get-FolderScan)
      $outName = $s.OutName
      $key = $s.Name + '|' + $s.Length + '|' + $s.Ticks
      $newMani += $key
      $wanted[$outName] = $true
      $web = Join-Path $imgDir $outName
      $thumb = Join-Path $thumbDir $outName
      if ($old.ContainsKey($key) -and (Test-Path $web) -and (Test-Path $thumb)) {
        $photosSkipped++
      } else {
        [void]$ResizeJobs.Add([pscustomobject]@{ Src = $s.Path; Web = $web; Thumb = $thumb })
        $photosDone++
      }
      $shots += [pscustomobject]@{ Name = $outName; Shot = $s.Shot }
    }
    # prune outputs whose source is gone
    Get-ChildItem $imgDir -File -Filter '*.jpg' | Where-Object { -not $wanted.ContainsKey($_.Name) } |
      ForEach-Object { Remove-Item $_.FullName -Force }
    Get-ChildItem $thumbDir -File -Filter '*.jpg' | Where-Object { -not $wanted.ContainsKey($_.Name) } |
      ForEach-Object { Remove-Item $_.FullName -Force }
    # Deferred until the photos actually exist - see the batch after this loop.
    [void]$PendingManifests.Add([pscustomobject]@{
      Path = $maniFile; Json = (ConvertTo-Json $newMani -Compress) })
  }

  # ----- page fragments -----
  $enc = @{}
  foreach ($p in 'artist','title','year','labelName','labelNumber','monoStereo','countryOfOrigin',
                 'format','genre','speed','coverGrade','vinylGrade') {
    $v = [string]$album.$p
    $enc[$p] = HtmlEnc $v.Trim()
  }

  $subParts = @()
  if ($enc.year) { $subParts += $enc.year }
  $lab = ($enc.labelName + ' ' + $enc.labelNumber).Trim()
  if ($lab) { $subParts += $lab }
  if ($enc.monoStereo) { $subParts += $enc.monoStereo }
  if ($enc.countryOfOrigin) { $subParts += $enc.countryOfOrigin }
  $fsParts = @()
  if ($enc.format) { $fsParts += $enc.format }
  if ($enc.speed) { $fsParts += $enc.speed }
  if ($fsParts.Count -gt 0) { $subParts += ($fsParts -join " $mid ") }
  $subtitle = $subParts -join " &nbsp;$mid&nbsp; "

  $gallery = ''
  if ($shots.Count -gt 0) {
    $hero = $shots[0]
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('  <section class="gallery">')
    [void]$sb.AppendLine('    <figure class="hero-shot"><img src="' + $imgUrl + '/' + $hero.Name +
      '" data-caption="' + (HtmlEnc $hero.Shot) + '" alt="' +
      (HtmlEnc ($album.artist + ' - ' + $album.title + ': ' + $hero.Shot)) + '"></figure>')
    if ($shots.Count -gt 1) {
      [void]$sb.AppendLine('    <div class="strip">')
      foreach ($s in ($shots | Select-Object -Skip 1)) {
        [void]$sb.AppendLine('      <img src="' + $imgUrl + '/t/' + $s.Name + '" data-full="' + $imgUrl + '/' + $s.Name +
          '" data-caption="' + (HtmlEnc $s.Shot) + '" alt="' + (HtmlEnc $s.Shot) +
          '" loading="lazy">')
      }
      [void]$sb.AppendLine('    </div>')
    }
    [void]$sb.AppendLine('  </section>')
    $gallery = $sb.ToString()
  }

  $rows = New-Object System.Text.StringBuilder
  $detailDefs = @(
    @('Label', $enc.labelName), @('Catalogue number', $enc.labelNumber),
    @('Year', $enc.year), @('Mono / Stereo', $enc.monoStereo),
    @('Country', $enc.countryOfOrigin), @('Format', $enc.format),
    @('Speed', $enc.speed), @('Genre', $enc.genre),
    @('Producer', (HtmlEnc ([string]$album.producer).Trim())),
    @('Composer', (HtmlEnc ([string]$album.composer).Trim())),
    @('Conductor', (HtmlEnc ([string]$album.conductor).Trim())),
    @('Performer / Orchestra', (HtmlEnc ([string]$album.performerOrchestra).Trim())),
    @('Musicians', (HtmlEnc ([string]$album.musicians).Trim()))
  )
  foreach ($d in $detailDefs) {
    if ($d[1] -ne '') {
      [void]$rows.AppendLine('      <tr><th>' + $d[0] + '</th><td>' + $d[1] + '</td></tr>')
    }
  }
  $details = Section 'details' 'Pressing details' ('    <table><tbody>' + "`n" +
    $rows.ToString() + '    </tbody></table>')

  $mx = New-Object System.Text.StringBuilder
  foreach ($side in 'a','b','c','d') {
    $v = ([string]$album.matrix.$side).Trim()
    if ($v -ne '') { [void]$mx.AppendLine('Side ' + $side.ToUpper() + ':  ' + $v) }
  }
  # a box set's sides 5 and up, by number, after sides A-D
  foreach ($bs in @(Get-BoxRunoutSides $album)) {
    $v = ([string]$album.boxRunouts.($bs.Key)).Trim()
    if ($v -ne '') { [void]$mx.AppendLine('Side ' + $bs.Side + ':  ' + $v) }
  }
  $matrix = ''
  if ($mx.Length -gt 0) {
    $matrix = Section 'matrix' 'Matrix / Runout' ('    <pre>' + (HtmlEnc $mx.ToString().TrimEnd()) + '</pre>')
  }

  $secStory = Section 'story' 'The Album' (Prose ([string]$album.albumStory))
  $secPressing = Section 'pressing' 'This Pressing' (Prose ([string]$album.lpNotes))
  $secLabel = Section 'label' 'The Label' (Prose ([string]$album.labelNotes))
  $secFidelity = Section 'fidelity' 'Fidelity' (Prose ([string]$album.fidelity))
  $secNotes = Section 'notes' 'Notes' (Prose ([string]$album.generalNotes))

  $tl = New-Object System.Text.StringBuilder
  for ($i = 0; $i -lt 4; $i++) {
    $v = ([string]$album.sides[$i]).Trim()
    if ($v -ne '') {
      [void]$tl.AppendLine('      <div class="side"><h3>Side ' + ($i + 1) + '</h3><pre>' +
        (HtmlEnc $v) + '</pre></div>')
    }
  }
  # a box set's sides 5 and up, by number, after side 4
  foreach ($bs in @(Get-BoxTrackSides $album)) {
    $v = ([string]$album.boxTracks.($bs.Key)).Trim()
    if ($v -ne '') {
      [void]$tl.AppendLine('      <div class="side"><h3>Side ' + $bs.Side + '</h3><pre>' +
        (HtmlEnc $v) + '</pre></div>')
    }
  }
  $tracklist = ''
  if ($tl.Length -gt 0) {
    $tracklist = Section 'tracklist-wrap' 'Tracklist' ('    <div class="tracklist">' + "`n" +
      $tl.ToString() + '    </div>')
  }

  $chronology = ''
  $chron = [string]$album.variantChronology
  if ($null -ne $album.variantChronology -and $chron.Trim() -ne '') {
    $chronology = Section 'chronology' 'Variant chronology' ('    <pre>' +
      (HtmlEnc $chron.Trim()) + '</pre>')
  }

  $cond = New-Object System.Text.StringBuilder
  if ($enc.coverGrade) { [void]$cond.AppendLine('      <dt>Cover</dt><dd>' + $enc.coverGrade + '</dd>') }
  if ($enc.vinylGrade) { [void]$cond.AppendLine('      <dt>Vinyl</dt><dd>' + $enc.vinylGrade + '</dd>') }
  $condition = ''
  if ($cond.Length -gt 0) {
    $condition = Section 'condition' 'Condition' ('    <dl>' + "`n" + $cond.ToString() + '    </dl>')
  }

  $descSrc = ([string]$album.lpNotes).Trim()
  if ($descSrc -eq '') { $descSrc = ([string]$album.albumStory).Trim() }
  $descSrc = $descSrc -replace '\s+', ' '
  if ($descSrc.Length -gt 155) { $descSrc = $descSrc.Substring(0, 152).TrimEnd() + '...' }

  # For Sale albums link out to their live Discogs listing right after the
  # details table (2026-08-14, owner request). Outbound INTO a marketplace -
  # no prices, no off-platform selling; vanishes when the record sells.
  #
  # A Sold row usually still carries the URL of the listing it sold from, so
  # the tab decides the wording, not the presence of the link: a sold record
  # says so plainly and links nowhere, or the page would send a reader to a
  # listing that no longer exists.
  $listingSec = ''
  $dgUrl = [string]$album.discogsListingUrl
  $ebUrl = [string]$album.ebayItemUrl
  if ($album.tab -eq 'Sold') {
    $listingSec = Section 'availability' 'Availability' ('    <p class="prose">This record ' +
      'has been sold. Its documentation stays here.</p>')
  } elseif ($dgUrl -ne '' -or $ebUrl -ne '') {
    # One "listed for sale" line, one anchor per marketplace it is on, joined
    # with "or". A record may be on Discogs, eBay, or both.
    $links = New-Object System.Collections.Generic.List[string]
    if ($dgUrl -ne '') {
      [void]$links.Add('<a href="' + (HtmlEnc $dgUrl) +
        '" target="_blank" rel="noopener">view the listing on Discogs</a>')
    }
    if ($ebUrl -ne '') {
      [void]$links.Add('<a href="' + (HtmlEnc $ebUrl) +
        '" target="_blank" rel="noopener">view the listing on eBay</a>')
    }
    $listingSec = Section 'availability' 'Availability' ('    <p class="prose">This record ' +
      'is currently listed for sale: ' + ($links -join ' or ') + '.</p>')
  }

  # Section order per the owner's spec (2026-08-13): [Availability,]
  # Matrix/Runout, Condition, Variant chronology, This Pressing, The Album,
  # Tracklist, The Label, Fidelity, Notes.
  $content = $listingSec + $matrix + $condition + $chronology + $secPressing + $secStory +
    $tracklist + $secLabel + $secFidelity + $secNotes

  $page = $tplAlbum.Replace('{{ARTIST}}', $enc.artist).Replace('{{TITLE}}', $enc.title)
  $page = $page.Replace('{{SUBTITLE}}', $subtitle)
  $page = $page.Replace('{{META_DESC}}', (HtmlEnc $descSrc))
  $page = $page.Replace('{{CANONICAL}}', "$base/albums/$slug/")
  $robots = ''
  if (Test-Noindex $album) { $robots = "`n<meta name=""robots"" content=""noindex"">" }
  $page = $page.Replace('{{ROBOTS}}', $robots)
  # The site nav (per tenant). On an album page nothing is aria-current; a Sold
  # album still gets the Sold sublink so a reader can step back up to /sold/
  # rather than Available, then Sold, then find the card again. Build-Nav does
  # all of this - Collection and For Sale album pages get the plain nav.
  $page = $page.Replace('{{NAV}}', (Build-Nav 'album' $RootAlbum ([string]$album.tab)))
  $page = $page.Replace('{{GALLERY}}', $gallery).Replace('{{DETAILS}}', $details)
  $page = $page.Replace('{{CONTENT}}', $content)
  # No {{GENERATED}} here - album.html deliberately carries no build date, so
  # a page's bytes change only when its content does (see the note in the
  # template). The index pages and the sitemap still carry the date.
  $page = $page.Replace('{{YEAR}}', "$year")
  $page = $page.Replace('{{ROOT}}', $RootAlbum)
  $page = $page.Replace('{{MAIL_U}}', $MailUser).Replace('{{MAIL_D}}', $MailDomain)
  $page = $page.Replace('{{VCSS}}', $vCss).Replace('{{VJS}}', $vJs)
  Write-Utf8 (Join-Path $dir 'index.html') $page
  $built++

  # ----- index card -----
  $coverThumb = ''
  $firstCover = $shots | Where-Object { $_.Name -like '01-*' } | Select-Object -First 1
  if ($firstCover) {
    $coverThumb = if ($private) { "$slug/img/t/$($firstCover.Name)" }
                  else { "$assetBase/albums/$slug/img/t/$($firstCover.Name)" }
  }
  $search = (($album.artist + ' ' + $album.title + ' ' + $album.labelName + ' ' +
    $album.labelNumber + ' ' + $album.year + ' ' + $album.genre).ToLowerInvariant() -replace '\s+', ' ').Trim()
  $coverHtml = '<div class="cover"></div>'
  if ($coverThumb -ne '') {
    $coverHtml = '<div class="cover"><img src="' + $coverThumb + '" alt="" loading="lazy"></div>'
  }
  # The card's LINK is relative to the index page rendering it: /albums/ links
  # its own children directly; /available/ and /sold/ reach across with
  # ../albums/. (The cover IMAGE is now an absolute R2 URL, so it needs no such
  # prefix - the same cover markup serves every index.)
  # Cross-tab card link prefix. Private clients have a single /albums/ index
  # (all their records), so cards always link to <slug>/ with no prefix.
  $p = ''
  if (-not $private -and $album.tab -ne 'Collection') { $p = '../albums/' }
  $coverHtmlP = $coverHtml
  # Date Sold, on Sold cards only. ISO in the sheet, spelled out here - and
  # day-first with the month named, so no reader has to guess whether 08-09
  # means August or September. Anything that is not a clean ISO date is
  # treated as absent: it also drops the card to the end of the ordering.
  $sd = ''
  $soldLine = ''
  if ($album.tab -eq 'Sold') {
    $sd = ([string]$album.soldDate).Trim()
    if ($sd -notmatch '^\d{4}-\d{2}-\d{2}$') {
      $sd = ''
    } else {
      $soldLine = '<p class="sold">Sold ' + ([datetime]::ParseExact($sd, 'yyyy-MM-dd', $null).
        ToString('d MMMM yyyy', [Globalization.CultureInfo]::InvariantCulture)) + '</p>'
    }
  }
  # Sort keys for the streaming index's "Order by" control (site.js reads these
  # data-* attributes): artist with a leading "The" dropped, title, primary
  # genre (the part before " - "), label, and a 4-digit year (9999 if none).
  # The card SORTS on the name the collector files the album under and PRINTS
  # the credit the label carries. They are different strings on purpose: one
  # artist's records are credited many ways across their sleeves ("Miles Davis",
  # "Miles Davis Quintet", "The Miles Davis Quintet", "Miles Davis All Stars"),
  # and until the sheet started exporting `fileUnder` each spelling filed in a
  # different place - 32 cards of one artist spread over 49 positions of the
  # index, and every other ordering degraded too, since this key is also the
  # tie-break in site.js. An export made before that field existed carries
  # none, so the old expression stays as the fallback: leading "The" dropped,
  # which is what the sheet now does unconditionally as well.
  $artistKey = ArtistFileKey $album
  $titleKey  = ([string]$album.title).Trim().ToLowerInvariant()
  $genreDisp = MainGenreCell ([string]$album.genre)
  # An artist's records all sit under the artist's main genre (owner,
  # 2026-09-22: Nina Simone had been split over Jazz, Soul & Funk, Blues and
  # Pop by her records' own cells). The record's own lead genre is used only
  # where the artist has no main genre: Various Artists, or a credit whose
  # every cell names none (then Other).
  $leadGenre = [string]$ArtistLead[$artistKey]
  if (-not $leadGenre) { $leadGenre = LeadGenre $genreDisp }
  if (-not $leadGenre) { $leadGenre = 'Other' }
  # The divider a card sits under must be findable by its own name: the
  # filter reads data-search, and "Soul & Funk" is in no Genre cell.
  $search = ($search + ' ' + $leadGenre.ToLowerInvariant()).Trim()
  $genreKey  = $genreDisp.ToLowerInvariant()
  $labelKey  = ([string]$album.labelName).Trim().ToLowerInvariant()
  $yearNum   = if ([string]$album.year -match '(\d{4})') { $matches[1] } else { '9999' }
  # Card meta line: year · label + channel · genre (primary), matching the
  # streaming tiles. The channel is the cell's leading Mono / Stereo word only
  # ("CBS Stereo"); the album page carries the cell in full.
  $labelLine = $enc.labelName
  if ([string]$album.monoStereo -match '^\s*(Mono|Stereo)\b') {
    $labelLine = ($labelLine + ' ' + $matches[1]).Trim()
  }
  $metaLine = (($enc.year, $labelLine, (HtmlEnc $genreDisp) |
    Where-Object { $_ -ne '' }) -join " $mid ")
  $cardHtml = '<a class="card" href="' + $p + $slug + '/" data-search="' +
    (HtmlEnc $search) + '" data-artist="' + (HtmlEnc $artistKey) + '" data-title="' +
    (HtmlEnc $titleKey) + '" data-genre="' + (HtmlEnc $genreKey) + '" data-label="' +
    (HtmlEnc $labelKey) + '" data-year="' + $yearNum + '" data-lead="' +
    (HtmlEnc $leadGenre) + '">' + $coverHtmlP +
    '<div class="meta"><p class="t">' + $enc.title + '</p><p class="a">' + $enc.artist +
    '</p><p class="y">' + $metaLine + '</p>' + $soldLine + '</div></a>'
  # Unlisted albums keep their page and their URL but get no card on any
  # index, whichever tab they sit on. Their sitemap entry and noindex are
  # handled by Test-Noindex above.
  if ($private) {
    # Private client: every record goes into the one collection index,
    # regardless of tab (they are not selling here).
    $primaryGenre = (([string]$album.genre).Trim() -split ' - ', 2)[0].Trim().ToLowerInvariant()
    [void]$collectionRows.Add([pscustomobject]@{
      Genre  = $primaryGenre
      Artist = $artistKey
      Seq    = $collectionRows.Count; Html = $cardHtml
    })
    $collectionCount++
  } elseif (Test-Noindex $album) {
    $unlistedCount++
  } elseif ($album.tab -eq 'Collection') {
    # Ordering waits until every row is in - see below. Sort keys are held
    # lower-cased, and a leading "The " is dropped from the artist key so
    # bands like "The Band" file under B, not T.
    # Group on the primary genre only (the part before " - "), so every "jazz -
    # <subgenre>" files together and the artist sort keeps one artist adjacent
    # within it, rather than the subgenre string splitting them apart.
    $primaryGenre = (([string]$album.genre).Trim() -split ' - ', 2)[0].Trim().ToLowerInvariant()
    [void]$collectionRows.Add([pscustomobject]@{
      Genre  = $primaryGenre
      Artist = $artistKey
      Seq    = $collectionRows.Count; Html = $cardHtml
    })
    $collectionCount++
  } elseif ($album.tab -eq 'For Sale') {
    # One listing link per marketplace the record is on; each stacks as its own
    # centred line under the card.
    $listing = ''
    $dgUrl = [string]$album.discogsListingUrl
    $ebUrl = [string]$album.ebayItemUrl
    if ($dgUrl -ne '') {
      $listing += '<p class="listing-link"><a href="' + (HtmlEnc $dgUrl) +
        '" target="_blank" rel="noopener">View listing on Discogs</a></p>'
    }
    if ($ebUrl -ne '') {
      $listing += '<p class="listing-link"><a href="' + (HtmlEnc $ebUrl) +
        '" target="_blank" rel="noopener">View listing on eBay</a></p>'
    }
    [void]$cardsAvailable.AppendLine('    <div class="card-wrap">' + $cardHtml + $listing + '</div>')
    $availableCount++
  } elseif ($album.tab -eq 'Sold') {
    # No listing link: the record is gone, only its documentation is still
    # here. Ordering waits until every row is in - see below.
    [void]$soldRows.Add([pscustomobject]@{
      Date = $sd; Seq = $soldRows.Count; Html = $cardHtml
    })
    $soldCount++
  }
}

# ---------- photos ----------
# Everything the album loop decided needs re-encoding, in one pass. Manifests
# are written only once this returns: if it throws, every album's manifest is
# left as it was and the next build redoes exactly this work.
if ($ResizeJobs.Count -gt 0) {
  Write-Host "Processing $($ResizeJobs.Count) photo(s) on $MaxWorkers worker(s)..."
}
Invoke-ResizeBatch $ResizeJobs
foreach ($m in $PendingManifests) { Write-Utf8 $m.Path $m.Json }

# ---------- index pages, landing, sitemap, data copy ----------
function CountLabel([int]$n) {
  if ($n -eq 1) { return '1 record' }
  return "$n records"
}
function Render-Index([string]$title, [string]$lede, [string]$desc,
    [string]$canonical, [string]$current, [string]$cardsHtml, [string]$outDir,
    [string]$eyebrow = 'A documented collection', [int]$total = 0,
    [string]$controlMode = 'none') {
  # $current is 'archive', 'available' or 'sold' - the section this index is.
  # Build-Nav marks it aria-current and, inside Available/Sold, shows the Sold
  # sublink (a sub-item under Available, per .nav-sec). The nav is per-tenant.
  # $controlMode picks the streaming controls under the search box:
  #   'library' - the Tiled/List toggle + the Order-by selects, on the collection
  #               library (Personal Archive / a client's), which has no
  #               curated order to protect.
  #   'order'   - the Order-by selects alone, on Available and Sold: no view
  #               toggle, and an "As listed" option keeps the server-side
  #               order (curated / newest sale first) one click away.
  #   'none'    - nothing.
  $h = $tplIndex.Replace('{{PAGE_TITLE}}', $title).Replace('{{LEDE}}', $lede)
  $h = $h.Replace('{{META_DESC}}', $desc).Replace('{{CANONICAL}}', $canonical)
  $h = $h.Replace('{{NAV}}', (Build-Nav $current $RootIndex ''))
  $h = $h.Replace('{{CARDS}}', $cardsHtml).Replace('{{ROOT}}', $RootIndex)
  $h = $h.Replace('{{EYEBROW}}', (HtmlEnc $eyebrow))
  $h = $h.Replace('{{TOTAL}}', "$total").Replace('{{COUNT}}', "$total of $total")
  $controls = ''
  if ($controlMode -ne 'none') {
    $nl = "`n"
    # The five sort keys, in the order they are offered. Each value is the
    # data-* attribute site.js reads off the card, so "Album" must be `title`:
    # a value with no matching attribute reads as empty on every card and the
    # sort silently falls through to its artist/title tiebreak.
    $sortOpts = @(
      @('artist', 'Artist'), @('title', 'Album'), @('genre', 'Genre'),
      @('label', 'Label'), @('year', 'Year'))
    # Every index opens grouped by main genre (the dividers, site.js) and
    # ordered Artist, then Year within each (owner, 2026-09-22): each select
    # carries its default as `selected`, and site.js applies whatever the two
    # hold on load. A third "then by" select (Genre) shipped the same morning
    # and was taken out once the genre dividers made it redundant.
    $optsFor = {
      param([string]$sel)
      ($sortOpts | ForEach-Object {
        $s = if ($_[0] -eq $sel) { ' selected' } else { '' }
        '          <option value="' + $_[0] + '"' + $s + '>' + $_[1] + '</option>' }) -join $nl
    }
    # Available and Sold keep their published order (curated / newest sale
    # first) as an "As listed" option, so the reader can still get it back.
    $first = ''
    if ($controlMode -eq 'order') {
      $first = '          <option value="default">As listed</option>' + $nl
    }
    $view = ''
    if ($controlMode -eq 'library') {
      $view =
        '      <div class="viewbar" role="group" aria-label="View">' + $nl +
        '        <button type="button" data-view="tiled" aria-pressed="true">Tiled</button>' + $nl +
        '        <button type="button" data-view="list" aria-pressed="false">List</button>' + $nl +
        '      </div>' + $nl
    }
    # Two selects: the second is subordinate to the first and only breaks its
    # ties; it can be set to "Nothing".
    $controls =
      '    <div class="viewrow">' + $nl +
      $view +
      '      <label class="orderby"><span class="orderby-label">Order by</span>' + $nl +
      '        <select id="orderby">' + $nl +
      $first + (& $optsFor 'artist') + $nl +
      '        </select>' + $nl +
      '      </label>' + $nl +
      '      <label class="orderby"><span class="orderby-label">then by</span>' + $nl +
      '        <select id="orderby2">' + $nl +
      '          <option value="">Nothing</option>' + $nl +
      (& $optsFor 'year') + $nl +
      '        </select>' + $nl +
      '      </label>' + $nl +
      '    </div>'
  }
  $h = $h.Replace('{{CONTROLS}}', $controls)
  $h = $h.Replace('{{GENERATED}}', $genDate).Replace('{{YEAR}}', "$year")
  $h = $h.Replace('{{MAIL_U}}', $MailUser).Replace('{{MAIL_D}}', $MailDomain)
  $h = $h.Replace('{{VCSS}}', $vCss).Replace('{{VJS}}', $vJs)
  if (-not (Test-Path $outDir)) { New-Item -ItemType Directory $outDir | Out-Null }
  Write-Utf8 (Join-Path $outDir 'index.html') $h
}

# Personal Archive is ordered by genre, then artist (a leading "The" is
# ignored for the artist sort). Ties fall back to export order. Records with
# no genre yet sort to the top as an empty key.
$cardsCollection = New-Object System.Text.StringBuilder
foreach ($r in ($collectionRows |
    Sort-Object @{ Expression = 'Genre' },
                @{ Expression = 'Artist' },
                @{ Expression = 'Seq' })) {
  [void]$cardsCollection.AppendLine('    ' + $r.Html)
}

if ($private) {
  # Private client: one index titled with their collection name; no
  # public/for-sale framing, no Available/Sold split.
  Render-Index ([string]$tenantCfg.name) `
    ('Your collection, fully documented ' + $dash + ' every pressing photographed, the ' +
      'matrix transcribed by hand, and the exact pressing identified.') `
    'A private, documented vinyl collection.' `
    "$tenantBase/albums/" 'archive' $cardsCollection.ToString() $Albums `
    'Documented collection' $collectionCount 'library'
} else {
  Render-Index 'Personal Archive' `
    ("Albums added constantly as I transition my collection into the Archive system. " +
      "It's public to demonstrate the detail that it delivers in a real live collection " +
      "minus the valuation research which remains private.") `
    'A documented personal vinyl collection: original pressings photographed, transcribed, and researched.' `
    "$tenantBase/albums/" 'archive' $cardsCollection.ToString() $Albums `
    'A documented collection' $collectionCount 'library'
}

if (-not $private) {
Render-Index 'Available from Archive' `
  ("These are some albums I'm clearing out from my collection. They are currently listed for sale, " +
    "each photographed against a full checklist $dash covers, labels, dead-wax close-ups $dash the " +
    "matrix / runout transcribed by hand and the exact pressing identified against label " +
    "discographies and variant records. " +
    "Each card opens the full documentation; the live listings are on Discogs and eBay.") `
  'Documented vinyl records currently listed for sale on Discogs and eBay, with full pressing documentation.' `
  "$tenantBase/available/" 'available' $cardsAvailable.ToString() $AvailableDir `
  'Available from the archive' $availableCount 'order'

# Newest sale first. Date Sold arrives as ISO text from the sheet, so sorting
# the string sorts the date; anything else was normalised to blank above and
# keeps export order at the end - records sold before the column existed have
# no date to sort on, and guessing one would be a lie in a documented archive.
$cardsSold = New-Object System.Text.StringBuilder
$soldUndated = 0
foreach ($r in ($soldRows |
    Sort-Object @{ Expression = 'Date'; Descending = $true },
                @{ Expression = 'Seq'; Descending = $false })) {
  if ($r.Date -eq '') { $soldUndated++ }
  [void]$cardsSold.AppendLine('    ' + $r.Html)
}

# Sold sits under Available in the nav: the same records, one step further on.
# No prices, no listing links, no sold dates - just the documentation of a
# record this archive researched and passed on.
Render-Index 'Sold from Archive' `
  ((CountLabel $soldCount) + " that have found new homes $mid the record has gone, its documentation stays here.") `
  'Vinyl records previously sold from the archive, with their full pressing documentation kept online.' `
  "$tenantBase/sold/" 'sold' $cardsSold.ToString() $SoldDir `
  'Sold from the archive' $soldCount 'order'
}  # end: Available + Sold indexes (public/owner only)

# ---------- owner-only global pages ----------
# The landing, About, 404, the root sitemap and the root collection.json copy
# ARE the owner site at the domain root. A client tenant renders only its own
# album + section pages under its prefix and must never write these.
if ($tenantCfg.slug -eq 'owner') {
# The landing leads with the pitch and hands off to the story; the record
# counts live on the section pages the nav points to, not on buttons here.
$land = $tplLanding.Replace('{{CANONICAL}}', "$base/")
$land = $land.Replace('{{GENERATED}}', $genDate).Replace('{{YEAR}}', "$year")
$land = $land.Replace('{{MAIL_U}}', $MailUser).Replace('{{MAIL_D}}', $MailDomain)
$land = $land.Replace('{{IMG}}', $assetBase)
$land = $land.Replace('{{VCSS}}', $vCss).Replace('{{VJS}}', $vJs)
Write-Utf8 (Join-Path $Site 'index.html') $land

# About / the story behind the archive: a single static page at /about/,
# generated like everything else so its stylesheet hash stays in step. {{ROOT}}
# is ../ because it sits one level down, same as the album and section pages.
$about = $tplAbout.Replace('{{CANONICAL}}', "$base/about/")
$about = $about.Replace('{{GENERATED}}', $genDate).Replace('{{YEAR}}', "$year")
$about = $about.Replace('{{MAIL_U}}', $MailUser).Replace('{{MAIL_D}}', $MailDomain)
$about = $about.Replace('{{VCSS}}', $vCss).Replace('{{VJS}}', $vJs)
$about = $about.Replace('{{ROOT}}', $RootIndex)
$aboutDir = Join-Path $Site 'about'
if (-not (Test-Path $aboutDir)) { New-Item -ItemType Directory $aboutDir | Out-Null }
Write-Utf8 (Join-Path $aboutDir 'index.html') $about

# Client Collection Service (/client-collection/) and the Catalogue Books
# showcase (/catalogue/). Both are owner-only marketing pages, rendered like
# About: {{ROOT}} is ../ (one level down), {{NAV}} marks the service page
# current. The service page embeds the live /albums/ and /catalogue/ as its
# previews, so all three publish together.
$cc = $tplClientCollection.Replace('{{CANONICAL}}', "$base/client-collection/")
$cc = $cc.Replace('{{NAV}}', (Build-Nav 'client' $RootIndex ''))
$cc = $cc.Replace('{{GENERATED}}', $genDate).Replace('{{YEAR}}', "$year")
$cc = $cc.Replace('{{MAIL_U}}', $MailUser).Replace('{{MAIL_D}}', $MailDomain)
$cc = $cc.Replace('{{VCSS}}', $vCss).Replace('{{VJS}}', $vJs)
$cc = $cc.Replace('{{IMG}}', $assetBase)
$cc = $cc.Replace('{{ROOT}}', $RootIndex)
$ccDir = Join-Path $Site 'client-collection'
if (-not (Test-Path $ccDir)) { New-Item -ItemType Directory $ccDir | Out-Null }
Write-Utf8 (Join-Path $ccDir 'index.html') $cc

$cat = $tplCatalogue.Replace('{{CANONICAL}}', "$base/catalogue/")
$cat = $cat.Replace('{{NAV}}', (Build-Nav '' $RootIndex ''))
$cat = $cat.Replace('{{GENERATED}}', $genDate).Replace('{{YEAR}}', "$year")
$cat = $cat.Replace('{{MAIL_U}}', $MailUser).Replace('{{MAIL_D}}', $MailDomain)
$cat = $cat.Replace('{{VCSS}}', $vCss).Replace('{{VJS}}', $vJs)
$cat = $cat.Replace('{{ROOT}}', $RootIndex)
$catDir = Join-Path $Site 'catalogue'
if (-not (Test-Path $catDir)) { New-Item -ItemType Directory $catDir | Out-Null }
Write-Utf8 (Join-Path $catDir 'index.html') $cat

# 404: generated like everything else, so its stylesheet carries the same
# content hash and a returning visitor cannot render it against a stale one.
# It was hand-maintained until then, which is why it was the last page still
# linking an unversioned asset.
#
# Its paths are ABSOLUTE, unlike every other template. GitHub Pages serves
# this one file for a missing URL at ANY depth - /nope and /albums/nope/ both
# get it - so there is no single {{ROOT}} that could be right for both.
$nf = $tplNotFound.Replace('{{VCSS}}', $vCss).Replace('{{VJS}}', $vJs)
$nf = $nf.Replace('{{YEAR}}', "$year")
Write-Utf8 (Join-Path $Site '404.html') $nf

# The PUBLIC copy at the site root leaves out the three fields that name the collector's own Drive folders (the
# owner's ruling of 2026-11-08, "Strip all three"): albumId, folderId and folderName. It used to be a straight copy
# of the export. The build itself reads the full export from the Drive mount, and nothing on the site reads these
# three from the public copy. Write-PublicCollection is the one writer; -CheckOnly never reaches it.
Write-PublicCollection $DataFile (Join-Path $Site 'collection.json')
}

# ---------- private client: self-contained assets + root page ----------
# A private client site is served entirely from the private bucket via the
# Worker, so it must carry its OWN copy of /assets and a root page (public/owner
# tenants use the repo's committed /assets and root index.html). The stylesheet
# hash (VCSS/VJS) in the pages is computed from these same files, so the copy
# matches.
if ($private) {
  $assetsDst = Join-Path $OutRoot 'assets'
  if (Test-Path $assetsDst) { Remove-Item $assetsDst -Recurse -Force }
  Copy-Item (Join-Path $Site 'assets') $assetsDst -Recurse -Force
  Copy-Item (Join-Path $Site 'favicon.svg') (Join-Path $OutRoot 'favicon.svg') -Force
  # Root of the subdomain -> the collection index.
  Write-Utf8 (Join-Path $OutRoot 'index.html') (
    '<!doctype html><html lang="en"><head><meta charset="utf-8">' +
    '<meta name="robots" content="noindex">' +
    '<meta http-equiv="refresh" content="0; url=albums/">' +
    '<title>' + (HtmlEnc ([string]$tenantCfg.name)) + '</title></head>' +
    '<body><a href="albums/">Enter your collection</a></body></html>')
}

# ---------- sitemap: per-tenant .urls.txt, assembled globally (B4) ----------
# Each PUBLIC (indexed) tenant records its indexed page URLs, with lastmod, in
# its own .urls.txt under its prefix; the global sitemap.xml is then rebuilt
# from EVERY tenant's file, so building one tenant never drops another's
# entries. Private tenants (indexed:false) contribute nothing - clients are
# served behind auth (Phase P) and must never appear in a public sitemap.
# Noindexed albums are left out: a sitemap entry asks a crawler to index the
# very page whose meta tag tells it not to. .urls.txt is gitignored.
$tenantRoot = if ($urlPrefix -ne '') { Join-Path $OutRoot ($urlPrefix -replace '/', '\') } else { $OutRoot }
$urlsFile = Join-Path $tenantRoot '.urls.txt'
if ($tenantCfg.indexed -eq $false) {
  if (Test-Path $urlsFile) { Remove-Item $urlsFile -Force }
} else {
  $secUrls = @("$tenantBase/")
  if ($tenantCfg.slug -eq 'owner') {
    $secUrls += @("$tenantBase/about/", "$tenantBase/albums/", "$tenantBase/available/", "$tenantBase/sold/",
      "$tenantBase/client-collection/", "$tenantBase/catalogue/")
  } else {
    foreach ($ix in @($tenantCfg.indexes)) { $secUrls += "$tenantBase/$(([string]$ix.path).Trim('/'))/" }
  }
  $albUrls = @($json.albums | Where-Object { -not (Test-Noindex $_) } |
    ForEach-Object { "$tenantBase/albums/$($_.slug)/" })
  $lines = @($secUrls + $albUrls | ForEach-Object { "$_`t$genDate" })
  Write-Utf8 $urlsFile (($lines -join "`n") + "`n")

  # Rebuild the global sitemap from every tenant's .urls.txt (owner's sorts
  # first, so its URLs keep their historical order).
  $sm = New-Object System.Text.StringBuilder
  [void]$sm.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
  [void]$sm.AppendLine('<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">')
  foreach ($f in (Get-ChildItem -Path $Site -Recurse -Filter '.urls.txt' -Force | Sort-Object FullName)) {
    foreach ($ln in [IO.File]::ReadAllLines($f.FullName)) {
      if ($ln.Trim() -eq '') { continue }
      $parts = $ln -split "`t", 2
      [void]$sm.AppendLine("  <url><loc>$($parts[0])</loc><lastmod>$($parts[1])</lastmod></url>")
    }
  }
  [void]$sm.AppendLine('</urlset>')
  Write-Utf8 (Join-Path $Site 'sitemap.xml') $sm.ToString()
}

# ---------- prune removed albums ----------
# Scoped to THIS tenant's album dir ($Albums is per-tenant now), so a client
# build can never stage the owner's albums into _removed\ - the landmine in
# vinyl-site-multitenancy-design.md sec 1 #3. The empty-export guard above is
# the other half: a failed/partial export never reaches this prune at all.
$stale = @(Get-ChildItem $Albums -Directory | Where-Object { -not $slugSet.ContainsKey($_.Name) })
# A handful of removals is routine; a large share of the archive disappearing
# in one build usually means the export was partial. Nothing is deleted (it is
# staged in _removed\), but say so loudly before the push.
if ($stale.Count -gt 3 -and $stale.Count -gt ($slugSet.Count / 4)) {
  Write-Host ("WARNING: this build removes $($stale.Count) album page(s) but keeps only " +
    "$($slugSet.Count) - is the export complete?") -ForegroundColor Red
  $stale | ForEach-Object { Write-Host "         $($_.Name)" -ForegroundColor Red }
}
$stale | ForEach-Object {
    $hold = Join-Path $OutRoot ('_removed\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    if (-not (Test-Path $hold)) { New-Item -ItemType Directory $hold -Force | Out-Null }
    Move-Item $_.FullName (Join-Path $hold $_.Name)
    $warnings.Add("Removed album staged in _removed\: $($_.Name) (no longer in the export)")
  }

# ---------- the public build stamp ----------
# build.json at the site's root (OI-275): the export this build published and its album count, so the sheet's daily
# audit can tell a publish that went live from one that did not by the export's own stamp, not the page's day. No
# method words (rule 24): a time, a count and a time.
Write-Utf8 (Join-Path $OutRoot 'build.json') ((ConvertTo-Json ([ordered]@{
  generated = [string]$json.generated; albums = [int]$built; built = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') })) + "`n")

# ---------- persist the folder scan cache, release the workers ----------
# Only folders visited by this build are carried forward, so albums that leave
# the export drop out of the cache on their own.
Write-Utf8 $ScanCacheFile (ConvertTo-Json $ScanCacheNew -Depth 6 -Compress)

# ---------- report ----------
Write-Host ''
Write-Host "Built $built album page(s); photos: $photosDone converted, $photosSkipped unchanged." -ForegroundColor Green
Write-Host ("Source folders: $scanHits from cache, $scanMisses scanned " +
  "$mid photo workers: $MaxWorkers $mid elapsed $([int]$Elapsed.Elapsed.TotalSeconds)s") -ForegroundColor DarkGray
Write-Host ("Indexes: $collectionCount in the collection $mid $availableCount available " +
  "$mid $soldCount sold") -ForegroundColor DarkGray
if ($soldUndated -gt 0) {
  Write-Host ("$soldUndated sold record(s) have no Date Sold and sit at the end of /sold/ " +
    "in export order. Type a yyyy-mm-dd date in the Sold tab's Date Sold column to place " +
    "them.") -ForegroundColor Cyan
}
if ($unlistedCount -gt 0) {
  Write-Host "$unlistedCount album page(s) are unlisted: reachable by URL, absent from every index, the sitemap and search." -ForegroundColor Cyan
}
if ($withdrawnCount -gt 0) {
  Write-Host "$withdrawnCount album page(s) WITHDRAWN: replaced by a notice, $photosPurged photo folder(s) deleted. The URL still resolves." -ForegroundColor Magenta
  Write-Host "  Note: deleting the photos here does not remove them from this repository's git history." -ForegroundColor DarkGray
}
foreach ($w in $warnings) { Write-Host "WARNING: $w" -ForegroundColor Yellow }
Write-Host "Preview locally: powershell -ExecutionPolicy Bypass -File serve.ps1  ->  http://localhost:8322/"

if ($Push) {
  # Photos live in R2, not the repo. Push the current image tree to the bucket
  # BEFORE the git commit, so the pages we publish never reference a photo that
  # is not yet in the bucket. Only *.jpg is synced (manifests stay local); sync
  # also deletes bucket photos whose source album is gone, mirroring a prune.
  $rclone = (Get-Command rclone -ErrorAction SilentlyContinue).Source
  if (-not $rclone) {
    $rclone = (Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Recurse -Filter rclone.exe -ErrorAction SilentlyContinue |
      Select-Object -First 1).FullName
  }
  if (-not $rclone) {
    throw 'rclone not found - install it (winget install Rclone.Rclone) so photos can sync to R2 before publishing.'
  }

  if ($private) {
    # Private client: sync the whole self-contained tree (pages + images +
    # assets) to the private bucket under the client's prefix. NOTHING goes to
    # the public repo. Build metadata (manifests, caches) is excluded.
    $target = 'r2:' + $ClientBucket + '/' + [string]$tenantCfg.slug
    Write-Host "Syncing private client tree to $target ..." -ForegroundColor DarkGray
    & $rclone sync $OutRoot $target --exclude '.foldercache.json' --exclude '**/manifest.json' `
      --exclude '.urls.txt' --exclude '_removed/**' --s3-no-check-bucket --transfers 16 --checkers 16 --stats-one-line
    if ($LASTEXITCODE -ne 0) {
      throw ("rclone sync to $target failed (exit $LASTEXITCODE) - the r2 remote's token must have " +
        "access to the '$ClientBucket' bucket.")
    }
    Write-Host "Published private client '$($tenantCfg.slug)'. Ensure a Cloudflare Access policy allows their email on $($tenantCfg.slug).vinylcurator.net." -ForegroundColor Green
    Exit-BuildLock
    return
  }

  # Owner / public tenant: photos to the public image bucket, then git.
  Write-Host "Syncing photos to $R2Remote ..." -ForegroundColor DarkGray
  & $rclone sync $Albums $R2Remote --include '**/*.jpg' --s3-no-check-bucket --transfers 16 --checkers 16 --stats-one-line
  if ($LASTEXITCODE -ne 0) {
    throw "rclone sync to R2 failed (exit $LASTEXITCODE) - NOT committing, so the published pages never point at photos missing from the bucket."
  }

  Push-Location $Site
  try {
    git add -A
    git commit -m "publish $genDate ($built albums)"
    git push
  } finally { Pop-Location }
}
Exit-BuildLock
