# Tests remote-access.ps1 on Windows. It installs and starts the real OpenSSH
# Server, adds the bacalt-admin account and changes the firewall, so it runs
# only on a throwaway machine: it refuses to run unless CI is set, as it is on
# GitHub Actions. It needs an administrator PowerShell.
#
#   powershell -ExecutionPolicy Bypass -File test\remote-access.ps1
#
# The script accepts keys only from the loopback addresses here, so the test
# can sign in from this machine.
#
# Keep this file ASCII only: Windows PowerShell 5.1 reads files as ANSI.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if (-not $env:CI) {
  Write-Host 'This test changes the SSH settings, accounts and firewall of this PC. Run it on CI only.'
  exit 1
}

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$Script = Join-Path $Root 'remote-access.ps1'
$TempBase = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$Tmp = Join-Path $TempBase ('bacalt-ra-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Tmp | Out-Null
# Windows Firewall rejects ::1 in a rule, so the test allows IPv4 loopback only.
$env:BACALT_SSH_FROM = '127.0.0.1/32'
$Config = Join-Path $env:ProgramData 'ssh\sshd_config'
$Failed = $false

function Pass([string]$Name) { Write-Host "ok    $Name" }
function Fail([string]$Name) { Write-Host "FAIL  $Name"; $script:Failed = $true }
function Check([string]$Name, [scriptblock]$Test) {
  $ok = $false
  try { $ok = [bool](& $Test) } catch { $ok = $false }
  if ($ok) { Pass $Name } else { Fail $Name }
}

# Runs remote-access.ps1 as a file in a new Windows PowerShell and returns its
# output. A new process, because the script exits with 1 when it fails.
function Invoke-RemoteAccess {
  $ErrorActionPreference = 'Continue'
  $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $Script @args 2>&1 | ForEach-Object { "$_" }
  $script:Code = $LASTEXITCODE
  return ($out -join "`n")
}

# Runs it the way the README says, as a script block from the file's text.
function Invoke-AsReadme([string]$Key) {
  $ErrorActionPreference = 'Continue'
  $command = "& ([scriptblock]::Create((Get-Content -Raw -LiteralPath '$Script'))) on '$Key'"
  $out = & powershell -NoProfile -ExecutionPolicy Bypass -Command $command 2>&1 | ForEach-Object { "$_" }
  $script:Code = $LASTEXITCODE
  return ($out -join "`n")
}

# Runs a native program without turning its stderr into errors.
function Invoke-Quiet([string]$Exe, [string[]]$ArgList) {
  $previous = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $output = & $Exe @ArgList 2>&1 | ForEach-Object { "$_" }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = ((@($output) -join "`n").Trim()) }
  } finally {
    $ErrorActionPreference = $previous
  }
}

function Find-OpenSsh([string]$Name) {
  $inbox = Join-Path $env:SystemRoot "System32\OpenSSH\$Name"
  if (Test-Path -LiteralPath $inbox) { return $inbox }
  return (Get-Command $Name).Source
}

function Invoke-Login([string]$Key, [string]$Command, [string]$Address = '127.0.0.1') {
  return (Invoke-Quiet (Find-OpenSsh 'ssh.exe') @('-i', $Key, '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes',
      '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=NUL', '-o', 'ConnectTimeout=10', '-o', 'LogLevel=ERROR',
      "bacalt-admin@$Address", $Command))
}

# The setting sshd uses for this user and address, in lower case.
function Get-Setting([string]$User, [string]$Address, [string]$Name) {
  $svc = Get-CimInstance Win32_Service -Filter "Name='sshd'"
  $exe = $svc.PathName -replace '^"([^"]+)".*$', '$1' -replace '^(\S+\.exe).*$', '$1'
  $result = Invoke-Quiet $exe @('-T', '-C', "user=$User,host=test,addr=$Address")
  foreach ($line in ($result.Text -split "`n")) {
    $parts = $line.Trim() -split '\s+', 2
    if ($parts[0] -ieq $Name) { return $parts[1].ToLower() }
  }
  return ''
}

function Get-ConfigText { if (Test-Path -LiteralPath $Config) { return ((Get-Content -LiteralPath $Config) -join "`n") } return '' }
function Get-MarkCount([string]$Suffix) { return @((Get-Content -LiteralPath $Config) | Where-Object { $_.StartsWith("# >>> bacalt:remote-access$Suffix") }).Count }

