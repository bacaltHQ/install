# Tests install.ps1 end to end in a throwaway folder. Windows only.
#
#   powershell -ExecutionPolicy Bypass -File test\test.ps1
#       Fake downloads and a fake tool layer. Needs no network.
#   powershell -ExecutionPolicy Bypass -File test\test.ps1 real
#       Also downloads the GitHub CLI, the pinned Node.js and a real snapshot of
#       BACALT_REPO. Needs GH_TOKEN.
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
$env:BACALT_HOME = $UserHome
$env:BACALT_ARCHIVE_DIR = $Archives
$env:BACALT_INSTALLER_URL = ([uri]$Installer).AbsoluteUri
if (-not $env:CI) { $env:BACALT_NO_SCHEDULE = '1' }
# Only the team proxy tests below run Fair Share, against a fake proxy.
$env:BACALT_SKIP_FAIRSHARE = '1'
# test\accounts.ps1 and test\tailscale.ps1 cover the network step.
$env:BACALT_SKIP_NETWORK = '1'

$Base = Join-Path $UserHome '.bacalt'
$Skills = Join-Path $Base 'tooling\skills'
$Self = Join-Path $Base 'install.ps1'
$Claude = Join-Path $UserHome '.claude\skills'
$Agents = Join-Path $UserHome '.agents\skills'
$SharedTaskName = 'BacAlt tooling update'
$TaskName = "$SharedTaskName ($([Environment]::UserName))"
$NodePin = '24.24.0'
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

# Registers a task with the name every task had before each person got their own.
function Add-SharedTask([string]$File) {
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -File `"$File`" update background"
  Register-ScheduledTask -TaskName $SharedTaskName -Action $action -Force | Out-Null
}

function Test-PointsTo([string]$Link, [string]$Target) { return ((Get-LinkTarget $Link) -ieq $Target) }
function Test-Gone([string]$Path) { return -not (Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue) }
function Get-Sha { return (Get-Content -LiteralPath (Join-Path $Base 'tooling\.bacalt-sha') -Raw).Trim() }
function Get-ToolsLog { return (Join-Path $env:BACALT_HOME 'fake-tools.log') }
function Test-ToolsLogged([string]$Pattern) {
  $log = Get-ToolsLog
  return ((Test-Path -LiteralPath $log) -and (Select-String -LiteralPath $log -Pattern $Pattern -SimpleMatch -Quiet))
}

