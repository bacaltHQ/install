# Connects a Windows PC to the BacAlt network, the private Tailscale network
# (tailnet) run by BacAlt's own login server.
#
# install.ps1 runs this as its first step, so most people never run it by hand.
# To run only this step, paste this into PowerShell:
#
#   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.ps1 | iex
#
# To go back to Tailscale's own login server:
#
#   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; & ([scriptblock]::Create((irm https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.ps1))) reset
#
# Commands:
#
#   setup [URL]  Point Tailscale at the login server, start Tailscale and sign
#                in. URL defaults to $env:BACALT_LOGIN_SERVER, then https://hs.bacalt.ai.
#   reset        Remove the login server setting. Signed-in accounts stay.
#   connected    Succeed and print the signed-in account when this PC is on the
#                BacAlt network. Fail otherwise. It changes nothing.
#
# It sets Tailscale's LoginURL system policy in
# HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Tailscale, the same value as
# tailscale-windows-setup\Setup-Tailscale-Server.reg. Windows asks once for
# permission to change it. The Tailscale app's own "Log in" button then uses
# the BacAlt server too. Running it again is safe. It then shows the signed-in
# account, and the person can keep it or sign in with another one.
#
# install.ps1 sets BACALT_FROM_INSTALLER, which drops the step numbers here, and
# BACALT_ADMIN_CONTACT, who to ask for help.
#
# This script runs two ways: piped into Invoke-Expression, where it has no file
# and must never call exit, and as a file.
#
# test\tailscale.ps1 sets BACALT_TAILSCALE_CLI and BACALT_NO_OPEN.
#
# Keep this file ASCII only: Windows PowerShell 5.1 reads files as ANSI.

