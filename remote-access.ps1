# Lets a BacAlt admin sign in to this Windows PC over SSH, only from the BacAlt
# network and only with the SSH keys given here. It's opt-in: install.ps1 and
# the hourly update never run it.
#
# To turn it on, open PowerShell as administrator (press the Windows key, type
# PowerShell, then click Run as administrator) and paste this, with the admin's
# public SSH key (the one line in their .pub file) in quotes:
#
#   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; & ([scriptblock]::Create((irm https://raw.githubusercontent.com/bacaltHQ/install/main/remote-access.ps1))) on 'ssh-ed25519 AAAA... name'
#
# To turn it off:
#
#   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; & ([scriptblock]::Create((irm https://raw.githubusercontent.com/bacaltHQ/install/main/remote-access.ps1))) off
#
# Commands:
#
#   on KEY...  Create the bacalt-admin account, let only these keys sign in to
#              it, and turn on the SSH server. Running it again replaces the
#              keys with the ones given.
#   off        Remove the account and everything "on" added. The SSH server
#              goes back to how it was before.
#
# What "on" changes:
#
# - The local account bacalt-admin: an administrator with a random password
#   nobody knows, so only the keys sign in.
# - OpenSSH Server, installed from Windows' optional features if missing, and
#   started with Windows.
# - C:\ProgramData\ssh\bacalt_authorized_keys, which holds the keys.
# - Two marked blocks in C:\ProgramData\ssh\sshd_config. One turns off password
#   sign-in over SSH for every account. The other accepts bacalt-admin's keys
#   only from the addresses in $env:BACALT_SSH_FROM, by default the BacAlt
#   network's.
# - The firewall: OpenSSH's own rule, which lets SSH in from anywhere, is
#   turned off, and the rule "BacAlt-SSH-Tailnet" lets it in from those
#   addresses only.
# - Windows PowerShell as the SSH shell, unless another one is already set.
#
# This script runs two ways: as a script block from irm, where it must never
# call exit, and as a file.
#
# test\remote-access.ps1 sets BACALT_SSH_FROM to the loopback addresses. It
# changes the PC's SSH setup, so it runs only on CI.
#
# Keep this file ASCII only: Windows PowerShell 5.1 reads files as ANSI.

