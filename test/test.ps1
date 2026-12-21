# Tests install.ps1 end to end in a throwaway folder. Windows only.
#
#   powershell -ExecutionPolicy Bypass -File test\test.ps1          Fake skill downloads, no network.
#   powershell -ExecutionPolicy Bypass -File test\test.ps1 real     Also downloads the GitHub CLI and a
#                                                                    real snapshot of BACALT_SKILLS_REPO.
#                                                                    Needs GH_TOKEN.
#
# On GitHub Actions (CI is set) it also registers and removes the real
# scheduled task, since the runner is a throwaway machine.
#
# Keep this file ASCII only: Windows PowerShell 5.1 reads files as ANSI.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$Installer = Join-Path $Root 'install.ps1'
$TempBase = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$Tmp = Join-Path $TempBase ('bacalt-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Tmp | Out-Null
$Tmp = (Get-Item -LiteralPath $Tmp).FullName

$UserHome = Join-Path $Tmp 'home'
$Archives = Join-Path $Tmp 'archives'
$env:BACALT_SKILLS_HOME = $UserHome
$env:BACALT_SKILLS_ARCHIVE_DIR = $Archives
$env:BACALT_INSTALLER_URL = ([uri]$Installer).AbsoluteUri
if (-not $env:CI) { $env:BACALT_SKILLS_NO_SCHEDULE = '1' }

$Base = Join-Path $UserHome '.bacalt'
$Skills = Join-Path $Base 'skills\skills'
$Self = Join-Path $Base 'install.ps1'
$Claude = Join-Path $UserHome '.claude\skills'
$Agents = Join-Path $UserHome '.agents\skills'
$TaskName = 'BacAlt skills update'
$script:Failed = $false

function Check([string]$Name, [scriptblock]$Test) {
  if (& $Test) {
    Write-Host "ok    $Name"
  } else {
    Write-Host "FAIL  $Name"
    $script:Failed = $true
  }
}

function Get-LinkTarget([string]$Path) {
  $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if (-not $item -or -not $item.LinkType) { return $null }
  $target = [string](@($item.Target)[0])
  if ($target.StartsWith('\??\')) { $target = $target.Substring(4) }
  return $target.TrimEnd('\')
}

function Test-PointsTo([string]$Link, [string]$Target) { return ((Get-LinkTarget $Link) -ieq $Target) }
function Test-Gone([string]$Path) { return -not (Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue) }
function Get-Sha { return (Get-Content -LiteralPath (Join-Path $Base 'skills\.bacalt-sha') -Raw).Trim() }

# Makes the fake GitHub serve commit $Sha holding the named skills.
function New-Archive([string]$Sha, [string[]]$Names) {
  Remove-Item -Recurse -Force -LiteralPath $Archives -ErrorAction SilentlyContinue
  $top = Join-Path $Archives "src\bacaltHQ-skills-$Sha"
  New-Item -ItemType Directory -Force -Path (Join-Path $top 'skills') | Out-Null
  foreach ($name in $Names) {
    $dir = Join-Path $top "skills\$name"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'SKILL.md') -Value "---`nname: $name`ndescription: Test skill $name.`n---`n`nBody."
  }
  Compress-Archive -Path $top -DestinationPath (Join-Path $Archives 'skills.zip') -Force
  Set-Content -LiteralPath (Join-Path $Archives 'sha') -Value $Sha
}

# Runs the installer the way the README's command does: text piped into iex.
function Invoke-Piped {
  $log = Join-Path $Tmp ('piped-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log')
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-Content -Raw -LiteralPath '$Installer' | Invoke-Expression" *> $log
  return (Get-Content -LiteralPath $log -Raw)
}

function Invoke-Saved([string]$Mode) {
  & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Self $Mode *> $null
}

try {
  # A staff member already has a skill called "taken".
  New-Item -ItemType Directory -Force -Path (Join-Path $Claude 'taken') | Out-Null
  Set-Content -LiteralPath (Join-Path $Claude 'taken\SKILL.md') -Value 'mine'
  New-Archive 'aaaa' @('alpha', 'taken')

  Write-Host '== setup through irm | iex'
  $out = Invoke-Piped
  Check 'setup downloads the skills' { Test-Path -LiteralPath (Join-Path $Skills 'alpha\SKILL.md') }
  Check 'setup records the commit' { (Get-Sha) -eq 'aaaa' }
  Check 'alpha is linked for Claude Code' { Test-PointsTo (Join-Path $Claude 'alpha') (Join-Path $Skills 'alpha') }
  Check 'alpha is linked for Codex' { Test-PointsTo (Join-Path $Agents 'alpha') (Join-Path $Skills 'alpha') }
  Check "the user's own taken skill stays" { (Get-Content -LiteralPath (Join-Path $Claude 'taken\SKILL.md')) -eq 'mine' }
  Check 'taken is linked where the name is free' { Test-PointsTo (Join-Path $Agents 'taken') (Join-Path $Skills 'taken') }
  Check 'the skill reads through the link' { (Get-Content -LiteralPath (Join-Path $Claude 'alpha\SKILL.md'))[1] -eq 'name: alpha' }
  Check 'setup saves the installer' { (Get-FileHash $Self).Hash -eq (Get-FileHash $Installer).Hash }
  Check 'setup says what it installed' { $out -match 'Installed skills: alpha' }
  Check 'setup reports no error' { $out -notmatch 'Setup stopped' }
  if ($env:CI) {
    Check 'setup registers the hourly task' { Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
  }

  Write-Host '== setup again'
  $out = Invoke-Piped
  Check 'running setup twice keeps the links' { ($out -notmatch 'Setup stopped') -and (Test-PointsTo (Join-Path $Claude 'alpha') (Join-Path $Skills 'alpha')) }

  Write-Host '== update'
  New-Archive 'bbbb' @('beta', 'taken')
  Invoke-Saved 'update'
  $log = Join-Path $Base 'update.log'
  Check 'update adds beta' { Test-PointsTo (Join-Path $Claude 'beta') (Join-Path $Skills 'beta') }
  Check 'update removes the alpha link' { Test-Gone (Join-Path $Claude 'alpha') }
  Check 'update removes the alpha link for Codex' { Test-Gone (Join-Path $Agents 'alpha') }
  Check 'update records the new commit' { (Get-Sha) -eq 'bbbb' }
  Check 'update logs with timestamps' { Select-String -LiteralPath $log -Pattern '^\d{4}-\d{2}-\d{2} .*Updated the skills to bbbb' -Quiet }
  Check 'update leaves no temporary folders' { -not (Get-ChildItem -LiteralPath $Base -Force -Filter '.download.*') }

  Write-Host '== installer update'
  $newInstaller = Join-Path $Tmp 'new-install.ps1'
  Copy-Item -LiteralPath $Installer -Destination $newInstaller
  Add-Content -LiteralPath $newInstaller -Value '# A newer installer.'
  $env:BACALT_INSTALLER_URL = ([uri]$newInstaller).AbsoluteUri
  Invoke-Saved 'update'
  Check 'update replaces the saved installer' { (Get-FileHash $Self).Hash -eq (Get-FileHash $newInstaller).Hash }
  Check 'update logs the installer update' { Select-String -LiteralPath $log -Pattern 'Updated the installer' -Quiet }
  $brokenInstaller = Join-Path $Tmp 'broken-install.ps1'
  Set-Content -LiteralPath $brokenInstaller -Value 'this is not { PowerShell'
  $env:BACALT_INSTALLER_URL = ([uri]$brokenInstaller).AbsoluteUri
  Invoke-Saved 'update'
  Check 'update ignores an installer with syntax errors' { (Get-FileHash $Self).Hash -eq (Get-FileHash $newInstaller).Hash }
  $env:BACALT_INSTALLER_URL = ([uri]$Installer).AbsoluteUri
  Copy-Item -LiteralPath $Installer -Destination $Self -Force

  Write-Host '== update without network'
  $env:BACALT_SKILLS_ARCHIVE_DIR = Join-Path $Tmp 'missing'
  Invoke-Saved 'update'
  $env:BACALT_SKILLS_ARCHIVE_DIR = $Archives
  Check 'an offline update keeps the skills' { Test-PointsTo (Join-Path $Claude 'beta') (Join-Path $Skills 'beta') }
  Check 'an offline update says it will retry' { Select-String -LiteralPath $log -Pattern 'try again' -Quiet }

  Write-Host '== broken download'
  New-Archive 'cccc' @('gamma')
  Set-Content -LiteralPath (Join-Path $Archives 'skills.zip') -Value 'not a zip'
  Invoke-Saved 'update'
  Check 'a broken download keeps the skills' { Test-PointsTo (Join-Path $Claude 'beta') (Join-Path $Skills 'beta') }
  Check 'a broken download keeps the commit' { (Get-Sha) -eq 'bbbb' }
  Check 'a broken download says it will retry' { Select-String -LiteralPath $log -Pattern "Couldn't download" -Quiet }

  Write-Host '== uninstall'
  Invoke-Saved 'uninstall'
  Check 'uninstall removes beta' { Test-Gone (Join-Path $Claude 'beta') }
  Check 'uninstall removes taken from Codex' { Test-Gone (Join-Path $Agents 'taken') }
  Check "uninstall keeps the user's own skill" { (Get-Content -LiteralPath (Join-Path $Claude 'taken\SKILL.md')) -eq 'mine' }
  Check 'uninstall removes .bacalt' { Test-Gone $Base }
  if ($env:CI) {
    Check 'uninstall removes the hourly task' { -not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) }
  }

  if ($args.Count -gt 0 -and $args[0] -eq 'real') {
    $repo = if ($env:BACALT_SKILLS_REPO) { $env:BACALT_SKILLS_REPO } else { 'bacaltHQ/skills' }
    Write-Host "== real download of the GitHub CLI and $repo"
    if (-not $env:GH_TOKEN) { throw 'test.ps1 real needs GH_TOKEN' }
    Remove-Item Env:BACALT_SKILLS_ARCHIVE_DIR
    $env:BACALT_GH_DOWNLOAD = '1'
    $env:BACALT_SKILLS_HOME = Join-Path $Tmp 'realhome'
    $Base = Join-Path $env:BACALT_SKILLS_HOME '.bacalt'
    $Self = Join-Path $Base 'install.ps1'
    $out = Invoke-Piped
    $out -split "`n" | ForEach-Object { Write-Host "      $_" }
    $gh = Join-Path $Base 'bin\gh.exe'
    Check 'setup downloads the GitHub CLI' { (Test-Path -LiteralPath $gh) -and ((& $gh --version | Select-Object -First 1) -match '^gh version') }
    Check 'setup records a real commit' { (Get-Sha) -match '^[0-9a-f]{40}$' }
    Check 'setup finishes' { $out -match 'Done\.' }
    Invoke-Saved 'update'
    Check 'a real update with nothing new logs nothing' { -not (Test-Path -LiteralPath (Join-Path $Base 'update.log')) }
    Invoke-Saved 'uninstall'
    Check 'uninstall removes the real install' { Test-Gone $Base }
  }
} finally {
  Remove-Item Env:BACALT_SKILLS_HOME, Env:BACALT_SKILLS_ARCHIVE_DIR, Env:BACALT_INSTALLER_URL, Env:BACALT_GH_DOWNLOAD -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force -LiteralPath $Tmp -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:Failed) {
  Write-Host 'Some tests failed.'
  exit 1
}
Write-Host 'All tests passed.'