# Makes the fake GitHub serve commit $Sha holding the named skills, and a fake
# tool layer that records each call in fake-tools.log.
function New-Archive([string]$Sha, [string[]]$Names, [string]$NodeMinimum = '0.0.1') {
  Remove-Item -Recurse -Force -LiteralPath $Archives -ErrorAction SilentlyContinue
  $top = Join-Path $Archives "src\bacaltHQ-tooling-$Sha"
  foreach ($dir in @('skills', 'scripts\tools', 'tools')) {
    New-Item -ItemType Directory -Force -Path (Join-Path $top $dir) | Out-Null
  }
  foreach ($name in $Names) {
    $dir = Join-Path $top "skills\$name"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'SKILL.md') -Value "---`nname: $name`ndescription: Test skill $name.`n---`n`nBody."
  }
  $main = @(
    'import fs from "node:fs";',
    'import os from "node:os";',
    'import path from "node:path";',
    'const home = process.env.BACALT_HOME || os.homedir();',
    'const line = `${process.argv[2]} installer=${process.env.BACALT_INSTALLER} node=${process.env.BACALT_NODE} version=${process.version}\n`;',
    'fs.appendFileSync(path.join(home, "fake-tools.log"), line);',
    'process.exit(process.env.FAKE_TOOLS_FAIL ? 1 : 0);'
  ) -join "`n"
  Set-Content -LiteralPath (Join-Path $top 'scripts\tools\main.mjs') -Value $main
  Set-Content -LiteralPath (Join-Path $top 'tools\node.json') -Value "{ `"version`": `"$NodePin`", `"minimum`": `"$NodeMinimum`" }"
  Compress-Archive -Path $top -DestinationPath (Join-Path $Archives 'snapshot.zip') -Force
  Set-Content -LiteralPath (Join-Path $Archives 'sha') -Value $Sha
}

# Runs the installer the way the README's command does: text piped into iex.
function Invoke-Piped {
  $log = Join-Path $Tmp ('piped-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log')
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-Content -Raw -LiteralPath '$Installer' | Invoke-Expression" *> $log
  return (Get-Content -LiteralPath $log -Raw)
}

# Runs the saved installer the way the scheduled task does, with `background`
# for update, and returns its exit code.
function Invoke-Saved([string]$Mode) {
  $saved = Join-Path $env:BACALT_HOME '.bacalt\install.ps1'
  # Build an array by assignment. An if statement unwraps it to a string, and
  # splatting a string passes each character as its own argument.
  $extra = @()
  if ($Mode -eq 'update') { $extra = @('background') }
  & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $saved $Mode @extra *> $null
  return $LASTEXITCODE
}

# Runs the saved installer the way `bacalt update` does, and returns its output.
function Invoke-SavedVisible([string]$Mode) {
  $saved = Join-Path $env:BACALT_HOME '.bacalt\install.ps1'
  $log = Join-Path $Tmp ('visible-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log')
  & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $saved $Mode *> $log
  return (Get-Content -LiteralPath $log -Raw)
}

try {
  # A staff member already has a skill called "taken", and the first version of
  # the installer left its snapshot and a link behind.
  New-Item -ItemType Directory -Force -Path (Join-Path $Claude 'taken'), (Join-Path $Base 'skills\skills\old') | Out-Null
  Set-Content -LiteralPath (Join-Path $Claude 'taken\SKILL.md') -Value 'mine'
  Set-Content -LiteralPath (Join-Path $Base 'skills\.bacalt-sha') -Value 'v1'
  Set-Content -LiteralPath (Join-Path $Base 'skills\skills\old\SKILL.md') -Value "---`nname: old`ndescription: Old.`n---"
  New-Item -ItemType Junction -Path (Join-Path $Claude 'old') -Target (Join-Path $Base 'skills\skills\old') | Out-Null
  New-Archive 'aaaa' @('alpha', 'taken')

  Write-Host '== setup through irm | iex'
  # Another person on this PC already has an hourly task.
  $othersFile = 'C:\Users\someone-else\.bacalt\install.ps1'
  if ($env:CI) { Add-SharedTask $othersFile }
  $out = Invoke-Piped
  Check 'setup downloads the snapshot' { Test-Path -LiteralPath (Join-Path $Skills 'alpha\SKILL.md') }
  Check 'setup records the commit' { (Get-Sha) -eq 'aaaa' }
  Check 'alpha is linked for Claude Code' { Test-PointsTo (Join-Path $Claude 'alpha') (Join-Path $Skills 'alpha') }
  Check 'alpha is linked for Codex' { Test-PointsTo (Join-Path $Agents 'alpha') (Join-Path $Skills 'alpha') }
  Check "the user's own taken skill stays" { (Get-Content -LiteralPath (Join-Path $Claude 'taken\SKILL.md')) -eq 'mine' }
  Check 'taken is linked where the name is free' { Test-PointsTo (Join-Path $Agents 'taken') (Join-Path $Skills 'taken') }
  Check 'the skill reads through the link' { (Get-Content -LiteralPath (Join-Path $Claude 'alpha\SKILL.md'))[1] -eq 'name: alpha' }
  Check 'setup saves the installer' { (Get-FileHash $Self).Hash -eq (Get-FileHash $Installer).Hash }
  Check 'setup says what it installed' { $out -match 'Installed skills: alpha' }
  Check 'setup reports no error' { $out -notmatch 'Setup stopped' }
  Check "setup runs the tools' update" { Test-ToolsLogged "update installer=$Self node=" }
  Check "setup uses the Node.js on PATH when it's new enough" { Test-Gone (Join-Path $Base 'runtime\node') }
  Check "setup removes the old version's link" { Test-Gone (Join-Path $Claude 'old') }
  Check "setup removes the old version's snapshot" { Test-Gone (Join-Path $Base 'skills') }
  if ($env:CI) {
    Check 'setup registers the hourly task' { Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
    Check "setup keeps another person's hourly task" { (Get-ScheduledTask -TaskName $SharedTaskName).Actions.Arguments -like "*$othersFile*" }
  }

  Write-Host '== setup again'
  if ($env:CI) { Add-SharedTask $Self }
  $out = Invoke-Piped
  if ($env:CI) {
    Check "setup replaces this person's task from before" { (Get-ScheduledTask -TaskName $TaskName) -and -not (Get-ScheduledTask -TaskName $SharedTaskName -ErrorAction SilentlyContinue) }
  }
  Check 'running setup twice keeps the links' { ($out -notmatch 'Setup stopped') -and (Test-PointsTo (Join-Path $Claude 'alpha') (Join-Path $Skills 'alpha')) }

  Write-Host '== tools that fail'
  $env:FAKE_TOOLS_FAIL = '1'
  $out = Invoke-Piped
  Remove-Item Env:FAKE_TOOLS_FAIL
  Check 'setup still finishes when a tool fails' { $out -match 'Done\.' }
  Check 'setup warns when a tool fails' { $out -match "some BacAlt tools didn't install" }
  Check 'the skills stay when a tool fails' { Test-PointsTo (Join-Path $Claude 'alpha') (Join-Path $Skills 'alpha') }

  Write-Host '== update'
  Remove-Item -LiteralPath (Get-ToolsLog) -ErrorAction SilentlyContinue
  New-Archive 'bbbb' @('beta', 'taken')
  $null = Invoke-Saved 'update'
  $log = Join-Path $Base 'update.log'
  Check 'update adds beta' { Test-PointsTo (Join-Path $Claude 'beta') (Join-Path $Skills 'beta') }
  Check 'update removes the alpha link' { Test-Gone (Join-Path $Claude 'alpha') }
  Check 'update removes the alpha link for Codex' { Test-Gone (Join-Path $Agents 'alpha') }
  Check 'update records the new commit' { (Get-Sha) -eq 'bbbb' }
  Check 'update logs with timestamps' { Select-String -LiteralPath $log -Pattern '^\d{4}-\d{2}-\d{2} .*Updated the skills and tools to bbbb' -Quiet }
  Check "update runs the tools' update" { Test-ToolsLogged "update installer=$Self" }
  Check 'update leaves no temporary folders' { -not (Get-ChildItem -LiteralPath $Base -Force -Filter '.download.*') }

  Write-Host '== installer update'
  $newInstaller = Join-Path $Tmp 'new-install.ps1'
  Copy-Item -LiteralPath $Installer -Destination $newInstaller
  Add-Content -LiteralPath $newInstaller -Value '# A newer installer.'
  $env:BACALT_INSTALLER_URL = ([uri]$newInstaller).AbsoluteUri
  $null = Invoke-Saved 'update'
  Check 'update replaces the saved installer' { (Get-FileHash $Self).Hash -eq (Get-FileHash $newInstaller).Hash }
  Check 'update logs the installer update' { Select-String -LiteralPath $log -Pattern 'Updated the installer' -Quiet }
  $brokenInstaller = Join-Path $Tmp 'broken-install.ps1'
  Set-Content -LiteralPath $brokenInstaller -Value 'this is not { PowerShell'
  $env:BACALT_INSTALLER_URL = ([uri]$brokenInstaller).AbsoluteUri
  $null = Invoke-Saved 'update'
  Check 'update ignores an installer with syntax errors' { (Get-FileHash $Self).Hash -eq (Get-FileHash $newInstaller).Hash }
  $env:BACALT_INSTALLER_URL = ([uri]$Installer).AbsoluteUri
  Copy-Item -LiteralPath $Installer -Destination $Self -Force

  Write-Host '== update without network'
  $env:BACALT_ARCHIVE_DIR = Join-Path $Tmp 'missing'
  $null = Invoke-Saved 'update'
  $env:BACALT_ARCHIVE_DIR = $Archives
  Check 'an offline update keeps the skills' { Test-PointsTo (Join-Path $Claude 'beta') (Join-Path $Skills 'beta') }
  Check 'an offline update says it will retry' { Select-String -LiteralPath $log -Pattern 'try again' -Quiet }

  Write-Host '== broken download'
  New-Archive 'cccc' @('gamma')
  Set-Content -LiteralPath (Join-Path $Archives 'snapshot.zip') -Value 'not a zip'
  $null = Invoke-Saved 'update'
  Check 'a broken download keeps the skills' { Test-PointsTo (Join-Path $Claude 'beta') (Join-Path $Skills 'beta') }
  Check 'a broken download keeps the commit' { (Get-Sha) -eq 'bbbb' }
  Check 'a broken download says it will retry' { Select-String -LiteralPath $log -Pattern "Couldn't download" -Quiet }

  Write-Host '== update run by hand'
  New-Archive 'bbb2' @('beta', 'taken')
  $out = Invoke-SavedVisible 'update'
  Check 'an update run by hand prints what it did' { $out -match 'Updated the skills and tools to bbb2' }

  Write-Host "== uninstall when a tool can't be removed"
  $env:FAKE_TOOLS_FAIL = '1'
  $code = Invoke-Saved 'uninstall'
  Remove-Item Env:FAKE_TOOLS_FAIL
  Check "uninstall fails when a tool can't be removed" { $code -eq 1 }
  Check 'uninstall keeps .bacalt for another try' { Test-Path -LiteralPath $Self }

  Write-Host '== uninstall'
  Remove-Item -LiteralPath (Get-ToolsLog) -ErrorAction SilentlyContinue
  $null = Invoke-Saved 'uninstall'
  Check 'uninstall removes the tools' { Test-ToolsLogged "remove installer=$Self" }
  Check 'uninstall removes beta' { Test-Gone (Join-Path $Claude 'beta') }
  Check 'uninstall removes taken from Codex' { Test-Gone (Join-Path $Agents 'taken') }
  Check "uninstall keeps the user's own skill" { (Get-Content -LiteralPath (Join-Path $Claude 'taken\SKILL.md')) -eq 'mine' }
  Check 'uninstall removes .bacalt' { Test-Gone $Base }
  if ($env:CI) {
    Check 'uninstall removes the hourly task' { -not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) }
  }

  Write-Host '== first update of an old install, offline'
  $env:BACALT_HOME = Join-Path $Tmp 'oldhome'
  $oldBase = Join-Path $env:BACALT_HOME '.bacalt'
  $oldSkill = Join-Path $oldBase 'skills\skills\old'
  $oldLink = Join-Path $env:BACALT_HOME '.claude\skills\old'
  New-Item -ItemType Directory -Force -Path $oldSkill, (Split-Path $oldLink) | Out-Null
  Copy-Item -LiteralPath $Installer -Destination (Join-Path $oldBase 'install.ps1')
  Set-Content -LiteralPath (Join-Path $oldBase 'skills\.bacalt-sha') -Value 'v1'
  Set-Content -LiteralPath (Join-Path $oldSkill 'SKILL.md') -Value "---`nname: old`ndescription: Old.`n---"
  New-Item -ItemType Junction -Path $oldLink -Target $oldSkill | Out-Null
  $env:BACALT_ARCHIVE_DIR = Join-Path $Tmp 'missing'
  $null = Invoke-Saved 'update'
  $env:BACALT_ARCHIVE_DIR = $Archives
  Check 'an offline first update keeps the old link' { Test-PointsTo $oldLink $oldSkill }
  New-Archive 'eeee' @('old')
  Set-Content -LiteralPath (Join-Path $Archives 'snapshot.zip') -Value 'not a zip'
  $null = Invoke-Saved 'update'
  Check 'a failed first download keeps the old link' { Test-PointsTo $oldLink $oldSkill }
  New-Archive 'eeee' @('old')
  $null = Invoke-Saved 'update'
  Check 'the first good update moves the link to the new snapshot' { Test-PointsTo $oldLink (Join-Path $oldBase 'tooling\skills\old') }
  Check 'the first good update removes the old snapshot' { Test-Gone (Join-Path $oldBase 'skills') }

  Write-Host '== the BacAlt team proxy'
  $env:BACALT_HOME = Join-Path $Tmp 'fshome'
  $Base = Join-Path $env:BACALT_HOME '.bacalt'
  $Self = Join-Path $Base 'install.ps1'
  $proxyDir = Join-Path $Tmp 'proxy'
  $fsDir = Join-Path $Tmp 'fairshare'
  New-Item -ItemType Directory -Force -Path $env:BACALT_HOME, $proxyDir, $fsDir | Out-Null
  $fsV13 = 'https://raw.githubusercontent.com/isinghmitesh/cli-proxy-plugins/fairshare-v0.13.0/fairshare/'
  $fsV14 = 'https://raw.githubusercontent.com/isinghmitesh/cli-proxy-plugins/fairshare-v0.14.0/fairshare/'
  Set-Content -LiteralPath (Join-Path $proxyDir 'scripts') -Value $fsV13
  $proxy = Start-Process -FilePath 'node' -ArgumentList "`"$(Join-Path $Root 'test\fake-proxy.mjs')`" `"$proxyDir`"" -NoNewWindow -PassThru
  $portFile = Join-Path $proxyDir 'port'
  for ($i = 0; $i -lt 100 -and -not (Test-Path -LiteralPath $portFile); $i++) { Start-Sleep -Milliseconds 100 }
  $port = (Get-Content -LiteralPath $portFile -Raw).Trim()
  # Fair Share's setup.ps1, faked: it records how it ran.
  Set-Content -LiteralPath (Join-Path $fsDir 'setup.ps1') -Value @(
    'param([switch]$Undo, [switch]$NoInstall)',
    '$a = @(); if ($Undo) { $a += "-Undo" }; if ($NoInstall) { $a += "-NoInstall" }',
    '$line = "fairshare args=$($a -join " ") url=$env:FAIRSHARE_URL key=$env:FAIRSHARE_KEY model=$env:FAIRSHARE_AGY_MODEL models=$env:FAIRSHARE_AGY_MODELS t3=$env:FAIRSHARE_ENABLE_T3_ANTIGRAVITY"',
    'Add-Content -LiteralPath (Join-Path $env:BACALT_HOME "fake-tools.log") -Value $line',
    '# The real setup.ps1 catches its errors and sets $LASTEXITCODE, without exit.',
    'if ($env:FAKE_FS_FAIL) { try { throw "failed on purpose" } catch { Write-Host "fairshare setup: failed on purpose"; $global:LASTEXITCODE = 1 }; return }',
    '$dir = Join-Path $env:BACALT_HOME ".config\fairshare"',
    'if ($Undo) { Remove-Item -Recurse -Force -LiteralPath $dir -ErrorAction SilentlyContinue } else { New-Item -ItemType Directory -Force -Path $dir | Out-Null; Set-Content -LiteralPath (Join-Path $dir "setup-state") -Value "base=$env:FAIRSHARE_URL" }'
  )
  Remove-Item Env:BACALT_SKIP_FAIRSHARE
  $env:FAIRSHARE_URL = "http://127.0.0.1:$port"
  $env:BACALT_FAIRSHARE_SCRIPTS = ([uri]$fsDir).AbsoluteUri + '/'
  New-Archive 'ffff' @('alpha')
  try {
    # A key saved for this Windows user would stand in for a missing one.
    if (-not [Environment]::GetEnvironmentVariable('FAIRSHARE_KEY', 'User')) {
      $out = Invoke-Piped
      Check 'setup without a team key says so' { $out -match "There's no team key" }
      Check "setup without a team key says what's left" { $out -match 'Step 3, the team key: ask a BacAlt admin' }
      Check 'setup without a team key still installs the skills' { Test-PointsTo (Join-Path $env:BACALT_HOME '.claude\skills\alpha') (Join-Path $Base 'tooling\skills\alpha') }
      Check "setup without a team key doesn't run Fair Share" { -not (Test-ToolsLogged 'fairshare args') }
    }

    $env:FAIRSHARE_KEY = 'sk-team-bad'
    $out = Invoke-Piped
    Check 'setup says when the proxy refuses the key' { $out -match "didn't accept that team key" }
    Check "setup with a refused key says what's left" { $out -match 'Step 3, the team key' }
    Check "setup with a refused key doesn't run Fair Share" { -not (Test-ToolsLogged 'fairshare args') }

    Remove-Item -LiteralPath (Get-ToolsLog) -ErrorAction SilentlyContinue
    $env:FAIRSHARE_KEY = 'sk-team-good'
    $out = Invoke-Piped
    $lines = @(Get-Content -LiteralPath (Get-ToolsLog))
    Check 'setup runs Fair Share before the tools' { $lines[0].StartsWith('fairshare args= ') -and $lines[1].StartsWith('update ') }
    Check "Fair Share gets the key, the proxy's public address and the agy models" { Test-ToolsLogged "fairshare args= url=http://127.0.0.1:$port key=sk-team-good model=Gemini 4 Hydrogen (High) models=claude-opus-5-5 gpt-6.1-sol" }
    Check 'Fair Share turns Antigravity on in T3 Code' { Test-ToolsLogged 'gpt-6.1-sol t3=1' }
    Check 'setup says to open T3 Code once' { $out -match "T3 Code hasn't been opened on this PC yet" }
    Check 'Fair Share runs once on Windows' { @($lines | Where-Object { $_.StartsWith('fairshare') }).Count -eq 1 }
    Check 'setup records the Fair Share version' { (Get-Content -LiteralPath (Join-Path $Base 'fairshare-scripts') -Raw).Trim() -eq $fsV13 }
    Check 'setup leaves no temporary Fair Share files' { -not (Get-ChildItem -LiteralPath $Base -Force -Filter '.fairshare.*') }

    Remove-Item -LiteralPath (Get-ToolsLog) -ErrorAction SilentlyContinue
    $null = Invoke-Saved 'update'
    Check 'the hourly update leaves Fair Share alone while its version stays' { -not (Test-ToolsLogged 'fairshare args') }

    $t3Home = Join-Path $env:BACALT_HOME '.t3'
    New-Item -ItemType Directory -Force -Path (Join-Path $t3Home 'userdata') | Out-Null
    $null = Invoke-Saved 'update'
    Check 'the hourly update reruns Fair Share once T3 Code has been opened' { Test-ToolsLogged 'fairshare args=-NoInstall ' }
    Remove-Item -LiteralPath (Get-ToolsLog) -ErrorAction SilentlyContinue
    $null = Invoke-Saved 'update'
    Check 'the hourly update runs it only once for that' { -not (Test-ToolsLogged 'fairshare args') }
    New-Item -ItemType Directory -Force -Path (Join-Path $t3Home 'caches') | Out-Null
    $cache = Join-Path $t3Home 'caches\antigravity.json'
    Set-Content -LiteralPath $cache -Value '{"status":"ready","checkedAt":"2026-12-21T20:00:00.000Z","models":[{"slug":"gemini-4-neon","name":"Gemini 4 Neon"},{"slug":"gemini-4-hydrogen","name":"Gemini 4 Hydrogen"}]}'
    $null = Invoke-Saved 'update'
    Check "the hourly update reruns Fair Share once T3 Code lists Antigravity's models" { Test-ToolsLogged 'fairshare args=-NoInstall ' }
    Remove-Item -LiteralPath (Get-ToolsLog) -ErrorAction SilentlyContinue
    # T3 Code rewrites the cache on every check, with a new time in it.
    Set-Content -LiteralPath $cache -Value '{"status":"ready","checkedAt":"2026-12-21T21:00:00.000Z","models":[{"slug":"gemini-4-neon","name":"Gemini 4 Neon"},{"slug":"gemini-4-hydrogen","name":"Gemini 4 Hydrogen"}]}'
    $null = Invoke-Saved 'update'
    Check 'the hourly update leaves Fair Share alone while that list stays the same' { -not (Test-ToolsLogged 'fairshare args') }

    Set-Content -LiteralPath (Join-Path $proxyDir 'scripts') -Value $fsV14
    # A PC set up before fairshare-t3 existed.
    Remove-Item -LiteralPath (Join-Path $Base 'fairshare-t3')
    $null = Invoke-Saved 'update'
    Check 'the hourly update runs the tools step after Fair Share' { (Get-Content -LiteralPath (Get-ToolsLog) | Select-Object -Last 1).StartsWith('update ') }
    Check 'the hourly update reruns Fair Share for a new version, installing nothing' { Test-ToolsLogged "fairshare args=-NoInstall url=http://127.0.0.1:$port key=sk-team-good" }
    Check 'the hourly update records the new version' { (Get-Content -LiteralPath (Join-Path $Base 'fairshare-scripts') -Raw).Trim() -eq $fsV14 }
    Check 'the hourly update says so' { Select-String -LiteralPath (Join-Path $Base 'update.log') -Pattern 'Updated the BacAlt team proxy setup to fairshare-v0.14.0' -SimpleMatch -Quiet }

    Set-Content -LiteralPath (Join-Path $proxyDir 'scripts') -Value $fsV14.Replace('0.14.0', '0.15.0')
    Remove-Item -LiteralPath (Get-ToolsLog)
    $env:FAKE_FS_FAIL = '1'
    $env:BACALT_ARCHIVE_DIR = Join-Path $Tmp 'missing'
    $null = Invoke-Saved 'update'
    $env:BACALT_ARCHIVE_DIR = $Archives
    Remove-Item Env:FAKE_FS_FAIL
    Check 'the tools step follows a failed rerun, with GitHub out of reach' { (@(Get-Content -LiteralPath (Get-ToolsLog) | ForEach-Object { ($_ -split ' ')[0] }) -join ' ') -eq 'fairshare update' }
    Check 'a failed hourly rerun keeps the old version for another try' { (Get-Content -LiteralPath (Join-Path $Base 'fairshare-scripts') -Raw).Trim() -eq $fsV14 }
    Check 'a failed hourly rerun says it will retry' { Select-String -LiteralPath (Join-Path $Base 'update.log') -Pattern "Couldn't update the BacAlt team proxy setup" -SimpleMatch -Quiet }

    Remove-Item -LiteralPath (Get-ToolsLog) -ErrorAction SilentlyContinue
    Set-Content -LiteralPath (Join-Path $proxyDir 'scripts') -Value 'https://example.com/isinghmitesh/cli-proxy-plugins/fairshare-v9.9.9/fairshare/'
    $null = Invoke-Saved 'update'
    Check 'the hourly update ignores scripts from anywhere else' { -not (Test-ToolsLogged 'fairshare args') }

    $env:FAKE_FS_FAIL = '1'
    $code = Invoke-Saved 'uninstall'
    Remove-Item Env:FAKE_FS_FAIL
    Check "uninstall fails when Fair Share's undo fails" { $code -eq 1 }
    Check 'uninstall keeps .bacalt to undo Fair Share later' { Test-Path -LiteralPath (Join-Path $Base 'fairshare-scripts') }
    $null = Invoke-Saved 'uninstall'
    Check "uninstall undoes Fair Share's setup" { Test-ToolsLogged 'fairshare args=-Undo ' }
    Check 'uninstall removes .bacalt with the team proxy' { Test-Gone $Base }
  } finally {
    Stop-Process -Id $proxy.Id -Force -ErrorAction SilentlyContinue
    Remove-Item Env:FAIRSHARE_URL, Env:FAIRSHARE_KEY, Env:BACALT_FAIRSHARE_SCRIPTS, Env:FAKE_FS_FAIL -ErrorAction SilentlyContinue
    $env:BACALT_SKIP_FAIRSHARE = '1'
  }

  Write-Host '== the GitHub token'
  # gh 2.108 and later writes a warning to stderr before an expiring token.
  # Only the token on stdout may reach the Authorization header. CI signs in
  # with GH_TOKEN, which gets no warning, so this runs Get-GhToken on its own
  # against a fake gh.
  $parsed = [System.Management.Automation.Language.Parser]::ParseFile($Installer, [ref]$null, [ref]$null)
  $tokenFunction = $parsed.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-GhToken' }, $true)
  $fakeGh = Join-Path $Tmp 'fake-gh.cmd'
  Set-Content -LiteralPath $fakeGh -Encoding ASCII -Value @(
    '@echo off',
    'echo ! This token will expire on 2027-01-01T00:00:00Z, or may be revoked before that time as a result of an expected refresh. 1>&2',
    'echo ghu_faketoken123'
  )
  $token = & ([scriptblock]::Create("function Get-Gh { '$fakeGh' }" + "`n" + $tokenFunction.Extent.Text + "`n" + 'Get-GhToken'))
  Check 'the GitHub token leaves out the warning gh writes to stderr' { $token -eq 'ghu_faketoken123' }

  Write-Host '== the GitHub sign-in flags'
  # Runs the sign-in functions on their own, with a stand-in for gh and for
  # opening pages, so no browser opens.
  $signIn = foreach ($name in 'Open-Page', 'Invoke-SignIn') {
    $parsed.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }.GetNewClosure(), $true).Extent.Text
  }
  $signInTest = @'
    $State = @{ Output = '' }
    $Logins = New-Object System.Collections.ArrayList
    function Invoke-Native([string]$Exe, [string[]]$ArgList) { $State.Output = $Flags; $true }
    function Start-Process { }
    function Invoke-OnConsole([string]$File, [string]$Arguments) { [void]$Logins.Add($Arguments); 0 }