& {
  $Mode = if ($args.Count -gt 0) { [string]$args[0] } else { 'setup' }
  $Server = if ($args.Count -gt 1) { [string]$args[1] } elseif ($env:BACALT_LOGIN_SERVER) { $env:BACALT_LOGIN_SERVER } else { 'https://hs.bacalt.ai' }
  $Server = $Server.TrimEnd('/')

  # ProgramW6432 is the 64-bit Program Files, also from 32-bit PowerShell.
  $ProgramDir = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
  $TailscaleDir = Join-Path $ProgramDir 'Tailscale'
  $Cli = if ($env:BACALT_TAILSCALE_CLI) { $env:BACALT_TAILSCALE_CLI } else { Join-Path $TailscaleDir 'tailscale.exe' }
  $Gui = Join-Path $TailscaleDir 'tailscale-ipn.exe'
  $PolicyKey = 'SOFTWARE\Policies\Tailscale'
  $NoOpen = [bool]$env:BACALT_NO_OPEN
  $EmailDomain = if ($env:BACALT_EMAIL_DOMAIN) { $env:BACALT_EMAIL_DOMAIN } else { 'bacalt.bio' }
  $Admin = if ($env:BACALT_ADMIN_CONTACT) { $env:BACALT_ADMIN_CONTACT } else { 'a BacAlt admin' }
  $Nested = [bool]$env:BACALT_FROM_INSTALLER

  $State = @{ Step = 0; Steps = 4; Opened = $false; ExitCode = 1 }
  $ProgressPreference = 'SilentlyContinue'

  function Write-Step([string]$Message) {
    if ($Nested) {
      Write-Host "  $Message" -ForegroundColor Cyan
      return
    }
    $State.Step++
    Write-Host ''
    Write-Host ('[{0}/{1}] {2}' -f $State.Step, $State.Steps, $Message) -ForegroundColor Cyan
  }

  function Write-Info([string]$Message) {
    Write-Host ('      ' + $Message)
  }

  # True when a person can answer a question. test\accounts.ps1 puts the
  # answers in the file BACALT_TEST_ANSWERS, because it has no console.
  function Test-CanAsk {
    if ($env:BACALT_TEST_ANSWERS) { return $true }
    return (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected)
  }

  # Takes the next line from the test's answers.
  function Get-TestAnswer {
    $lines = @(Get-Content -LiteralPath $env:BACALT_TEST_ANSWERS)
    if ($lines.Count -eq 0) { throw 'the test ran out of answers' }
    Set-Content -LiteralPath $env:BACALT_TEST_ANSWERS -Value @($lines | Select-Object -Skip 1)
    return $lines[0]
  }

  # Shows a question and returns the answer in lower case, or $null when nobody
  # can answer.
  function Read-Answer([string]$Question) {
    if (-not (Test-CanAsk)) { return $null }
    if ($env:BACALT_TEST_ANSWERS) {
      Write-Host $Question
      $answer = Get-TestAnswer
    } else {
      $answer = Read-Host $Question
    }
    return (([string]$answer) -replace '[\s"]', '').ToLowerInvariant()
  }

  function Open-Url([string]$Url) {
    if (-not $NoOpen) { Start-Process $Url }
  }

  # Runs the Tailscale CLI and returns its output as one string, or '' if it
  # fails, for example while Tailscale isn't running.
  function Invoke-Tailscale([string[]]$ArgList) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $output = & $Cli @ArgList 2>$null
      if ($LASTEXITCODE -ne 0) { return '' }
      return (($output | ForEach-Object { "$_" }) -join "`n")
    } catch {
      return ''
    } finally {
      $ErrorActionPreference = $previous
    }
  }

  function Get-TailscaleStatus {
    $json = Invoke-Tailscale @('status', '--json')
    if (-not $json) { return $null }
    try { return ($json | ConvertFrom-Json) } catch { return $null }
  }

  function Get-ControlUrl {
    $json = Invoke-Tailscale @('debug', 'prefs')
    if (-not $json) { return '' }
    try { return ([string]($json | ConvertFrom-Json).ControlURL).TrimEnd('/') } catch { return '' }
  }

  function Test-ConnectedHere {
    $status = Get-TailscaleStatus
    return ($status -and $status.BackendState -eq 'Running' -and (Get-ControlUrl) -eq $Server)
  }

  # The account this PC is signed in with, usually an email address. A machine
  # that an admin added has no person's account, and Tailscale calls it
  # "tagged-devices", so this returns nothing.
  function Get-Account {
    $status = Get-TailscaleStatus
    if (-not $status -or -not $status.User -or -not $status.Self) { return '' }
    $account = [string]$status.User."$($status.Self.UserID)".LoginName
    if ($account -eq 'tagged-devices') { return '' }
    return $account
  }

  # True for an email address outside BacAlt. A name without @ belongs to a
  # shared machine that an admin added, so it passes.
  function Test-WrongAccount([string]$Account) {
    return ($Account.Contains('@') -and -not $Account.EndsWith("@$EmailDomain", [StringComparison]::OrdinalIgnoreCase))
  }

  # Reads LoginURL from the 64-bit registry, also from 32-bit PowerShell.
  function Get-LoginPolicy {
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
      $key = $root.OpenSubKey($PolicyKey)
      if (-not $key) { return '' }
      try { return [string]$key.GetValue('LoginURL', '') } finally { $key.Close() }
    } finally {
      $root.Close()
    }
  }

  function Test-Admin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  }

  # Runs reg.exe with admin rights. Windows shows its permission prompt when
  # this window doesn't have them already.
  function Invoke-RegAsAdmin([string[]]$RegArgs) {
    $reg = Join-Path $env:SystemRoot 'System32\reg.exe'
    if (Test-Admin) {
      $previous = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try { & $reg @RegArgs 2>&1 | Out-Null } finally { $ErrorActionPreference = $previous }
      return
    }
    Write-Info 'Windows asks for permission to change a Tailscale setting. Click Yes.'
    try {
      Start-Process -FilePath $reg -ArgumentList $RegArgs -Verb RunAs -WindowStyle Hidden -Wait | Out-Null
    } catch {
      throw "Windows didn't give permission to change the setting. Run the command again and click Yes."
    }
  }

  function Wait-ForTailscale([int]$Seconds) {
    $waited = 0
    $hinted = $false
    while (-not (Get-TailscaleStatus)) {
      if ($waited -ge $Seconds) {
        if ($hinted) { Write-Host '' }
        return $false
      }
      if ($waited -ge 10 -and -not $hinted) {
        $hinted = $true
        Write-Info 'Waiting for Tailscale to start.'
        Write-Host '      ' -NoNewline
      } elseif ($hinted) {
        Write-Host '.' -NoNewline
      }
      Start-Sleep -Seconds 2
      $waited += 2
    }
    if ($hinted) { Write-Host '' }
    return $true
  }

  # Runs `tailscale login`, shows its output and opens the sign-in link. Returns
  # $true when it succeeds.
  function Invoke-Login {
    Write-Info "Your browser opens a sign-in page. Pick your $EmailDomain Google account,"
    Write-Info 'not a personal Gmail one.'
    Write-Info "  - If the page says you can't sign in, you picked the wrong account. Copy"
    Write-Info '    the link below into a private browser window and pick the right one.'
    Write-Info "  - If you don't have a $EmailDomain account, ask $Admin for one."
    Write-Info "This window waits until you're done."
    Write-Host ''

    $State.Opened = $false
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      # Tailscale writes this text to stderr. Windows PowerShell 5.1 turns each
      # stderr line into an ErrorRecord, and a blank one prints as its type name.
      & $Cli login "--login-server=$Server" '--timeout=15m' 2>&1 | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) {
          $line = "$($_.Exception.Message)".Trim()
        } else {
          $line = "$_".Trim()
        }
        if ($line) { Write-Info $line }
        if (-not $State.Opened -and $line -match '^(https://\S+)') {
          $State.Opened = $true
          Open-Url $Matches[1]
        }
      }
      return ($LASTEXITCODE -eq 0)
    } finally {
      $ErrorActionPreference = $previous
    }
  }

  # Someone already signed in can keep that account. A failed sign-in or a wrong
  # account gets another try while a person is there to answer.
  function Invoke-SignIn {
    $status = Get-TailscaleStatus
    $current = Get-ControlUrl
    if ($status.BackendState -eq 'Running' -and $current -eq $Server) {
      $account = Get-Account
      if (Test-WrongAccount $account) {
        Write-Info "You're signed in as $account, which isn't a $EmailDomain account."
        Write-Info "Sign in again with your $EmailDomain one."
      } else {
        $as = if ($account) { " as $account" } else { '' }
        Write-Info "Already signed in to $Server$as."
        if ((Read-Answer '      Press Enter to keep this account, or type new to use another one') -ne 'new') { return }
      }
    } elseif ($status.BackendState -eq 'Running' -and $current) {
      Write-Info "Tailscale is signed in to another network ($current)."
      Write-Info 'The BacAlt network is added as a second account. You can switch'
      Write-Info 'between them from the Tailscale menu.'
    }
    while ($true) {
      if (-not (Invoke-Login)) {
        $problem = "signing in didn't finish."
      } elseif (-not (Test-ConnectedHere)) {
        $problem = "Tailscale still isn't connected to $Server."
      } else {
        $account = Get-Account
        if (-not (Test-WrongAccount $account)) { return }
        $problem = "you signed in as $account, which isn't a $EmailDomain account."
      }
      Write-Host ''
      Write-Info "That didn't work: $problem"
      $answer = Read-Answer '      Press Enter to try again with a new link, or type later to stop here'
      if ($null -eq $answer) { throw "$problem Run the command again to retry." }
      if ($answer -eq 'later') {
        # 3 tells install.ps1 that the person chose to stop, so it doesn't ask again.
        $State.ExitCode = 3
        throw "$problem Run the command again when you're ready."
      }
    }
  }

  function Invoke-Setup {
    if (-not $Nested) { Write-Host "Connecting this PC to the BacAlt network ($Server)..." }

    Write-Step 'Checking for the Tailscale app'
    if (-not (Test-Path -LiteralPath $Cli)) {
      Write-Info "Tailscale isn't installed. Your browser opens its download page."
      Write-Info 'Download Tailscale for Windows and install it.'
      Write-Info "This window waits until it's installed."
      Open-Url 'https://tailscale.com/download/windows'
      Write-Host '      ' -NoNewline
      $waited = 0
      while (-not (Test-Path -LiteralPath $Cli)) {
        if ($waited -ge 1200) {
          Write-Host ''
          throw "Tailscale wasn't installed within 20 minutes. Install it, then run the command again."
        }
        Write-Host '.' -NoNewline
        Start-Sleep -Seconds 5
        $waited += 5
      }
      Write-Host ''
    }
    $version = (Invoke-Tailscale @('version')) -split "`n" | Select-Object -First 1
    if ($version) { Write-Info "Found Tailscale $version." } else { Write-Info 'Found Tailscale.' }

    Write-Step 'Setting the BacAlt login server'
    if ((Get-LoginPolicy) -eq $Server) {
      Write-Info 'Already set.'
    } else {
      Invoke-RegAsAdmin @('add', "HKLM\$PolicyKey", '/v', 'LoginURL', '/t', 'REG_SZ', '/d', $Server, '/f', '/reg:64')
      if ((Get-LoginPolicy) -ne $Server) { throw "the login server setting didn't stick. Run the command again and click Yes, or ask $Admin." }
    }
    Write-Info "Tailscale now signs in at $Server."

    Write-Step 'Starting Tailscale'
    if (-not $NoOpen -and (Test-Path -LiteralPath $Gui) -and -not (Get-Process -Name 'tailscale-ipn' -ErrorAction SilentlyContinue)) {
      Start-Process -FilePath $Gui
    }
    if (-not (Wait-ForTailscale 120)) {
      throw "Tailscale didn't start. Open Tailscale from the Start menu, then run the command again."
    }
    Write-Info 'Tailscale is running.'

    Write-Step 'Signing in to the BacAlt network'
    Invoke-SignIn

    $status = Get-TailscaleStatus
    $name = [string]$status.Self.HostName
    $ip = (Invoke-Tailscale @('ip', '-4')) -split "`n" | Select-Object -First 1
    $start = '  '
    if (-not $Nested) {
      Write-Host ''
      $start = 'Done. '
    }
    if ($name -and $ip) {
      Write-Host "${start}This PC is on the BacAlt network as $name ($ip)." -ForegroundColor Green
    } else {
      Write-Host "${start}This PC is on the BacAlt network." -ForegroundColor Green
    }
    $account = Get-Account
    if ($account) { Write-Host "$(if ($Nested) { '  ' })Signed in as $account." }
  }

  function Invoke-Reset {
    Write-Host 'Removing the BacAlt login server setting from Tailscale...'
    if (Get-LoginPolicy) {
      Invoke-RegAsAdmin @('delete', "HKLM\$PolicyKey", '/v', 'LoginURL', '/f', '/reg:64')
      if (Get-LoginPolicy) { throw "couldn't remove the setting. Run the command again and click Yes, or ask $Admin." }
    }
    Write-Host ''
    Write-Host 'Done. Tailscale signs in at its own server again.' -ForegroundColor Green
    Write-Host 'Your BacAlt account stays in the Tailscale menu. To remove it, pick it there and click Log out.'
  }

  $failed = $false
  try {
    if ($Server -notmatch '^https://') { throw "the login server must start with https:// (got '$Server')." }
    switch ($Mode) {
      'setup' { Invoke-Setup }
      'reset' { Invoke-Reset }
      'connected' { if (Test-ConnectedHere) { Get-Account } else { $failed = $true } }
      default { throw "unknown command '$Mode'. Use setup, reset or connected." }
    }
  } catch {
    $failed = $true
    Write-Host ''
    $label = if ($Nested) { 'Not connected yet' } else { 'Setup stopped' }
    Write-Host "${label}: $($_.Exception.Message)" -ForegroundColor Red
  }
  # Only exit when running from a file. Under Invoke-Expression, exit would
  # close the user's PowerShell window.
  if ($PSCommandPath -and $failed) { exit $State.ExitCode }
} @args
