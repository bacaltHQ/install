# Tests setup's questions on Windows: signing in, wrong accounts, wrong team
# keys, waiting for access and running setup again. It mirrors test/accounts.sh.
#
#   powershell -ExecutionPolicy Bypass -File test\accounts.ps1
#
# GitHub, Tailscale and the team proxy are fakes. Tailscale's LoginURL policy is
# real, so this runs only where CI is set, as on GitHub Actions. The scenarios
# share nothing else, so each runs in its own PowerShell at the same time.
#
# Keep this file ASCII only: Windows PowerShell 5.1 reads files as ANSI.

param([string]$Scenario = '', [string]$Tmp = '')

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (-not $env:CI) {
  Write-Host 'This test changes the Tailscale policy in the registry. Run it on CI only.'
  exit 1
}

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$Installer = Join-Path $Root 'install.ps1'
$Scenarios = @('FirstRun', 'KeepEverything', 'ChangeEverything', 'Invited', 'WrongGitHub', 'LaterThenBack', 'StaffTeam', 'ExpiringSignIn', 'SharedMachine', 'OldKey', 'NoNetwork', 'NobodyThere')

if (-not $Scenario) {
  $base = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
  $Tmp = Join-Path $base ('bacalt-accounts-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
  $proxyDir = Join-Path $Tmp 'proxy'
  New-Item -ItemType Directory -Force -Path $proxyDir | Out-Null
  Set-Content -LiteralPath (Join-Path $proxyDir 'scripts') -Value 'https://raw.githubusercontent.com/isinghmitesh/cli-proxy-plugins/fairshare-v0.14.0/fairshare/'
  $proxy = Start-Process -FilePath 'node' -ArgumentList "`"$(Join-Path $Root 'test\fake-proxy.mjs')`" `"$proxyDir`"" -NoNewWindow -PassThru
  $failed = $false
  try {
    $portFile = Join-Path $proxyDir 'port'
    for ($i = 0; $i -lt 100 -and -not (Test-Path -LiteralPath $portFile); $i++) { Start-Sleep -Milliseconds 100 }
    $running = foreach ($name in $Scenarios) {
      $out = Join-Path $Tmp "$name.out"
      $process = Start-Process -FilePath 'powershell.exe' -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Scenario $name -Tmp `"$Tmp`"" -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError "$out.err"
      # Windows PowerShell forgets the exit code unless the handle was read.
      $null = $process.Handle
      @{ Name = $name; Process = $process; Out = $out }
    }
    foreach ($run in $running) {
      if (-not $run.Process.WaitForExit(180000)) {
        $run.Process.Kill()
        Write-Host "FAIL  $($run.Name) took over 3 minutes"
        $failed = $true
      } elseif ($run.Process.ExitCode -ne 0) {
        $failed = $true
      }
      Get-Content -LiteralPath $run.Out, "$($run.Out).err" | ForEach-Object { Write-Host $_ }
    }
  } finally {
    Stop-Process -Id $proxy.Id -Force -ErrorAction SilentlyContinue
    & cmd.exe /c 'reg.exe delete HKLM\SOFTWARE\Policies\Tailscale /v LoginURL /f /reg:64 >nul 2>&1'
    Remove-Item -Recurse -Force -LiteralPath $Tmp -ErrorAction SilentlyContinue
  }
  Write-Host ''
  if ($failed) { Write-Host 'Some tests failed.'; exit 1 }
  Write-Host 'All tests passed.'
  exit 0
}

# ---- One scenario ----

$UserHome = Join-Path $Tmp $Scenario
$Base = Join-Path $UserHome '.bacalt'
$FakeBin = Join-Path $UserHome 'fakebin'
$Gh = Join-Path $UserHome 'gh'
$Ts = Join-Path $UserHome 'ts'
$Fs = Join-Path $UserHome 'fairshare'
$Snapshot = Join-Path $Base 'tooling'
$Alpha = Join-Path $Snapshot 'skills\alpha'
$KeyFile = Join-Path $UserHome 'connected-key'
$Port = (Get-Content -LiteralPath (Join-Path $Tmp 'proxy\port') -Raw).Trim()
New-Item -ItemType Directory -Force -Path $FakeBin, $Gh, $Ts, $Fs, $Alpha | Out-Null
$script:Failed = $false
$script:Output = ''
$script:Status = 0

# The snapshot is there already, because install.ps1 downloads it from GitHub
# itself, without gh.
Set-Content -LiteralPath (Join-Path $Alpha 'SKILL.md') -Value "---`nname: alpha`ndescription: Test.`n---"
Set-Content -LiteralPath (Join-Path $Snapshot '.bacalt-sha') -Value '0123456789'

# The fake gh keeps the signed-in account in gh\login. gh\next holds the accounts
# the next sign-ins use, one per line, where "fail" is a failed one.
# gh\<account> holds "yes" for an account with access, or its membership.
Set-Content -LiteralPath (Join-Path $FakeBin 'gh.cmd') -Encoding ASCII -Value '@node "%~dp0gh.mjs" %*'
Set-Content -LiteralPath (Join-Path $FakeBin 'gh.mjs') -Encoding ASCII -Value @'
import fs from "node:fs";
import path from "node:path";
const dir = path.join(process.env.BACALT_HOME, "gh");
const read = (name) => { try { return fs.readFileSync(path.join(dir, name), "utf8").trim(); } catch { return ""; } };
const login = read("login");
const state = login ? read(login) : "";
const answer = (value) => { console.log(value || '{"message":"Not Found"}'); process.exit(value ? 0 : 1); };
const [command, what] = process.argv.slice(2);
const expiring = path.join(dir, "expiring");
if (command === "auth" && what === "login" && process.argv[4] === "--help") console.log("      --no-expiring[=true|false]");
else if (command === "auth" && what === "login") {
  fs.appendFileSync(path.join(dir, "logins"), process.argv.slice(2).join(" ") + "\n");
  const [next, ...rest] = read("next").split(/\r?\n/);
  fs.writeFileSync(path.join(dir, "next"), rest.join("\n"));
  if (next === "fail") process.exit(1);
  fs.writeFileSync(path.join(dir, "login"), next);
  fs.rmSync(expiring, { force: true });
} else if (command === "auth" && what === "status") console.log(fs.existsSync(expiring) ? "  - Expiring token that gh refreshes automatically" : "");
else if (command === "auth") {
  // gh auth token
  if (login) console.log("fake-token");
  process.exit(login ? 0 : 1);
}
else if (what === "user") answer(login);
else if (what === "user/memberships/orgs/bacaltHQ") {
  // Someone accepts the invitation while setup waits.
  if (state === "pending") fs.writeFileSync(path.join(dir, login), "yes");
  answer(state);
} else if (what === "repos/bacaltHQ/tooling") process.exit(state === "yes" ? 0 : 1);
else if (what === "repos/bacaltHQ/tooling/commits/main") answer(state === "yes" ? "0123456789" : "");
else process.exit(1);
'@

# The fake Tailscale works like the fake gh, with its files in ts.
$FakeTailscale = Join-Path $UserHome 'tailscale.ps1'
Set-Content -LiteralPath $FakeTailscale -Encoding ASCII -Value @'
$dir = Join-Path $env:BACALT_HOME 'ts'
$login = "$(Get-Content -LiteralPath (Join-Path $dir 'login') -Raw -ErrorAction SilentlyContinue)".Trim()
switch ($args[0]) {
  'status' {
    $state = if ($login) { 'Running' } else { 'NeedsLogin' }
    '{"BackendState": "' + $state + '", "Self": {"HostName": "test-host", "UserID": 7}, "User": {"7": {"ID": 7, "LoginName": "' + $login + '"}}}'
  }
  'debug' { '{"ControlURL": "https://hs.bacalt.ai"}' }
  'ip' { '100.64.0.9' }
  'version' { '1.106.5' }
  'login' {
    $lines = @(Get-Content -LiteralPath (Join-Path $dir 'next'))
    Set-Content -LiteralPath (Join-Path $dir 'next') -Value @($lines | Select-Object -Skip 1)
    if ($lines[0] -eq 'fail') { exit 1 }
    'To authenticate, visit:'
    'https://hs.bacalt.ai/register/abc'
    # The Tailscale app and the browser stay open after setup starts them.
    if (Test-Path -LiteralPath (Join-Path $dir 'opens-app')) {
      $app = Start-Process -FilePath 'ping.exe' -ArgumentList '-n 170 127.0.0.1' -WindowStyle Hidden -PassThru
      Add-Content -LiteralPath (Join-Path $dir 'app') -Value $app.Id
    }
    Set-Content -LiteralPath (Join-Path $dir 'login') -Value $lines[0]
    Set-Content -LiteralPath (Join-Path (Split-Path $env:BACALT_HOME) "proxy\$(Split-Path -Leaf $env:BACALT_HOME)") -Value 'joined'
  }
}
exit 0
'@

Set-Content -LiteralPath (Join-Path $Fs 'setup.ps1') -Encoding ASCII -Value 'Set-Content -LiteralPath (Join-Path $env:BACALT_HOME "connected-key") -Value $env:FAIRSHARE_KEY'

$env:Path = "$FakeBin;$env:Path"
$env:BACALT_HOME = $UserHome
$env:BACALT_TAILSCALE_CLI = $FakeTailscale
$env:BACALT_INSTALLER_URL = ([uri]$Installer).AbsoluteUri
$env:BACALT_FAIRSHARE_SCRIPTS = ([uri]$Fs).AbsoluteUri + '/'
$env:FAIRSHARE_URL = "http://127.0.0.1:$Port"
$env:BACALT_NO_OPEN = '1'
$env:BACALT_NO_SCHEDULE = '1'
$env:BACALT_SKIP_TOOLS = '1'
$env:BACALT_POLL_SECONDS = '1'
Remove-Item Env:GH_TOKEN, Env:GITHUB_TOKEN, Env:FAIRSHARE_KEY, Env:BACALT_ARCHIVE_DIR, Env:BACALT_LOGIN_SERVER -ErrorAction SilentlyContinue

function Set-File([string]$Path, [string[]]$Lines) { Set-Content -LiteralPath $Path -Value $Lines }
Set-File (Join-Path $Gh 'me') 'yes'
Set-File (Join-Path $Gh 'login') 'me'
Set-File (Join-Path $Ts 'login') 'me@bacalt.bio'

function Check([string]$Name, [scriptblock]$Test) {
  $ok = $false
  try { $ok = [bool](& $Test) } catch { $ok = $false }
  if ($ok) { Write-Output "ok    ${Scenario}: $Name" } else { Write-Output "FAIL  ${Scenario}: $Name"; $script:Failed = $true }
}
function Said([string]$Text) { return $script:Output.Contains($Text) }
function Test-File([string]$Path, [string]$Value) {
  return ((Test-Path -LiteralPath $Path) -and (Get-Content -LiteralPath $Path -Raw).Trim() -eq $Value)
}

# Runs setup with one answer per question. An empty answer is Enter alone. The
# answers left over are in $script:Left.
function Invoke-Setup([string[]]$Answers) {
  $file = Join-Path $UserHome 'answers'
  Set-Content -LiteralPath $file -Value $Answers
  $env:BACALT_TEST_ANSWERS = $file
  Invoke-Installer
  $script:Left = @(Get-Content -LiteralPath $file).Count
  Remove-Item Env:BACALT_TEST_ANSWERS
}
function Invoke-Installer {
  $previous = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $log = Join-Path $UserHome 'setup.log'
  & cmd.exe /c "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$Installer`" >`"$log`" 2>&1 <nul"
  $script:Status = $LASTEXITCODE
  $ErrorActionPreference = $previous
  $script:Output = "$(Get-Content -LiteralPath $log -Raw)"
}

switch ($Scenario) {
  'FirstRun' {
    $env:FAIRSHARE_URL = "http://127.0.0.1:$Port/when/FirstRun"
    Set-File (Join-Path $Ts 'login') ''
    Set-File (Join-Path $Gh 'login') ''
    Set-File (Join-Path $Ts 'next') @('fail', 'me@gmail.com', 'me@bacalt.bio')
    Set-File (Join-Path $Gh 'next') @('fail', 'me')
    Set-File (Join-Path $Ts 'opens-app') 'yes'
    Invoke-Setup @('', '', '', 'sk-team-wrong-0000', 'irm | iex', 'Hi! Your key: sk-team-other-0002. Bye', 'y', 'sk-team-good', '')
    $apps = @(Get-Content -LiteralPath (Join-Path $Ts 'app'))
    $open = @(Get-Process -Id $apps -ErrorAction SilentlyContinue)
    Check "setup goes on while the apps it opened stay open" { $apps.Count -gt 0 -and $open.Count -eq $apps.Count }
    $open | Stop-Process -Force
    Check 'setup finishes after every mistake' { $script:Status -eq 0 }
    Check 'it asked every question' { $script:Left -eq 0 }
    Check 'a personal Google account is refused' { Said "you signed in as me@gmail.com, which isn't a bacalt.bio account" }
    Check 'a failed GitHub sign-in gets another try' { Said "The GitHub sign-in didn't finish." }
    Check 'a wrong key is refused' { Said "didn't accept that team key. It ends in 0000" }
    Check 'something else pasted as a key is refused' { Said "That doesn't look like a team key" }
    Check 'a key is found in a pasted message' { Said 'It belongs to Other Person and ends in 0002' }
    Check "someone else's key can be replaced" { Test-File $KeyFile 'sk-team-good' }
    Check 'no key shows on screen' { -not (Said 'sk-team-good') }
    Check 'it lists the accounts' { Said '  BacAlt network: me@bacalt.bio' }
    Check 'it says Done' { Said 'Done. Installed skills: alpha' }
  }
  'KeepEverything' {
    $env:FAIRSHARE_KEY = 'sk-team-good'
    Invoke-Setup @('', '', '')
    Check 'it says the key was kept' { Said 'Kept this team key.' }
    Check 'it names an agent that is missing' { Said "these didn't install: " }
    Check 'Enter keeps every account' { $script:Status -eq 0 -and $script:Left -eq 0 }
    Check 'it asks about the saved key' { Said 'It belongs to test and ends in good' }
    Check 'the key stays' { Test-File $KeyFile 'sk-team-good' }
    Invoke-Setup @('', '', 'maybe', 'No')
    Check 'an unclear answer gets asked again, and no keeps the key' { $script:Status -eq 0 -and $script:Left -eq 0 -and (Said 'To paste another one, type new first.') }
    Invoke-Setup @('', '', 'YES', '')
    Check 'Enter alone after yes keeps the key' { $script:Status -eq 0 -and $script:Left -eq 0 -and (Test-File $KeyFile 'sk-team-good') }
  }
  'ChangeEverything' {
    $env:FAIRSHARE_KEY = 'sk-team-good'
    Set-File (Join-Path $Gh 'other') 'yes'
    Set-File (Join-Path $Gh 'next') 'other'
    Set-File (Join-Path $Ts 'next') 'other@bacalt.bio'
    Invoke-Setup @('new', 'NEW', '', 'new', 'sk-team-nope-1111', 'yes', 'sk-team-other-0002', '')
    Check 'setup finishes' { $script:Status -eq 0 -and $script:Left -eq 0 }
    Check 'the network account changes' { Test-File (Join-Path $Ts 'login') 'other@bacalt.bio' }
    Check 'the GitHub account changes' { Test-File (Join-Path $Gh 'login') 'other' }
    Check 'a wrong new key goes back to the working one' { Said "didn't accept that team key. It ends in 1111" }
    Check 'the key changes' { Test-File $KeyFile 'sk-team-other-0002' }
  }
  'Invited' {
    $env:FAIRSHARE_KEY = 'sk-team-good'
    Set-File (Join-Path $Gh 'me') 'pending'
    Set-File (Join-Path $Gh 'expiring') 'yes'
    Set-File (Join-Path $Gh 'next') 'me'
    Invoke-Setup @('', '', '')
    Check 'setup goes on once the invitation is accepted' { $script:Status -eq 0 -and $script:Left -eq 0 }
    Check 'it replaces a sign-in that expires' { -not (Test-Path -LiteralPath (Join-Path $Gh 'expiring')) }
    Check 'it says to accept the invitation' { Said 'https://github.com/orgs/bacaltHQ/invitation and click Join' }
  }
  'WrongGitHub' {
    $env:FAIRSHARE_KEY = 'sk-team-good'
    Set-File (Join-Path $Gh 'login') 'stranger'
    Set-File (Join-Path $Gh 'next') 'me'
    Invoke-Setup @('', 'new', '', '')
    Check 'setup finishes with another account' { $script:Status -eq 0 -and $script:Left -eq 0 }
    Check 'it gives the message for the admin' { Said 'Please invite me to bacaltHQ on GitHub. My username is stranger.' }
  }
  'LaterThenBack' {
    Set-File (Join-Path $Gh 'login') 'stranger'
    Invoke-Setup @('', 'later', '')
    Check "setup says it isn't finished" { $script:Status -eq 1 -and $script:Left -eq 0 }
    Check 'it lists GitHub' { Said 'Step 2, GitHub: ask a BacAlt admin to invite stranger to bacaltHQ' }
    Check 'it lists the team key' { Said 'Step 3, the team key: ask a BacAlt admin' }
    Check 'Enter alone skips the team key and says so' { Said 'Skipped. Setup goes on without a team key.' }
    Check 'it repeats the command' { Said 'irm https://raw.githubusercontent.com/bacaltHQ/install/main/install.ps1 | iex' }
    Check "it doesn't say Done" { -not (Said 'Done.') }
    Set-File (Join-Path $Gh 'stranger') 'yes'
    Invoke-Setup @('', '', 'sk-team-good', '')
    Check 'running it again finishes' { $script:Status -eq 0 -and $script:Left -eq 0 }
  }
  'StaffTeam' {
    $env:FAIRSHARE_KEY = 'sk-team-good'
    Set-File (Join-Path $Gh 'me') 'active'
    Invoke-Setup @('', 'later', '')
    Check 'the list says to join the staff team' { $script:Left -eq 0 -and (Said 'Step 2, GitHub: ask a BacAlt admin to add me to the staff team') }
    # T3 Code gets opened while the person waits for access.
    New-Item -ItemType Directory -Force -Path (Join-Path $UserHome '.t3\userdata') | Out-Null
    Remove-Item -LiteralPath $KeyFile
    & cmd.exe /c "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $Base 'install.ps1')`" update background >nul 2>&1 <nul"
    Check 'the hourly update still sets up T3 Code' { Test-File $KeyFile 'sk-team-good' }
  }
  'ExpiringSignIn' {
    $env:FAIRSHARE_KEY = 'sk-team-good'
    Set-File (Join-Path $Gh 'expiring') 'yes'
    Set-File (Join-Path $Gh 'next') @('fail', 'me')
    Invoke-Setup @('', '')
    Check 'setup goes on when the new sign-in fails' { $script:Status -eq 0 -and $script:Left -eq 0 -and (Said 'so the old one stays') }
    Invoke-Setup @('', '')
    Check 'running it again replaces it' { -not (Test-Path -LiteralPath (Join-Path $Gh 'expiring')) }
    Check "the new one doesn't expire" { (Get-Content -LiteralPath (Join-Path $Gh 'logins') -Raw).Contains('--no-expiring') }
  }
  'SharedMachine' {
    $env:FAIRSHARE_KEY = 'sk-team-good'
    Set-File (Join-Path $Ts 'login') 'tagged-devices'
    Invoke-Setup @('', '', '')
    Check 'setup finishes' { $script:Status -eq 0 -and $script:Left -eq 0 }
    Check "Tailscale's internal name doesn't show" { -not (Said 'tagged-devices') }
  }
  'OldKey' {
    $env:FAIRSHARE_KEY = 'sk-team-revoked-9999'
    Invoke-Setup @('', '', 'sk-team-good', '')
    Check 'setup asks for a new key' { $script:Status -eq 0 -and $script:Left -eq 0 }
    Check 'the new key replaces the revoked one' { Test-File $KeyFile 'sk-team-good' }
  }
  'NoNetwork' {
    $env:FAIRSHARE_URL = 'http://127.0.0.1:1'
    $env:FAIRSHARE_KEY = 'sk-team-good'
    Set-File (Join-Path $Ts 'login') ''
    Set-File (Join-Path $Ts 'next') 'fail'
    Invoke-Setup @('later', '')
    Check "setup says it isn't finished" { $script:Status -eq 1 -and $script:Left -eq 0 }
    Check 'the team key waits' { Said 'so this waits for step 1' }
    Check 'the skills still install' { Test-Path -LiteralPath (Join-Path $UserHome '.claude\skills\alpha\SKILL.md') }
  }
  'NobodyThere' {
    # An agent or a script runs setup without a console, so nothing may wait.
    Set-File (Join-Path $Gh 'login') 'stranger'
    Invoke-Installer
    Check 'setup ends without asking' { $script:Status -eq 1 }
    Check 'it says what to ask for' { Said 'Please invite me to bacaltHQ on GitHub. My username is stranger.' }
  }
}
if ($script:Failed) {
  $script:Output -split "`r?`n" | ForEach-Object { Write-Output "      | $_" }
  exit 1
}
exit 0