'@ + "`n" + ($signIn -join "`n") + "`n" + '$null = Invoke-SignIn gh 6> $null; $Logins'
  $logins = & ([scriptblock]::Create("`$Flags = '--clipboard --no-expiring'`n" + $signInTest))
  Check 'a new gh copies the code and gets a sign-in that lasts' { "$logins" -match '--clipboard --no-expiring$' }
  $logins = & ([scriptblock]::Create("`$Flags = ''`n" + $signInTest))
  Check "an older gh gets no flags it doesn't know" { "$logins" -eq 'auth login --hostname github.com --git-protocol https --web' }

  Write-Host '== pasting the team key'
  $keyFunctions = foreach ($name in 'Add-Key', 'Get-CleanKey') {
    $parsed.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }.GetNewClosure(), $true).Extent.Text
  }
  $addKey = [scriptblock]::Create("param(`$Text, `$Key)`nfunction Get-ClipboardText { `"Your key: sk-team-clip-1.``r``nBye`" }`n" + ($keyFunctions -join "`n") + "`nAdd-Key `$Text `$Key")
  # ConsoleKeyInfo takes the character, the key, then Shift, Alt and Ctrl.
  function New-Key($Char, $Key, [bool]$Shift, [bool]$Ctrl) { New-Object ConsoleKeyInfo ([char]$Char), ([ConsoleKey]$Key), $Shift, $false, $Ctrl }
  Check 'Ctrl and V pastes the key from the clipboard' { (& $addKey '' (New-Key 22 'V' $false $true)) -ceq 'sk-team-clip-1' }
  Check 'Shift and Insert pastes it too' { (& $addKey '' (New-Key 0 'Insert' $true $false)) -ceq 'sk-team-clip-1' }
  Check 'a typed or right-clicked character is added' { (& $addKey 'sk' (New-Key '-' 'OemMinus' $false $false)) -ceq 'sk-' }
  Check 'a small v is only a letter' { (& $addKey 'a' (New-Key 'v' 'V' $false $false)) -ceq 'av' }
  Check 'Backspace removes a character' { (& $addKey 'ab' (New-Key 8 'Backspace' $false $false)) -ceq 'a' }
  Check 'Backspace on nothing is fine' { (& $addKey '' (New-Key 8 'Backspace' $false $false)) -ceq '' }
  Check 'an arrow key adds nothing' { (& $addKey 'ab' (New-Key 0 'LeftArrow' $false $false)) -ceq 'ab' }

  Write-Host '== an hourly update that gets no answer from GitHub'
  $ghDir = Join-Path $Tmp 'ghbin'
  $env:BACALT_HOME = Join-Path $Tmp 'offlinehome'
  $Base = Join-Path $env:BACALT_HOME '.bacalt'
  $Self = Join-Path $Base 'install.ps1'
  New-Item -ItemType Directory -Force -Path $ghDir, $Base | Out-Null
  Copy-Item -LiteralPath $Installer -Destination $Self
  # Signed in, but every request fails with $FAKE_GH_ERROR.
  Set-Content -LiteralPath (Join-Path $ghDir 'gh.cmd') -Encoding ASCII -Value @(
    '@echo off',
    'if "%1 %2"=="auth token" (echo ghu_faketoken123& exit /b 0)',
    'echo %FAKE_GH_ERROR% 1>&2',
    'exit /b 1'
  )
  $savedPath = $env:Path
  $env:Path = "$ghDir;$env:Path"
  Remove-Item Env:BACALT_ARCHIVE_DIR
  try {
    $env:FAKE_GH_ERROR = 'error connecting to api.github.com'
    $null = Invoke-Saved 'update'
    $log = Get-Content -LiteralPath (Join-Path $Base 'update.log') -Raw
    Check "an offline update says GitHub is out of reach, not that you're signed out" { $log -match "Couldn't reach GitHub" -and $log -notmatch 'Signed out' }
    $env:FAKE_GH_ERROR = 'gh: Bad credentials (HTTP 401)'
    $null = Invoke-Saved 'update'
    Check 'an update with a refused sign-in says to sign in again' { (Get-Content -LiteralPath (Join-Path $Base 'update.log') -Raw) -match 'Signed out of GitHub' }
  } finally {
    $env:Path = $savedPath
    $env:BACALT_ARCHIVE_DIR = $Archives
    Remove-Item Env:FAKE_GH_ERROR -ErrorAction SilentlyContinue
  }

  if ($args.Count -gt 0 -and $args[0] -eq 'real') {
    if (-not $env:GH_TOKEN) { throw 'test.ps1 real needs GH_TOKEN' }

    Write-Host "== real download of the pinned Node.js $NodePin"
    $env:BACALT_HOME = Join-Path $Tmp 'nodehome'
    $Base = Join-Path $env:BACALT_HOME '.bacalt'
    New-Archive 'dddd' @('delta') '99.0.0'
    $env:BACALT_IGNORE_SYSTEM_NODE = '1'
    $env:BACALT_IGNORE_SYSTEM_GIT = '1'
    $out = Invoke-Piped
    Remove-Item Env:BACALT_IGNORE_SYSTEM_NODE, Env:BACALT_IGNORE_SYSTEM_GIT
    $node = Join-Path $Base 'runtime\node\node.exe'
    Check "setup downloads Node.js $NodePin" { (Test-Path -LiteralPath $node) -and ((& $node --version) -eq "v$NodePin") }
    Check 'the tools run on the downloaded Node.js' { Test-ToolsLogged "version=v$NodePin" }
    $gitCmd = Join-Path $Base 'runtime\git\cmd'
    Check 'setup downloads Git' { (& (Join-Path $gitCmd 'git.exe') --version) -like 'git version *.windows.*' }
    Check 'Git goes last on the user PATH' { ([Environment]::GetEnvironmentVariable('Path', 'User') -split ';')[-1] -eq $gitCmd }
    $null = Invoke-Saved 'uninstall'
    Check 'uninstall removes the downloaded Node.js and Git' { Test-Gone $Base }
    Check 'uninstall takes Git off the user PATH' { ([Environment]::GetEnvironmentVariable('Path', 'User') -split ';') -notcontains $gitCmd }

    $repo = if ($env:BACALT_REPO) { $env:BACALT_REPO } else { 'bacaltHQ/tooling' }
    Write-Host "== real download of the GitHub CLI and $repo"
    Remove-Item Env:BACALT_ARCHIVE_DIR
    $env:BACALT_GH_DOWNLOAD = '1'
    $env:BACALT_HOME = Join-Path $Tmp 'realhome'
    $Base = Join-Path $env:BACALT_HOME '.bacalt'
    $out = Invoke-Piped
    $out -split "`n" | ForEach-Object { Write-Host "      $_" }
    $gh = Join-Path $Base 'bin\gh.exe'
    Check 'setup downloads the GitHub CLI' { (Test-Path -LiteralPath $gh) -and ((& $gh --version | Select-Object -First 1) -match '^gh version') }
    Check 'setup records a real commit' { (Get-Sha) -match '^[0-9a-f]{40}$' }
    Check 'setup finishes' { $out -match 'Done\.' }
    $null = Invoke-Saved 'update'
    $realLog = Join-Path $Base 'update.log'
    Check 'a real update with nothing new downloads nothing' { -not ((Test-Path -LiteralPath $realLog) -and (Select-String -LiteralPath $realLog -Pattern 'Updated the skills and tools' -Quiet)) }
    $null = Invoke-Saved 'uninstall'
    Check 'uninstall removes the real install' { Test-Gone $Base }
  }
} finally {
  Remove-Item Env:BACALT_HOME, Env:BACALT_ARCHIVE_DIR, Env:BACALT_INSTALLER_URL, Env:BACALT_GH_DOWNLOAD, Env:BACALT_IGNORE_SYSTEM_NODE, Env:BACALT_IGNORE_SYSTEM_GIT, Env:FAKE_TOOLS_FAIL, Env:BACALT_SKIP_FAIRSHARE, Env:BACALT_SKIP_NETWORK -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force -LiteralPath $Tmp -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:Failed) {
  Write-Host 'Some tests failed.'
  exit 1
}
Write-Host 'All tests passed.'
