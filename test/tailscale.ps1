# Tests tailscale.ps1 and the tailscale-windows-setup .reg files. Windows only.
#
#   powershell -ExecutionPolicy Bypass -File test\tailscale.ps1
#
# Tailscale itself is a fake. The LoginURL policy is real, in
# HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Tailscale, so this needs an admin
# PowerShell and runs only on a throwaway machine: it refuses to run unless CI
# is set, as it is on GitHub Actions.
#
# Keep this file ASCII only: Windows PowerShell 5.1 reads files as ANSI.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if (-not $env:CI) {
  Write-Host 'This test changes the Tailscale policy in the registry. Run it on CI only.'
  exit 1
}

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$Script = Join-Path $Root 'tailscale.ps1'
$Bundle = Join-Path $Root 'tailscale-windows-setup'
$TempBase = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$Tmp = Join-Path $TempBase ('bacalt-ts-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Tmp | Out-Null

$StateFile = Join-Path $Tmp 'state.txt'
$CallLog = Join-Path $Tmp 'calls.log'
$FailFlag = Join-Path $Tmp 'login-fails'
$Fake = Join-Path $Tmp 'tailscale.ps1'
$env:BACALT_TAILSCALE_CLI = $Fake
$env:BACALT_NO_OPEN = '1'
Remove-Item Env:BACALT_LOGIN_SERVER -ErrorAction SilentlyContinue
$Failed = $false

# The fake CLI keeps "state control-url" in state.txt.
$fakeBody = @'
$parts = (Get-Content -LiteralPath '__STATE__' -Raw).Trim() -split ' ', 2
$state = $parts[0]
$url = if ($parts.Count -gt 1) { $parts[1] } else { '' }
Add-Content -LiteralPath '__LOG__' -Value ($args -join ' ')
switch ($args[0]) {
  'status' {
    if ($state -eq 'down') { exit 1 }
    '{"BackendState": "' + $state + '", "Self": {"HostName": "test-host"}}'
  }
  'debug' { '{"ControlURL": "' + $url + '"}' }
  'ip' { '100.64.0.9' }
  'version' { '1.90.0' }
  'login' {
    $server = $args[1] -replace '^--login-server=', ''
    if (Test-Path -LiteralPath '__FAIL__') { exit 1 }
    'To authenticate, visit:'
    # Real tailscale writes to stderr, which reaches 5.1 as ErrorRecords.
    Write-Error -Exception ([System.Management.Automation.RemoteException]::new('')) -ErrorAction Continue
    "`t$server/register/abc"
    Set-Content -LiteralPath '__STATE__' -Value "Running $server"
    Write-Error -Exception ([System.Management.Automation.RemoteException]::new('Success.')) -ErrorAction Continue
  }
}
exit 0
'@
$fakeBody = $fakeBody.Replace('__STATE__', $StateFile).Replace('__LOG__', $CallLog).Replace('__FAIL__', $FailFlag)
Set-Content -LiteralPath $Fake -Value $fakeBody -Encoding ASCII

function Pass([string]$Name) { Write-Host "ok    $Name" }
function Fail([string]$Name) { Write-Host "FAIL  $Name"; $script:Failed = $true }
function Check([string]$Name, [scriptblock]$Test) {
  $ok = $false
  try { $ok = [bool](& $Test) } catch { $ok = $false }
  if ($ok) { Pass $Name } else { Fail $Name }
}
function Get-Policy {
  $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
  $key = $root.OpenSubKey('SOFTWARE\Policies\Tailscale')
  if (-not $key) { return '' }
  return [string]$key.GetValue('LoginURL', '')
}
function Reset-Fake([string]$Value) {
  Set-Content -LiteralPath $StateFile -Value $Value
  Remove-Item -LiteralPath $CallLog, $FailFlag -ErrorAction SilentlyContinue
}
function Called([string]$Text) {
  (Test-Path -LiteralPath $CallLog) -and ((Get-Content -LiteralPath $CallLog -Raw).Contains($Text))
}
# Runs tailscale.ps1 as a file in a new Windows PowerShell and keeps its output.
function Invoke-Script([string[]]$ArgList) {
  $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $Script @ArgList 2>&1 | ForEach-Object { "$_" }
  $script:Output = ($out -join "`n")
  return ($LASTEXITCODE -eq 0)
}
# Runs it the way the README does, piped into Invoke-Expression.
function Invoke-Piped {
  $command = "Get-Content -Raw -LiteralPath '$Script' | Invoke-Expression"
  $out = & powershell -NoProfile -ExecutionPolicy Bypass -Command $command 2>&1 | ForEach-Object { "$_" }
  $script:Output = ($out -join "`n")
  return ($LASTEXITCODE -eq 0)
}
function Said([string]$Text) { $script:Output.Contains($Text) }

# From here on, stderr from reg.exe and powershell.exe is output, not an error.
$ErrorActionPreference = 'Continue'

try {
  Write-Host '== the .reg files'
  & reg.exe delete 'HKLM\SOFTWARE\Policies\Tailscale' /v LoginURL /f /reg:64 2>&1 | Out-Null
  & reg.exe import (Join-Path $Bundle 'Setup-Tailscale-Server.reg') /reg:64 2>&1 | Out-Null
  Check 'Setup-Tailscale-Server.reg imports' { $LASTEXITCODE -eq 0 }
  Check 'it sets LoginURL' { (Get-Policy) -eq 'https://hs.bacalt.ai' }
  $kind = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Tailscale').LoginURL.GetType().Name
  Check 'LoginURL is a string (REG_SZ)' { $kind -eq 'String' }
  & reg.exe import (Join-Path $Bundle 'Reset-Tailscale-Server.reg') /reg:64 2>&1 | Out-Null
  Check 'Reset-Tailscale-Server.reg imports' { $LASTEXITCODE -eq 0 }
  Check 'it removes LoginURL' { (Get-Policy) -eq '' }

  Write-Host '== setup on a fresh install'
  Reset-Fake 'NeedsLogin'
  Check 'setup succeeds' { Invoke-Script @() }
  Check 'it shows each step' { Said '[4/4] Signing in to the BacAlt network' }
  Check 'it sets LoginURL' { (Get-Policy) -eq 'https://hs.bacalt.ai' }
  Check 'it signs in at hs.bacalt.ai' { Called 'login --login-server=https://hs.bacalt.ai --timeout=15m' }
  Check 'it shows the sign-in link' { Said 'https://hs.bacalt.ai/register/abc' }
  Check 'it shows sign-in text from stderr' { Said 'Success.' }
  Check "it doesn't print RemoteException" { -not (Said 'RemoteException') }
  Check 'it reports the machine name and address' { Said 'Done. This PC is on the BacAlt network as test-host (100.64.0.9).' }

  Write-Host '== setup again'
  Remove-Item -LiteralPath $CallLog -ErrorAction SilentlyContinue
  Check 'setup succeeds' { Invoke-Script @() }
  Check 'it sees the setting is there' { Said 'Already set.' }
  Check "it sees it's already signed in" { Said 'Already signed in to https://hs.bacalt.ai' }
  Check "it doesn't sign in twice" { -not (Called 'login') }

  Write-Host '== setup while signed in to another network'
  Reset-Fake 'Running https://controlplane.tailscale.com'
  Check 'setup succeeds' { Invoke-Script @() }
  Check 'it says the other account stays' { Said 'Tailscale is signed in to another network (https://controlplane.tailscale.com).' }
  Check 'it adds the BacAlt account' { Called 'login --login-server=https://hs.bacalt.ai' }

  Write-Host '== setup with another server'
  Reset-Fake 'NeedsLogin'
  Check 'setup succeeds' { Invoke-Script @('setup', 'https://hs.example.com/') }
  Check 'it drops the trailing slash' { Called 'login --login-server=https://hs.example.com --timeout' }
  Check 'it saves the other server' { (Get-Policy) -eq 'https://hs.example.com' }

  Write-Host '== failures'
  Reset-Fake 'NeedsLogin'
  Set-Content -LiteralPath $FailFlag -Value 'x'
  Check 'a failed sign-in fails setup' { -not (Invoke-Script @()) }
  Check 'it says how to retry' { Said "Setup stopped: signing in didn't finish." }
  Check 'a non-https server is refused' { -not (Invoke-Script @('setup', 'http://hs.example.com')) }
  Check 'an unknown command is refused' { -not (Invoke-Script @('install')) }

  Write-Host '== piped into Invoke-Expression, like the README command'
  Reset-Fake 'NeedsLogin'
  Check 'setup succeeds from a pipe' { Invoke-Piped }
  Check 'it finishes' { Said 'Done. This PC is on the BacAlt network' }
  Check 'it puts back hs.bacalt.ai' { (Get-Policy) -eq 'https://hs.bacalt.ai' }

  Write-Host '== reset'
  Check 'reset succeeds' { Invoke-Script @('reset') }
  Check 'it removes LoginURL' { (Get-Policy) -eq '' }
  Check 'reset again succeeds' { Invoke-Script @('reset') }
} finally {
  & reg.exe delete 'HKLM\SOFTWARE\Policies\Tailscale' /v LoginURL /f /reg:64 2>&1 | Out-Null
  Remove-Item -Recurse -Force -LiteralPath $Tmp -ErrorAction SilentlyContinue
}

Write-Host ''
if ($Failed) {
  Write-Host 'Some tests failed.'
  exit 1
}
Write-Host 'All tests passed.'
# The cleanup's reg.exe delete fails when LoginURL is already gone, and
# GitHub Actions would report its exit code as the test's.
exit 0
