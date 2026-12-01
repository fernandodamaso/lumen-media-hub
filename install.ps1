#Requires -Version 7.0
<#
.SYNOPSIS
  First-time installer for the Media Manager monorepo.
.EXAMPLE
  .\install.ps1 -Mode both
  .\install.ps1 -Mode stack -Gpu -Force
  .\install.ps1 -Mode redeploy-dashboard
  .\install.ps1 -Mode up -Dev -Profile subtitles,requests
  .\install.ps1 -Mode stack -StorageMode separate
#>
[CmdletBinding()]
param(
  [ValidateSet('stack', 'frontend-dev', 'both', 'redeploy-dashboard', 'up', 'connect-trakt')]
  [string]$Mode = 'both',
  [ValidateSet('', 'shared', 'separate')]
  [string]$StorageMode = '',
  [switch]$Force,
  [switch]$Gpu,
  [switch]$Dev,
  [string[]]$Profile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = $PSScriptRoot
$DashboardApp = Join-Path $RepoRoot 'dashboard-app'
$EnvFile = Join-Path $RepoRoot '.env'
$ComposeFile = Join-Path $RepoRoot 'docker-compose.yml'
$ComposeSeparateFile = Join-Path $RepoRoot 'docker-compose.separate.yml'
$ComposeGpuFile = Join-Path $RepoRoot 'docker-compose.gpu.yml'
$Interactive = -not [Console]::IsInputRedirected
$script:NpmCiComplete = $false

function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }

function Assert-ExitCode([string]$Step) {
  if ($LASTEXITCODE -ne 0) { throw "$Step failed (exit $LASTEXITCODE)." }
}

function Assert-Command([string]$Name, [string]$InstallHint) {
  if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
    throw "'$Name' not found. $InstallHint"
  }
}

function Get-ComposePullServices {
  $composeArgs = @('--env-file', $EnvFile)
  $composeArgs += @(Get-ComposeFileArgs)
  $composeArgs += @('config', '--format', 'json')
  $configJson = docker compose @composeArgs
  Assert-ExitCode 'docker compose config'
  $config = $configJson | ConvertFrom-Json
  $services = @(
    $config.services.PSObject.Properties |
      Where-Object { $_.Value.PSObject.Properties.Name -notcontains 'build' } |
      Select-Object -ExpandProperty Name
  )
  if (-not $services) { throw 'Compose config contains no enabled non-build services to pull.' }
  return $services
}

function Assert-Node {
  Assert-Command 'node' 'Install Node.js from https://nodejs.org/'
  Assert-Command 'npm' 'Install Node.js from https://nodejs.org/'
  Write-Host "node $(node --version), npm $(npm --version)"
}

function Assert-Docker {
  Assert-Command 'docker' 'Install and start Docker Desktop from https://www.docker.com/products/docker-desktop/'
  docker version --format '{{.Server.Version}}' | Out-Null
  Assert-ExitCode 'Docker daemon check'
  docker compose version | Out-Null
  Assert-ExitCode 'Docker Compose check'
  $composeVer = (docker compose version --short).Trim()
  if (-not $composeVer) { throw 'Could not read Docker Compose version.' }
  $parts = $composeVer.Split('.')
  $major = [int]$parts[0]
  $minor = if ($parts.Length -gt 1) { [int]$parts[1] } else { 0 }
  $patch = if ($parts.Length -gt 2) { [int]($parts[2] -replace '\D.*$', '') } else { 0 }
  # docker-compose.dev.yml uses Compose reset/override tags (Compose 2.24.4+)
  if ($major -lt 2 -or ($major -eq 2 -and ($minor -lt 24 -or ($minor -eq 24 -and $patch -lt 4)))) {
    throw "Docker Compose $composeVer is too old; need 2.24.4+ for docker-compose.dev.yml (Compose reset/override tags)."
  }
}