& {
  $Mode = if ($args.Count -gt 0) { [string]$args[0] } else { '' }
  $Keys = @($args | Select-Object -Skip 1 | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
  $Account = 'bacalt-admin'
  $From = if ($env:BACALT_SSH_FROM) { $env:BACALT_SSH_FROM } else { '100.64.0.0/10,fd7a:115c:a1e0::/48' }
  $Ranges = @($From -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  $SshDir = Join-Path $env:ProgramData 'ssh'
  $Config = Join-Path $SshDir 'sshd_config'
  $KeysFile = Join-Path $SshDir 'bacalt_authorized_keys'
  $StateDir = Join-Path $env:ProgramData 'BacAlt'
  $StateFile = Join-Path $StateDir 'remote-access.json'
  $RuleName = 'BacAlt-SSH-Tailnet'
  $CleanupTask = 'BacAlt remote access cleanup'
  $OpenSshRule = 'OpenSSH-Server-In-TCP'
  $ShellKey = 'HKLM:\SOFTWARE\OpenSSH'
  $AdminsSid = 'S-1-5-32-544'
  $SystemSid = 'S-1-5-18'
  $MarkStart = '# >>> bacalt:remote-access'
  $MarkEnd = '# <<< bacalt:remote-access'
  $KeyPattern = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+={0,2}( [^\x00-\x1f\x7f]*)?$'

  $State = @{ Output = '' }
  $ProgressPreference = 'SilentlyContinue'
  $ErrorActionPreference = 'Stop'

  # Runs a program and returns $true when it succeeds. Its output, stderr
  # included, goes to $State.Output instead of being thrown as errors.
  function Invoke-Native([string]$Exe, [string[]]$ArgList) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $output = & $Exe @ArgList 2>&1 | ForEach-Object { "$_" }
      $State.Output = (@($output) -join "`n").Trim()
      return ($LASTEXITCODE -eq 0)
    } finally {
      $ErrorActionPreference = $previous
    }
  }

  function Test-Admin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  }

  function Get-SshdService { return (Get-Service -Name sshd -ErrorAction SilentlyContinue) }

  # The service's own path, so it works for OpenSSH from Windows or from the MSI.
  function Get-SshdExe {
    $svc = Get-CimInstance Win32_Service -Filter "Name='sshd'"
    if (-not $svc) { return $null }
    return ($svc.PathName -replace '^"([^"]+)".*$', '$1' -replace '^(\S+\.exe).*$', '$1')
  }

  function Get-KeygenExe {
    $exe = Get-SshdExe
    if ($exe) {
      $keygen = Join-Path (Split-Path -Parent $exe) 'ssh-keygen.exe'
      if (Test-Path -LiteralPath $keygen) { return $keygen }
    }
    $cmd = Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
  }

  function Read-State {
    if (Test-Path -LiteralPath $StateFile) { return (Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json) }
    return $null
  }

  # Lines of sshd_config without the blocks this script added.
  function Get-StrippedConfig([string[]]$Lines) {
    $kept = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($line in $Lines) {
      if ($line.StartsWith($MarkStart)) { $skip = $true; continue }
      if ($skip -and $line.StartsWith($MarkEnd)) { $skip = $false; continue }
      if (-not $skip) { $kept.Add($line) }
    }
    return ,$kept.ToArray()
  }

  # sshd uses the first value it reads for each setting, so the password
  # setting goes first. Settings after a Match line belong to that Match, so
  # bacalt-admin's block goes before the first one, ahead of Windows' own
  # "Match Group administrators" block.
  function Add-Blocks([string[]]$Lines) {
    $global = @(
      "$MarkStart global >>>",
      '# Added by BacAlt remote-access.ps1. SSH accepts keys, never passwords.',
      'PasswordAuthentication no',
      'KbdInteractiveAuthentication no',
      "$MarkEnd global <<<"
    )
    $block = @(
      "$MarkStart >>>",
      "# Added by BacAlt remote-access.ps1. $Account signs in only with the keys in",
      '# __PROGRAMDATA__/ssh/bacalt_authorized_keys, only from the BacAlt network.',
      "Match User $Account Address $($Ranges -join ',')",
      '    PubkeyAuthentication yes',
      '    AuthorizedKeysFile __PROGRAMDATA__/ssh/bacalt_authorized_keys',
      "Match User $Account",
      '    PubkeyAuthentication no',
      "$MarkEnd <<<"
    )
    $out = New-Object System.Collections.Generic.List[string]
    $out.AddRange([string[]]$global)
    $placed = $false
    foreach ($line in $Lines) {
      if (-not $placed -and $line -match '^\s*Match\s') { $out.AddRange([string[]]$block); $placed = $true }
      $out.Add($line)
    }
    if (-not $placed) { $out.AddRange([string[]]$block) }
    return ,$out.ToArray()
  }

  # Writes the new sshd_config, and puts the old one back if sshd rejects it.
  function Write-Config([string]$Mode) {
    $lines = [string[]]@(Get-Content -LiteralPath $Config)
    $new = Get-StrippedConfig $lines
    if ($Mode -eq 'on') { $new = Add-Blocks $new }
    if (($new -join "`n") -ceq ($lines -join "`n")) { return }
    $backup = "$Config.bacalt-backup"
    Copy-Item -LiteralPath $Config -Destination $backup -Force
    [IO.File]::WriteAllLines($Config, $new)
    if (-not (Invoke-Native (Get-SshdExe) @('-t'))) {
      Copy-Item -LiteralPath $backup -Destination $Config -Force
      Remove-Item -LiteralPath $backup -Force
      throw "sshd rejected the new settings, so sshd_config is unchanged: $($State.Output)"
    }
    Remove-Item -LiteralPath $backup -Force
  }

  # Stops on the README's example key, which people paste unchanged.
  function Test-Example {
    foreach ($key in $Keys) {
      if ($key.Contains('AAAA...')) {
        throw "this is the example key from the instructions, not a real one. Replace 'ssh-ed25519 AAAA... name' with the admin's public key: the one line from their .pub file, which starts with ssh-ed25519. Ask the admin to send it."
      }
    }
  }

  # Checks every key before anything changes, and shows each one's fingerprint.
  function Test-Keys {
    $keygen = Get-KeygenExe
    $tmp = Join-Path $env:TEMP ('bacalt-key-' + [guid]::NewGuid().ToString('N') + '.pub')
    Write-Host 'Keys that can sign in:'
    try {
      foreach ($key in $Keys) {
        $shown = if ($key.Length -gt 40) { $key.Substring(0, 40) } else { $key }
        if ($key -cnotmatch $KeyPattern) {
          throw "this isn't a public SSH key: '$shown'. Pass the one line from the admin's .pub file, in quotes."
        }
        if ($keygen) {
          [IO.File]::WriteAllText($tmp, $key + "`n")
          if (-not (Invoke-Native $keygen @('-l', '-f', $tmp))) { throw "ssh-keygen can't read this key: '$shown'." }
          Write-Host "  $($State.Output)"
        } else {
          Write-Host "  $key"
        }
      }
    } finally {
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
  }

  function Write-Keys {
    [IO.File]::WriteAllText($KeysFile, (($Keys -join "`n") + "`n"))
    # sshd reads a key file only when its owner is Administrators, SYSTEM or
    # the account, and nobody else can change it.
    if (-not (Invoke-Native 'icacls.exe' @($KeysFile, '/setowner', "*$AdminsSid"))) { throw "icacls couldn't set the key file's owner: $($State.Output)" }
    if (-not (Invoke-Native 'icacls.exe' @($KeysFile, '/inheritance:r', '/grant:r', "*${AdminsSid}:F", '/grant:r', "*${SystemSid}:F"))) {
      throw "icacls couldn't lock down the key file: $($State.Output)"
    }
  }

  function New-Password {
    $bytes = New-Object byte[] 24
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    # The suffix meets Windows' complexity rule on any random part.
    return (ConvertTo-SecureString ([Convert]::ToBase64String($bytes) + 'aA1!') -AsPlainText -Force)
  }

  function Add-Account {
    $password = New-Password
    if (Get-LocalUser -Name $Account -ErrorAction SilentlyContinue) {
      Set-LocalUser -Name $Account -Password $password -PasswordNeverExpires $true
      Enable-LocalUser -Name $Account
    } else {
      New-LocalUser -Name $Account -Password $password -PasswordNeverExpires -AccountNeverExpires -FullName 'BacAlt remote access' -Description 'SSH key sign-in from the BacAlt network only' | Out-Null
    }
    try {
      Add-LocalGroupMember -SID $AdminsSid -Member $Account
    } catch {
      if ($_.FullyQualifiedErrorId -notlike 'MemberExists*') { throw }
    }
  }

  function Remove-Account {
    $user = Get-LocalUser -Name $Account -ErrorAction SilentlyContinue
    if (-not $user) { return }
    $sid = $user.SID.Value
    # Its SSH sessions would keep the profile folder in use.
    Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like "*\$Account" } | Stop-Process -Force -ErrorAction SilentlyContinue
    Remove-LocalUser -Name $Account
    $userProfile = Get-CimInstance Win32_UserProfile | Where-Object { $_.SID -eq $sid }
    if (-not $userProfile) { return }
    try {
      $userProfile | Remove-CimInstance -ErrorAction Stop
      return
    } catch {
      # After an SSH session, Windows can keep the profile loaded until it
      # restarts. A one-time task deletes it at the next startup instead.
    }
    # The task removes itself only once the profile is gone, so it tries
    # again at each startup until then.
    $cleanup = "`$p = Get-CimInstance Win32_UserProfile | Where-Object { `$_.SID -eq '$sid' }; if (`$p) { `$p | Remove-CimInstance -ErrorAction Stop }; Unregister-ScheduledTask -TaskName '$CleanupTask' -Confirm:`$false"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cleanup))
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded" -ErrorAction Stop
    $trigger = New-ScheduledTaskTrigger -AtStartup -ErrorAction Stop
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest -ErrorAction Stop
    Register-ScheduledTask -TaskName $CleanupTask -Action $action -Trigger $trigger -Principal $principal -Force -ErrorAction Stop | Out-Null
    Write-Host "Windows is still using the account's folder $($userProfile.LocalPath). It will be deleted the next time this PC starts."
  }

  function Install-Sshd {
    Write-Host 'Installing OpenSSH Server from Windows optional features. This can take a few minutes...'
    $capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
    if (-not $capability) { throw "this version of Windows has no OpenSSH Server to install." }
    # When Windows has updates waiting for a restart, it holds the install as
    # InstallPending, and the sshd service appears only after the restart.
    $restart = "Windows needs a restart to finish installing OpenSSH Server. Restart this PC, then run the same command again."
    if ([string]$capability.State -eq 'InstallPending') { throw $restart }
    try {
      $result = Add-WindowsCapability -Online -Name $capability.Name
    } catch {
      throw "Windows couldn't install OpenSSH Server: $($_.Exception.Message) If IT manages updates on this PC, ask them to allow optional features."
    }
    if (-not (Get-SshdService)) {
      $state = [string](Get-WindowsCapability -Online -Name $capability.Name).State
      if ($result.RestartNeeded -or $state -eq 'InstallPending') { throw $restart }
      throw "OpenSSH Server installed, but its sshd service is missing (Windows says $state)."
    }
  }

  function Invoke-On {
    if ($Keys.Count -eq 0) { throw "give at least one public SSH key after on." }
    foreach ($range in $Ranges) {
      if ($range -notmatch '^[0-9A-Fa-f:.]+/[0-9]{1,3}$') { throw "BACALT_SSH_FROM has '$range', which isn't an address range like 100.64.0.0/10." }
    }
    if ($Ranges.Count -eq 0) { throw 'BACALT_SSH_FROM is empty.' }
    Test-Example
    Test-Keys

    # Remember how the PC was, once, so "off" can put it back.
    if (-not (Test-Path -LiteralPath $StateFile)) {
      $rule = Get-NetFirewallRule -Name $OpenSshRule -ErrorAction SilentlyContinue
      $shell = Get-ItemProperty -Path $ShellKey -Name DefaultShell -ErrorAction SilentlyContinue
      New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
      @{
        installedSshd = (-not (Get-SshdService))
        openSshRuleWasOn = [bool]($rule -and $rule.Enabled -eq 'True')
        setShell = (-not $shell)
      } | ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding Ascii
    }

    if (-not (Get-SshdService)) { Install-Sshd }
    Set-Service -Name sshd -StartupType Automatic
    # The first start writes sshd_config and the host keys.
    Start-Service -Name sshd

    Write-Keys
    Add-Account
    Write-Config 'on'
    if (-not (Get-ItemProperty -Path $ShellKey -Name DefaultShell -ErrorAction SilentlyContinue)) {
      New-Item -Path $ShellKey -Force | Out-Null
      New-ItemProperty -Path $ShellKey -Name DefaultShell -PropertyType String -Force -Value (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') | Out-Null
    }
    # The firewall commands come from a module that ignores this script's
    # $ErrorActionPreference, so each one says Stop itself.
    Get-NetFirewallRule -Name $OpenSshRule -ErrorAction SilentlyContinue | Disable-NetFirewallRule -ErrorAction Stop
    Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction Stop
    New-NetFirewallRule -Name $RuleName -DisplayName 'SSH from the BacAlt network only' -Direction Inbound -Protocol TCP -LocalPort 22 -RemoteAddress $Ranges -Action Allow -Profile Any -ErrorAction Stop | Out-Null
    Restart-Service -Name sshd

    $name = $env:COMPUTERNAME.ToLower()
    Write-Host ''
    Write-Host 'Remote access is on. From a computer on the BacAlt network, connect with:' -ForegroundColor Green
    Write-Host ''
    Write-Host "  ssh $Account@$name"
    Write-Host ''
    Write-Host "Use this PC's name from the Tailscale menu if it differs from $name."
    Write-Host "It accepts only the keys above, only from $($Ranges -join ', ')."
    Write-Host 'Password sign-in over SSH is off for every account on this PC.'
    Write-Host 'To turn remote access off, run the same command with off instead of on and the key.'
  }

  function Invoke-Off {
    if ([Security.Principal.WindowsIdentity]::GetCurrent().Name -like "*\$Account") {
      throw "you're signed in as $Account, and removing it would end this session. Run this from another administrator account."
    }
    $saved = Read-State
    if ((Get-SshdService) -and (Test-Path -LiteralPath $Config)) { Write-Config 'off' }
    Remove-Item -LiteralPath $KeysFile -Force -ErrorAction SilentlyContinue
    Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction Stop
    if ($saved -and $saved.openSshRuleWasOn) { Get-NetFirewallRule -Name $OpenSshRule -ErrorAction SilentlyContinue | Enable-NetFirewallRule -ErrorAction Stop }
    if ($saved -and $saved.setShell) { Remove-ItemProperty -Path $ShellKey -Name DefaultShell -ErrorAction SilentlyContinue }
    # sshd goes first, so it drops its hold on the account's sessions before
    # the account and its folder are deleted.
    if (Get-SshdService) {
      if ($saved -and $saved.installedSshd) {
        Stop-Service -Name sshd -Force
        Set-Service -Name sshd -StartupType Disabled
      } elseif ((Get-SshdService).Status -eq 'Running') {
        Restart-Service -Name sshd -Force
      }
    }
    Remove-Account
    Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
    Write-Host "Remote access is off. The $Account account, its keys and the SSH settings this script added are gone." -ForegroundColor Green
  }

  $failed = $false
  try {
    if ($Mode -ne 'on' -and $Mode -ne 'off') {
      throw "use on with a public SSH key, or off. See the top of remote-access.ps1."
    }
    if (-not (Test-Admin)) {
      throw 'this changes the SSH settings of the PC, so it needs an administrator. Press the Windows key, type PowerShell, click Run as administrator, and paste the command there.'
    }
    if ($Mode -eq 'on') { Invoke-On } else { Invoke-Off }
  } catch {
    $failed = $true
    Write-Host ''
    Write-Host "Remote access stopped: $($_.Exception.Message)" -ForegroundColor Red
  }
  # Only exit when running from a file. From a script block, exit would close
  # the user's PowerShell window.
  if ($PSCommandPath -and $failed) { exit 1 }
} @args