try {
  # Windows PowerShell 5.1 drops an empty argument, so the empty passphrase is
  # passed as two quote characters.
  $keygen = Find-OpenSsh 'ssh-keygen.exe'
  foreach ($n in 1, 2) {
    $null = Invoke-Quiet $keygen @('-q', '-t', 'ed25519', '-N', '""', '-C', "test key $n", '-f', (Join-Path $Tmp "key$n"))
  }
  $Key1 = (Get-Content -LiteralPath (Join-Path $Tmp 'key1.pub') -Raw).Trim()
  $Key2 = (Get-Content -LiteralPath (Join-Path $Tmp 'key2.pub') -Raw).Trim()
  $Me = $env:USERNAME
  $SshdBefore = [bool](Get-Service -Name sshd -ErrorAction SilentlyContinue)
  $ConfigBefore = Get-ConfigText
  $RuleBefore = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
  $RuleWasOn = [bool]($RuleBefore -and $RuleBefore.Enabled -eq 'True')

  Write-Host '== refusals'
  $out = Invoke-RemoteAccess on 'no-pty ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA'
  Check 'a key with options stops' { $script:Code -eq 1 -and $out -match "isn't a public SSH key" }
  Check 'the bad key creates no account' { -not (Get-LocalUser -Name 'bacalt-admin' -ErrorAction SilentlyContinue) }
  Check 'the bad key leaves sshd_config alone' { (Get-ConfigText) -eq $ConfigBefore }
  $out = Invoke-RemoteAccess on 'ssh-ed25519 AAAA... name'
  Check 'the example key stops' { $script:Code -eq 1 -and $out -match 'example key' }
  Check 'the example key leaves sshd_config alone' { (Get-ConfigText) -eq $ConfigBefore }
  $out = Invoke-RemoteAccess on
  Check 'on without a key stops' { $script:Code -eq 1 -and $out -match 'at least one public SSH key' }
  $out = Invoke-RemoteAccess
  Check 'no command stops' { $out -match 'use on with a public SSH key, or off' }

  Write-Host '== on'
  $out = Invoke-AsReadme $Key1
  Write-Host $out
  Check "on says it's on" { $out -match 'Remote access is on\.' }
  Check "on shows the key's fingerprint" { $out -match 'test key 1' }
  $login = Invoke-Login (Join-Path $Tmp 'key1') 'whoami'
  Check 'the key signs in as bacalt-admin' { $login.Code -eq 0 -and $login.Text -match '\\bacalt-admin$' }
  $groups = Invoke-Login (Join-Path $Tmp 'key1') 'whoami /groups'
  Check 'bacalt-admin is an elevated administrator' { ($groups.Text -split "`n" | Where-Object { $_ -match 'S-1-5-32-544' -and $_ -match 'Enabled group' }).Count -eq 1 }
  Check "another key can't sign in" { (Invoke-Login (Join-Path $Tmp 'key2') 'whoami').Code -ne 0 }
  # sshd -T can't look up another account's groups on Windows, so these sign
  # in for real. A connection to this PC's own network address comes from that
  # address, not from 127.0.0.1, and Windows Firewall doesn't filter it.
  $lan = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1).IPAddress
  $outside = Invoke-Login (Join-Path $Tmp 'key1') 'whoami' $lan
  Write-Host "  signing in from $lan said: $($outside.Text)"
  # sshd answering with a refusal, not a firewall timeout, shows its own
  # address rule did it.
  Check "sshd refuses the key from another address" { $outside.Code -ne 0 -and $outside.Text -match 'Permission denied|authentication methods' }
  Check "the key isn't valid for other administrator accounts" {
    $adminKeys = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
    -not (Test-Path -LiteralPath $adminKeys) -or -not ((Get-Content -LiteralPath $adminKeys -Raw) -match [regex]::Escape(($Key1 -split ' ')[1]))
  }
  Check 'passwords are off for other accounts' { (Get-Setting $Me '192.0.2.10' 'passwordauthentication') -eq 'no' }
  Check "OpenSSH's open rule is off" { -not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' }) }
  Check 'the BacAlt rule allows only the given addresses' {
    $filter = Get-NetFirewallRule -Name 'BacAlt-SSH-Tailnet' | Get-NetFirewallAddressFilter
    (@($filter.RemoteAddress) -join ',') -eq '127.0.0.1'
  }
  Check 'a firewall rule Windows rejects stops the script' {
    $env:BACALT_SSH_FROM = '::1/128'
    try { $bad = Invoke-RemoteAccess on $Key1 } finally { $env:BACALT_SSH_FROM = '127.0.0.1/32' }
    $script:Code -eq 1 -and $bad -match 'Remote access stopped' -and $bad -notmatch 'Remote access is on'
  }
  Check 'the key file is locked to Administrators and SYSTEM' {
    $acl = Get-Acl -LiteralPath (Join-Path $env:ProgramData 'ssh\bacalt_authorized_keys')
    $sids = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique)
    $acl.AreAccessRulesProtected -and (($sids -join ',') -eq 'S-1-5-18,S-1-5-32-544')
  }

  Write-Host '== on again, with another key'
  $out = Invoke-RemoteAccess on $Key2
  Check 'on again finishes' { $script:Code -eq 0 -and $out -match 'Remote access is on\.' }
  Check 'the new key signs in' { (Invoke-Login (Join-Path $Tmp 'key2') 'whoami').Code -eq 0 }
  Check 'the old key no longer signs in' { (Invoke-Login (Join-Path $Tmp 'key1') 'whoami').Code -ne 0 }
  Check 'sshd_config has one account block' { (Get-MarkCount ' >>>') -eq 1 }
  Check 'sshd_config has one password block' { (Get-MarkCount ' global') -eq 1 }

  Write-Host '== off'
  $out = Invoke-RemoteAccess off
  Write-Host $out
  Check "off says it's off" { $script:Code -eq 0 -and $out -match 'Remote access is off\.' }
  Check 'the key no longer signs in' { (Invoke-Login (Join-Path $Tmp 'key2') 'whoami').Code -ne 0 }
  Check 'the account is gone' { -not (Get-LocalUser -Name 'bacalt-admin' -ErrorAction SilentlyContinue) }
  # Windows can keep the profile loaded after the test's SSH sessions, so
  # off either deletes it or leaves a task that deletes it at startup.
  $folder = Join-Path $env:SystemDrive 'Users\bacalt-admin'
  $cleanupTask = Get-ScheduledTask -TaskName 'BacAlt remote access cleanup' -ErrorAction SilentlyContinue
  Check "the account's folder is gone, or goes at the next startup" {
    (-not (Test-Path -LiteralPath $folder)) -or ($cleanupTask -and $out -match 'deleted the next time this PC starts')
  }
  if ($cleanupTask) {
    Check 'the cleanup task runs as SYSTEM at startup' {
      $cleanupTask.Principal.UserId -match 'SYSTEM' -and ($cleanupTask.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger' })
    }
    $encoded = ($cleanupTask.Actions[0].Arguments -split '\s+')[-1]
    $command = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded))
    Check 'the cleanup task deletes that profile, then itself' {
      $command -match 'Remove-CimInstance' -and $command -match "Unregister-ScheduledTask -TaskName 'BacAlt remote access cleanup'"
    }
    # Run its command now, while Windows still uses the profile.
    $run = Invoke-Quiet 'powershell.exe' @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
    Write-Host "  the cleanup command said: $($run.Text)"
    Check 'the cleanup command deletes the profile and its task, or keeps both for the next startup' {
      $profileLeft = [bool](Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like '*\bacalt-admin' })
      $taskLeft = [bool](Get-ScheduledTask -TaskName 'BacAlt remote access cleanup' -ErrorAction SilentlyContinue)
      $run.Text -notmatch 'ParserError|unexpected token' -and ($profileLeft -eq $taskLeft)
    }
    Unregister-ScheduledTask -TaskName 'BacAlt remote access cleanup' -Confirm:$false -ErrorAction SilentlyContinue
  }
  Check 'the key file is gone' { -not (Test-Path -LiteralPath (Join-Path $env:ProgramData 'ssh\bacalt_authorized_keys')) }
  Check 'the BacAlt rule is gone' { -not (Get-NetFirewallRule -Name 'BacAlt-SSH-Tailnet' -ErrorAction SilentlyContinue) }
  Check "OpenSSH's rule is back to how it was" {
    $rule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
    ([bool]($rule -and $rule.Enabled -eq 'True')) -eq $RuleWasOn
  }
  Check 'sshd_config has no BacAlt blocks' { (Get-MarkCount '') -eq 0 }
  if ($SshdBefore) {
    Check 'sshd_config is back to how it was' { (Get-ConfigText) -eq $ConfigBefore }
  } else {
    Check 'the SSH server it installed is off' { (Get-Service -Name sshd).Status -ne 'Running' }
  }
  $out = Invoke-RemoteAccess off
  Check 'off twice is fine' { $out -match 'Remote access is off\.' }
  Check 'remote-access.ps1 is ASCII' { -not ([IO.File]::ReadAllBytes($Script) | Where-Object { $_ -gt 127 }) }
} finally {
  Remove-Item -Recurse -Force -LiteralPath $Tmp -ErrorAction SilentlyContinue
}

Write-Host ''
if ($Failed) {
  Write-Host 'Some tests failed.'
  exit 1
}
Write-Host 'All tests passed.'
exit 0