function Assert-AngularNodeEngine {
  Push-Location $DashboardApp
  try {
    node -e @"
const semver = require('semver');
const pkg = require('@angular/cli/package.json');
const version = process.version.replace(/^v/, '');
if (!semver.satisfies(version, pkg.engines.node)) {
  console.error('Node ' + process.version + ' does not satisfy Angular CLI requirement: ' + pkg.engines.node);
  process.exit(1);
}
"@
    Assert-ExitCode 'Angular CLI Node engine check'
  } finally { Pop-Location }
}

function Format-DotEnvValue([string]$Value) {
  $escaped = $Value.Replace('\', '\\').Replace('"', '\"')
  return "`"$escaped`""
}

function Read-Value([string]$Prompt, [string]$Default, [string]$EnvVar) {
  $fromEnv = [Environment]::GetEnvironmentVariable($EnvVar)
  if ($fromEnv) { return $fromEnv }
  if ($Interactive) {
    $answer = Read-Host "$Prompt [$Default]"
    if ($answer) { return $answer }
  }
  return $Default
}

function Get-EnvMap([string[]]$Lines) {
  $map = @{}
  foreach ($line in $Lines) {
    if ($line -match '^([A-Z_]+)=(.*)$') {
      $map[$Matches[1]] = $Matches[2]
    }
  }
  return $map
}

function Unquote-DotEnvValue([string]$Value) {
  if ($Value -match '^"(.*)"$') { return $Matches[1].Replace('\"', '"').Replace('\\', '\') }
  if ($Value -match "^'(.*)'$") { return $Matches[1].Replace("''", "'") }
  return $Value
}

function Test-NonEmptyEnvValue([hashtable]$Map, [string]$Name) {
  if (-not $Map.ContainsKey($Name)) { return $false }
  $value = Unquote-DotEnvValue ([string]$Map[$Name])
  return -not [string]::IsNullOrWhiteSpace($value)
}

function Get-StorageMode([hashtable]$Map) {
  if ($StorageMode) { return $StorageMode }
  if ($Map.ContainsKey('STORAGE_MODE')) {
    $configured = (Unquote-DotEnvValue ([string]$Map['STORAGE_MODE'])).Trim().ToLowerInvariant()
    if ($configured) { return $configured }
  }
  return 'shared'
}

function Get-ComposeFileArgs {
  $map = Get-EnvMap ([string[]](Get-Content $EnvFile))
  $fileArgs = @('-f', $ComposeFile)
  if ((Get-StorageMode $map) -eq 'separate') { $fileArgs += @('-f', $ComposeSeparateFile) }
  return $fileArgs
}

function Assert-SharedStorageLayout {
  $lines = [string[]](Get-Content $EnvFile)
  $map = Get-EnvMap $lines
  if (-not (Test-NonEmptyEnvValue $map 'ROOT_PATH') -or -not (Test-NonEmptyEnvValue $map 'DOWNLOADS_PATH')) {
    throw 'ROOT_PATH and DOWNLOADS_PATH must be configured before Compose starts.'
  }
  $rootPath = [System.IO.Path]::GetFullPath((Unquote-DotEnvValue ([string]$map['ROOT_PATH'])))
  $downloadsPath = [System.IO.Path]::GetFullPath((Unquote-DotEnvValue ([string]$map['DOWNLOADS_PATH'])))
  $storageMode = Get-StorageMode $map
  if ($storageMode -notin @('shared', 'separate')) {
    throw "STORAGE_MODE must be 'shared' or 'separate'."
  }
  if ($storageMode -eq 'separate') {
    if ([string]::Equals(
        $rootPath.TrimEnd([char[]]@('\', '/')),
        $downloadsPath.TrimEnd([char[]]@('\', '/')),
        [System.StringComparison]::OrdinalIgnoreCase)) {
      throw 'Separate storage requires distinct ROOT_PATH and DOWNLOADS_PATH targets.'
    }
    return
  }
  $expected = [System.IO.Path]::GetFullPath((Join-Path $rootPath 'downloads'))
  $normalizedDownloads = $downloadsPath.TrimEnd([char[]]@('\', '/'))
  $normalizedExpected = $expected.TrimEnd([char[]]@('\', '/'))
  if (-not [string]::Equals($normalizedDownloads, $normalizedExpected, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Legacy separate download storage is not supported by the shared /data mount. Migrate DOWNLOADS_PATH to '$expected' before starting Compose. Existing files and persisted qBittorrent paths require an explicit migration."
  }
  $rootVolume = [System.IO.Path]::GetPathRoot($rootPath)
  $downloadsVolume = [System.IO.Path]::GetPathRoot($downloadsPath)
  if (-not [string]::Equals($rootVolume, $downloadsVolume, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "ROOT_PATH and DOWNLOADS_PATH are on different Windows volumes; hardlinks are unavailable."
  }
}

# Compose binds storage with create_host_path disabled so an unmounted disk is
# never silently replaced by an empty directory; first-time setup creates the
# layout explicitly instead.
function Initialize-StorageDirectories([hashtable]$Map) {
  if (-not (Test-NonEmptyEnvValue $Map 'ROOT_PATH') -or -not (Test-NonEmptyEnvValue $Map 'DOWNLOADS_PATH')) {
    throw 'ROOT_PATH and DOWNLOADS_PATH must be configured before Compose starts.'
  }
  $rootPath = Unquote-DotEnvValue ([string]$Map['ROOT_PATH'])
  $downloadsPath = Unquote-DotEnvValue ([string]$Map['DOWNLOADS_PATH'])
  foreach ($directory in @(
      $rootPath,
      (Join-Path $rootPath 'media'),
      (Join-Path $rootPath 'media/movies'),
      (Join-Path $rootPath 'media/tv'),
      $downloadsPath
    )) {
    New-Item -ItemType Directory -Force $directory | Out-Null
  }
}

function Merge-MissingEnvKeys {
  $lines = [System.Collections.Generic.List[string]]::new()
  $lines.AddRange([string[]](Get-Content $EnvFile))
  $map = Get-EnvMap $lines
  $changed = $false

  if ($StorageMode) {
    $replaced = $false
    for ($index = 0; $index -lt $lines.Count; $index++) {
      if ($lines[$index] -match '^STORAGE_MODE=') {
        $lines[$index] = "STORAGE_MODE=$StorageMode"
        $replaced = $true
        $changed = $true
        break
      }
    }
    if (-not $replaced) {
      $lines.Add("STORAGE_MODE=$StorageMode")
      $changed = $true
    }
  } elseif (-not $map.ContainsKey('STORAGE_MODE')) {
    $lines.Add('STORAGE_MODE=shared')
    $changed = $true
  }

  if (-not $map.ContainsKey('DOWNLOADS_PATH')) {
    $root = if ($map['ROOT_PATH']) { (Unquote-DotEnvValue $map['ROOT_PATH']) -replace '\\', '/' } else { $RepoRoot -replace '\\', '/' }
    $lines.Add("DOWNLOADS_PATH=$(Format-DotEnvValue "$root/downloads")")
    $changed = $true
  }
  if (-not $map.ContainsKey('QBT_PASSWORD') -and $map.ContainsKey('STACK_PASSWORD')) {
    $lines.Add("QBT_PASSWORD=$($map['STACK_PASSWORD'])")
    $changed = $true
  }

  # Older .env files predate the explicit Jellyfin binding.  Jellyfin was
  # published on all interfaces, while management UIs were already
  # loopback-only.  Preserve each prior exposure while making the variables
  # explicit before any Compose operation consumes the environment.
  $networkMigrationKeys = [System.Collections.Generic.List[string]]::new()
  $legacyJellyfinBind = $false
  $jellyfinBindConfigured = Test-NonEmptyEnvValue $map 'JELLYFIN_BIND_ADDRESS'
  $effectiveJellyfinBind = '0.0.0.0'
  if ($jellyfinBindConfigured) {
    $effectiveJellyfinBind = (Unquote-DotEnvValue ([string]$map['JELLYFIN_BIND_ADDRESS'])).Trim()
  } else {
    $lines.Add('JELLYFIN_BIND_ADDRESS=0.0.0.0')
    [void]$networkMigrationKeys.Add('JELLYFIN_BIND_ADDRESS')
    $legacyJellyfinBind = $true
    $changed = $true
  }
  $managementBindConfigured = Test-NonEmptyEnvValue $map 'MANAGEMENT_BIND_ADDRESS'
  $effectiveManagementBind = '127.0.0.1'
  if ($managementBindConfigured) {
    $effectiveManagementBind = (Unquote-DotEnvValue ([string]$map['MANAGEMENT_BIND_ADDRESS'])).Trim()
  } else {
    $lines.Add('MANAGEMENT_BIND_ADDRESS=127.0.0.1')
    [void]$networkMigrationKeys.Add('MANAGEMENT_BIND_ADDRESS')
    $changed = $true
  }
  if (-not (Test-NonEmptyEnvValue $map 'PUBLIC_HOST')) {
    # Do not guess a LAN address for deep links; the explicit public host can
    # be set later after adoption.  This value is non-secret and keeps the
    # legacy localhost links deterministic until then.
    $lines.Add('PUBLIC_HOST=127.0.0.1')
    [void]$networkMigrationKeys.Add('PUBLIC_HOST')
    $changed = $true
  }
  if (-not (Test-NonEmptyEnvValue $map 'JELLYFIN_REMOTE_ACCESS')) {
    $remoteAccess = if ($effectiveJellyfinBind -match '^(127\.|::1$)') { 'false' } else { 'true' }
    $lines.Add("JELLYFIN_REMOTE_ACCESS=$remoteAccess")
    [void]$networkMigrationKeys.Add('JELLYFIN_REMOTE_ACCESS')
    $changed = $true
  }

  if ($networkMigrationKeys.Count -gt 0) {
    $migratedKeys = $networkMigrationKeys -join ', '
    if ($legacyJellyfinBind) {
      Write-Warning "Adopted .env has missing or blank network settings ($migratedKeys). Preserving legacy Jellyfin LAN exposure; management UIs retain their existing bind $effectiveManagementBind. Review these values before sharing services."
      Write-Host 'Network migration decision: legacy Jellyfin all-interface exposure was preserved; existing management exposure was retained. Edit .env and choose local-only Jellyfin access if desired.' -ForegroundColor Yellow
    } else {
      Write-Warning "Adopted .env has missing or blank network settings ($migratedKeys). Management UIs retain their existing bind $effectiveManagementBind. Review these values before sharing services."
      Write-Host 'Network migration decision: missing network settings were made explicit without overwriting nonempty values.' -ForegroundColor Yellow
    }
  }

  if ($changed) {
    Set-Content -Path $EnvFile -Value $lines -Encoding utf8
    Write-Host 'Added missing compatibility/network keys to .env.'
  }
}

function Initialize-EnvFile {
  if ((Test-Path $EnvFile) -and -not $Force) {
    $existingMap = Get-EnvMap ([string[]](Get-Content $EnvFile))
    if ((Test-NonEmptyEnvValue $existingMap 'ROOT_PATH') -and (Test-NonEmptyEnvValue $existingMap 'DOWNLOADS_PATH')) {
      Assert-SharedStorageLayout
    }
    Merge-MissingEnvKeys
    Assert-SharedStorageLayout
    Write-Host ".env already exists (use -Force to recreate). Keeping it."
    return
  }
  $rootPath = (Read-Value 'Media root path' $RepoRoot 'ROOT_PATH') -replace '\\', '/'
  $selectedStorageMode = if ($StorageMode) { $StorageMode } else { Read-Value 'Storage mode' 'shared' 'STORAGE_MODE' }
  $downloadsPath = (Read-Value 'Downloads path' "$rootPath/downloads" 'DOWNLOADS_PATH') -replace '\\', '/'
  $password = Read-Value 'Stack password (qBittorrent WebUI)' 'changeme' 'STACK_PASSWORD'
  if ($password -eq 'changeme') {
    Write-Warning "Using default password 'changeme'. Change it in .env and the qBittorrent WebUI."
  }
  $values = @{
    'STORAGE_MODE'    = $selectedStorageMode
    'ROOT_PATH'       = $rootPath
    'DOWNLOADS_PATH'  = $downloadsPath
    'ACTIONS_TOKEN'   = [guid]::NewGuid().ToString('N')
    'STACK_PASSWORD'  = $password
    'QBT_PASSWORD'    = $password
  }
  $lines = Get-Content (Join-Path $RepoRoot '.env.example') | ForEach-Object {
    if ($_ -match '^([A-Z_]+)=' -and $values.ContainsKey($Matches[1])) {
      "$($Matches[1])=$(Format-DotEnvValue $values[$Matches[1]])"
    } else { $_ }
  }
  Set-Content -Path $EnvFile -Value $lines -Encoding utf8
  Assert-SharedStorageLayout
  Write-Host "Wrote $EnvFile (gitignored; never commit it)."
}

function Invoke-NpmCi {
  if ($script:NpmCiComplete) { return }
  Push-Location $DashboardApp
  try {
    npm ci
    Assert-ExitCode 'npm ci'
    $script:NpmCiComplete = $true
    Assert-AngularNodeEngine
  } finally { Pop-Location }
}

function Invoke-RedeployDashboard {
  Assert-Docker
  Initialize-EnvFile
  Write-Step 'Building dashboard with Compose and recreating container (http://127.0.0.1:3000)'
  $composeArgs = @('--env-file', $EnvFile)
  $composeArgs += @(Get-ComposeFileArgs)
  if ($Gpu) {
    $composeArgs += @('-f', $ComposeGpuFile)
  } else {
    $composeArgs += @('up', '-d', '--build', '--force-recreate', 'dashboard')
  }
  if ($Gpu) { $composeArgs += @('up', '-d', '--build', '--force-recreate', 'dashboard') }
  docker compose @composeArgs
  Assert-ExitCode 'docker compose up --build dashboard'
  Write-Host 'Dashboard redeployed. Hard-refresh the browser (Ctrl+Shift+R) if assets look cached.'
}

function Invoke-Stack {
  Assert-Docker
  Initialize-EnvFile
  Clear-StaleComposeContainers

  Initialize-StorageDirectories (Get-EnvMap ([string[]](Get-Content $EnvFile)))

  Write-Step 'Pulling service images'
  $composePullServices = Get-ComposePullServices
  $composeArgs = @('--env-file', $EnvFile)
  $composeArgs += @(Get-ComposeFileArgs)
  $composeArgs += @('pull') + $composePullServices
  docker compose @composeArgs
  Assert-ExitCode 'docker compose pull service images'

  Write-Step 'Building the dashboard and starting the stack'
  $composeArgs = @('--env-file', $EnvFile)
  $composeArgs += @(Get-ComposeFileArgs)
  if ($Gpu) {
    $composeArgs += @('-f', $ComposeGpuFile)
  }
  $composeArgs += @('up', '-d', '--build')
  docker compose @composeArgs
  Assert-ExitCode 'docker compose up --build'

  Write-Step 'Waiting for homepage-actions health'
  $healthy = $false
  foreach ($attempt in 1..12) {
    try {
      $response = Invoke-RestMethod -Uri 'http://127.0.0.1:8085/health' -TimeoutSec 5
      if ($response) { $healthy = $true; break }
    } catch { Start-Sleep -Seconds 5 }
  }
  if ($healthy) { Write-Host 'homepage-actions healthy on http://127.0.0.1:8085' }
  else { Write-Warning 'homepage-actions did not answer /health yet — check: docker compose logs homepage-actions' }

  Write-Host @"

Stack is up. Remaining manual steps (one-time):
  1. Optional profiles: subtitles enables Bazarr; requests enables Jellyseerr;
     ai enables the model-agnostic AI Picks worker.
     Enable them before opening those services, for example:
       .\install.ps1 -Mode up -Profile subtitles,requests
     Set BAZARR_ENABLED=true / JELLYSEERR_ENABLED=true only after their API keys are configured.
     For AI Picks, also set AI_ENABLED=true, AI_PROVIDER, AI_MODEL, and the selected
     provider credential before running .\install.ps1 -Mode up -Profile ai.
  2. Open each enabled service and copy its API key into .env:
       Jellyfin    http://localhost:8096   (Dashboard > API Keys)
       Radarr      http://127.0.0.1:7878   (Settings > General)
       Sonarr      http://127.0.0.1:8989   (Settings > General)
       Prowlarr    http://127.0.0.1:9696   (Settings > General)
       Bazarr      http://127.0.0.1:6767   (Settings > General)
       Jellyseerr  http://127.0.0.1:5055
  3. Set the selected BAZARR_ENABLED/JELLYSEERR_ENABLED flags to true in .env, then apply the keys and keep those profiles enabled:
       .\install.ps1 -Mode up -Profile subtitles,requests
     (omit profiles you did not enable)
  4. Dashboard:       http://127.0.0.1:3000
  qBittorrent WebUI:  http://127.0.0.1:8081 (admin; set WebUI password to match QBT_PASSWORD in .env on first login)
"@
}

function Get-ComposeContainerNames {
  $names = @()
  foreach ($line in (Get-Content $ComposeFile)) {
    if ($line -match '^\s*container_name:\s*(\S+)') { $names += $Matches[1] }
  }
  return $names
}

function Clear-StaleComposeContainers {
  if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot '.git'))) { return }
  $knownNames = @(Get-ComposeContainerNames)
  if (-not $knownNames) { return }
  $canonicalRoot = ($RepoRoot -replace '\\', '/').TrimEnd('/')
  $raw = docker ps -aq
  if (-not $raw) { return }
  $ids = $raw -split "`n" | Where-Object { $_.Trim() }
  foreach ($id in $ids) {
    $id = $id.Trim()
    if ($id -notmatch '^[0-9a-fA-F]{12,64}$') { continue }
    $name = (docker inspect $id --format '{{.Name}}').TrimStart('/')
    if ($knownNames -notcontains $name) { continue }
    $wd = docker inspect $id --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}'
    if (-not $wd -or $wd -eq '<no value>') { continue }
    $normalized = ($wd -replace '\\', '/').TrimEnd('/')
    if ($normalized -eq $canonicalRoot) { continue }
    if (Test-Path -LiteralPath (Join-Path $wd '.git')) { continue }
    Write-Host "  stale: $name (working dir $wd is no longer a live checkout) - removing" -ForegroundColor Yellow
    docker rm -f $id | Out-Null
  }
}

function Invoke-StackUp {
  Assert-Docker
  Initialize-EnvFile
  Write-Step 'Clearing stale compose containers (worktree-rot guard)'
  Clear-StaleComposeContainers
  Write-Step 'Starting stack'
  $composeArgs = @('--env-file', $EnvFile)
  $composeArgs += @(Get-ComposeFileArgs)
  if ($Gpu) { $composeArgs += '-f', $ComposeGpuFile }
  if ($Dev) { $composeArgs += '-f', (Join-Path $RepoRoot 'docker-compose.dev.yml') }
  foreach ($p in $Profile) { $composeArgs += '--profile', $p }
  $composeArgs += 'up', '-d'
  docker compose @composeArgs
  Assert-ExitCode 'docker compose up'
}

function Get-ConfiguredEnvValue([hashtable]$Map, [string]$Name) {
  $fromProcess = [Environment]::GetEnvironmentVariable($Name)
  if ($fromProcess) { return $fromProcess }
  if ($Map.ContainsKey($Name)) { return Unquote-DotEnvValue $Map[$Name] }
  return ''
}

function Get-TraktTokenStatePath([hashtable]$Map) {
  $tokenPath = Get-ConfiguredEnvValue $Map 'TRAKT_TOKEN_PATH'
  if (-not $tokenPath) { $tokenPath = '/state/trakt-token.json' }
  $tokenPath = [Environment]::ExpandEnvironmentVariables($tokenPath)

  $stateRoot = Get-ConfiguredEnvValue $Map 'TRAKT_STATE_PATH'
  if (-not $stateRoot) { $stateRoot = Join-Path $RepoRoot '.state\trakt' }
  $stateRoot = [Environment]::ExpandEnvironmentVariables($stateRoot)

  if ($tokenPath -match '^/state[/\\](.+)$') {
    $relative = ($Matches[1] -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    return Join-Path $stateRoot $relative
  }
  if ([System.IO.Path]::IsPathRooted($tokenPath)) {
    return $tokenPath
  }
  return Join-Path $stateRoot $tokenPath
}

function Invoke-TraktDiscoverWarmup {
  $base = 'http://127.0.0.1:8085'
  foreach ($type in @('movies', 'shows')) {
    try {
      $response = Invoke-WebRequest -UseBasicParsing -Uri "$base/discover/trakt?type=$type&refresh_watched=true" -TimeoutSec 120 -SkipHttpErrorCheck
      if ($response.StatusCode -ne 200) {
        Write-Host "Trakt $type warmup returned HTTP $($response.StatusCode). Open Discover to retry."
        return
      }
      if ($response.Content) {
        $body = $response.Content | ConvertFrom-Json
        if ($body.watched_exclusion.status -ne 'fresh') {
          Write-Host "Trakt $type warmup completed with watched_exclusion=$($body.watched_exclusion.status)."
        }
      }
    } catch {
      Write-Host 'Trakt warmup skipped: homepage-actions is not reachable on 127.0.0.1:8085.'
      return
    }
  }
  Write-Host 'Trakt watched cache warmed for movies and shows.'
}

function Invoke-TraktDeviceAuthorization {
  Assert-Command 'Invoke-WebRequest' 'PowerShell 7 is required.'
  if (-not (Test-Path -LiteralPath $EnvFile)) {
    Initialize-EnvFile
  }
  $envMap = Get-EnvMap ([string[]](Get-Content $EnvFile))
  $clientId = Get-ConfiguredEnvValue $envMap 'TRAKT_CLIENT_ID'
  # Optional: public/PKCE Trakt apps are issued a client ID only.
  $clientSecret = Get-ConfiguredEnvValue $envMap 'TRAKT_CLIENT_SECRET'
  if (-not $clientId) {
    throw 'Set TRAKT_CLIENT_ID in the local .env before connecting Trakt.'
  }

  $statePath = Get-TraktTokenStatePath $envMap
  $stateRoot = Split-Path -Parent $statePath
  New-Item -ItemType Directory -Force -Path $stateRoot | Out-Null

  # An existing state may be revoked even when its JSON shape is valid. Always
  # allow this explicit reconnect mode to obtain a replacement state. The old
  # file remains untouched until the complete flow succeeds.

  $device = Invoke-WebRequest -UseBasicParsing -Method Post -Uri 'https://auth.trakt.tv/oauth/device/code' `
    -ContentType 'application/json' -Body (@{ client_id = $clientId } | ConvertTo-Json -Compress) -SkipHttpErrorCheck
  if ($device.StatusCode -lt 200 -or $device.StatusCode -ge 300) {
    throw 'Trakt device authorization could not start. Try again later.'
  }
  try { $deviceBody = $device.Content | ConvertFrom-Json } catch { throw 'Trakt device authorization returned an invalid response.' }
  if (-not $deviceBody.device_code -or -not $deviceBody.user_code -or -not $deviceBody.verification_url) {
    throw 'Trakt device authorization returned an invalid response.'
  }
  Write-Host "Open $($deviceBody.verification_url)"
  Write-Host "Enter device code $($deviceBody.user_code)"

  $interval = if ($deviceBody.interval) { [int]$deviceBody.interval } else { 5 }
  $deadline = [DateTime]::UtcNow.AddSeconds([double]$deviceBody.expires_in)
  $tokenResponse = $null
  while ([DateTime]::UtcNow -lt $deadline) {
    Start-Sleep -Seconds $interval
    $pollRequest = @{ code = $deviceBody.device_code; client_id = $clientId }
    # Confidential apps still send the secret; public/PKCE apps omit it.
    if ($clientSecret) { $pollRequest['client_secret'] = $clientSecret }
    $poll = Invoke-WebRequest -UseBasicParsing -Method Post -Uri 'https://auth.trakt.tv/oauth/device/token' `
      -ContentType 'application/json' `
      -Body ($pollRequest | ConvertTo-Json -Compress) -SkipHttpErrorCheck
    $pollBody = $null
    if ($poll.Content) { try { $pollBody = $poll.Content | ConvertFrom-Json } catch { $pollBody = $null } }
    if ($poll.StatusCode -eq 200 -and $pollBody -and $pollBody.access_token -and $pollBody.refresh_token -and $pollBody.expires_in) {
      $tokenResponse = $pollBody
      break
    }
    if ($poll.StatusCode -eq 400) { continue }
    if ($poll.StatusCode -eq 429) { $interval += 5; continue }
    if ($poll.StatusCode -in @(404, 409, 410, 418)) {
      throw 'Trakt authorization was denied or expired. Run connect-trakt again.'
    }
    throw 'Trakt authorization failed. Run connect-trakt again.'
  }
  if (-not $tokenResponse) { throw 'Trakt authorization expired. Run connect-trakt again.' }

  $state = [ordered]@{
    schema_version = 1
    access_token = [string]$tokenResponse.access_token
    refresh_token = [string]$tokenResponse.refresh_token
    expires_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + [double]$tokenResponse.expires_in
    created_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  }
  $temporary = Join-Path $stateRoot ('.trakt-token-' + [guid]::NewGuid().ToString('N') + '.tmp')
  try {
    $state | ConvertTo-Json -Compress | Set-Content -LiteralPath $temporary -Encoding utf8 -NoNewline
    Move-Item -LiteralPath $temporary -Destination $statePath -Force
  } finally {
    if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
  }
  Write-Host 'Trakt authorization completed and local renewable state was saved.'
  Invoke-TraktDiscoverWarmup
}

function Invoke-FrontendDev {
  Assert-Node
  Invoke-NpmCi
  Write-Host @"

Frontend ready.
  Demo (host):  cd dashboard-app; npm start  -> http://localhost:4200/
  Live (Docker hot reload on :3000, from repo root; needs stack running + ACTIONS_TOKEN in .env; Compose 2.24.4+):
    docker compose -f docker-compose.yml -f docker-compose.dev.yml up -d --force-recreate dashboard
"@
}

Push-Location $RepoRoot
try {
  switch ($Mode) {
    'frontend-dev'       { Invoke-FrontendDev }
    'stack'              { Invoke-Stack }
    'both'               { Invoke-FrontendDev; Invoke-Stack }
    'redeploy-dashboard' { Invoke-RedeployDashboard }
    'up'                 { Invoke-StackUp }
    'connect-trakt'      { Invoke-TraktDeviceAuthorization }
  }
} finally {
  Pop-Location
}
