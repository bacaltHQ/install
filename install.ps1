# Installs the BacAlt skills on Windows and keeps them up to date.
#
# To install, repair or sign in again, paste this into PowerShell:
#
#   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://raw.githubusercontent.com/bacaltHQ/install/main/install.ps1 | iex
#
# After that, %USERPROFILE%\.bacalt\install.ps1 takes one of these commands:
#
#   setup      Same as the line above.
#   update     Download new skills and a new installer, then relink. The hourly task runs this.
#   uninstall  Remove the skills, the hourly task and %USERPROFILE%\.bacalt.
#
# Everything lives in %USERPROFILE%\.bacalt:
#
#   bin\gh.exe    The GitHub CLI, downloaded only when gh isn't installed. It signs
#                 in through the browser and keeps the sign-in in Credential Manager.
#   skills\       The latest snapshot of the private bacaltHQ/skills repo.
#   install.ps1   This script, refreshed from GitHub on every update.
#
# Each folder in .bacalt\skills\skills is linked, as a directory junction, into
# %USERPROFILE%\.claude\skills (Claude Code) and %USERPROFILE%\.agents\skills
# (Codex), which T3 Code reads. A scheduled task runs update every hour and at
# sign-in. No step needs admin rights or git.
#
# This script runs two ways: piped into Invoke-Expression, where it has no file
# and must never call exit, and as a file from the scheduled task.
#
# test\test.ps1 sets BACALT_SKILLS_HOME, BACALT_SKILLS_ARCHIVE_DIR,
# BACALT_INSTALLER_URL, BACALT_SKILLS_NO_SCHEDULE, BACALT_SKILLS_REPO and
# BACALT_GH_DOWNLOAD.
#
# Keep this file ASCII only: Windows PowerShell 5.1 reads files as ANSI.

& {
  $Mode = if ($args.Count -gt 0) { [string]$args[0] } else { 'setup' }

  $InstallerUrl = if ($env:BACALT_INSTALLER_URL) { $env:BACALT_INSTALLER_URL } else { 'https://raw.githubusercontent.com/bacaltHQ/install/main/install.ps1' }
  $SkillsRepo = if ($env:BACALT_SKILLS_REPO) { $env:BACALT_SKILLS_REPO } else { 'bacaltHQ/skills' }
  $ArchiveDir = $env:BACALT_SKILLS_ARCHIVE_DIR
  $UserHome = if ($env:BACALT_SKILLS_HOME) { $env:BACALT_SKILLS_HOME } else { $HOME }
  $Branch = 'main'
  $GhFallbackVersion = '2.108.0'

  $Base = Join-Path $UserHome '.bacalt'
  $Self = Join-Path $Base 'install.ps1'
  $Snapshot = Join-Path $Base 'skills'
  $SkillsDir = Join-Path $Snapshot 'skills'
  $ShaFile = Join-Path $Snapshot '.bacalt-sha'
  $Bin = Join-Path $Base 'bin'
  $TaskName = 'BacAlt skills update'
  $LogFile = Join-Path $Base 'update.log'
  $Targets = @(
    (Join-Path $UserHome '.claude\skills'),
    (Join-Path $UserHome '.agents\skills')
  )

  # Shared state. A hashtable, so functions can write to it without scope tricks.
  $State = @{ Output = ''; Background = ($Mode -eq 'update') }

  $ProgressPreference = 'SilentlyContinue'
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

  function Write-Note([string]$Message) {
    if ($State.Background) {
      New-Item -ItemType Directory -Force -Path $Base | Out-Null
      Add-Content -LiteralPath $LogFile -Value ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
    } else {
      Write-Host $Message
    }
  }

  # Runs a program and returns $true when it succeeds. Its output, stderr
  # included, goes to $State.Output instead of being thrown as errors.
  function Invoke-Native([string]$Exe, [string[]]$ArgList) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $output = & $Exe @ArgList 2>&1 | ForEach-Object { "$_" }
      $State.Output = ($output -join "`n").Trim()
      return ($LASTEXITCODE -eq 0)
    } catch {
      $State.Output = $_.Exception.Message
      return $false
    } finally {
      $ErrorActionPreference = $previous
    }
  }

  function New-TempDir([string]$Prefix) {
    New-Item -ItemType Directory -Force -Path $Base | Out-Null
    $path = Join-Path $Base ($Prefix + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $path | Out-Null
    return $path
  }

  function Get-Gh {
    $local = Join-Path $Bin 'gh.exe'
    if (Test-Path -LiteralPath $local) { return $local }
    $cmd = Get-Command gh -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
  }

  # Downloads the GitHub CLI into .bacalt\bin.
  function Install-Gh {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
    $version = $GhFallbackVersion
    try {
      $tag = (Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/cli/cli/releases/latest').tag_name
      if ($tag -match '^v(\d.*)$') { $version = $Matches[1] }
    } catch {
      # The fallback version works when GitHub's API rate limit is reached.
    }

    Write-Host "Downloading the GitHub CLI $version..."
    $tmp = New-TempDir '.gh.'
    try {
      $zip = Join-Path $tmp 'gh.zip'
      Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/cli/cli/releases/download/v$version/gh_${version}_windows_$arch.zip" -OutFile $zip
      Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
      $found = Get-ChildItem -LiteralPath $tmp -Recurse -Filter 'gh.exe' | Select-Object -First 1
      if (-not $found) { throw 'gh.exe is missing from the download.' }
      New-Item -ItemType Directory -Force -Path $Bin | Out-Null
      Copy-Item -LiteralPath $found.FullName -Destination (Join-Path $Bin 'gh.exe') -Force
    } finally {
      Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
  }

  function Confirm-Gh {
    if ($env:BACALT_GH_DOWNLOAD -or -not (Get-Gh)) {
      try {
        Install-Gh
      } catch {
        throw "couldn't download the GitHub CLI ($($_.Exception.Message)). Check your internet connection and run the command again."
      }
    }
    return (Get-Gh)
  }

  function Test-CanRead([string]$Gh) {
    return (Invoke-Native $Gh @('api', "repos/$SkillsRepo", '--silent'))
  }

  function Invoke-SignIn([string]$Gh) {
    Write-Host ''
    Write-Host 'Sign in to GitHub:'
    Write-Host '  1. Your browser opens the GitHub device page.'
    Write-Host '  2. The code shown below is already copied. Paste it there with Ctrl and V.'
    Write-Host '  3. Click Continue, then Authorize GitHub CLI.'
    Write-Host 'This window waits here until you are done.'
    Write-Host ''
    Start-Process 'https://github.com/login/device'
    # No console input, so gh prints the code and waits instead of asking questions.
    $empty = [System.IO.Path]::GetTempFileName()
    try {
      $argList = @('auth', 'login', '--hostname', 'github.com', '--git-protocol', 'https', '--web', '--clipboard')
      $process = Start-Process -FilePath $Gh -ArgumentList $argList -RedirectStandardInput $empty -NoNewWindow -Wait -PassThru
      return ($process.ExitCode -eq 0)
    } finally {
      Remove-Item -LiteralPath $empty -ErrorAction SilentlyContinue
    }
  }

  # Makes sure this PC's GitHub sign-in can read the skills repo.
  function Confirm-Access([string]$Gh) {
    if (Test-CanRead $Gh) { return }
    if (-not (Invoke-Native $Gh @('auth', 'status', '--hostname', 'github.com'))) {
      if (-not (Invoke-SignIn $Gh)) {
        throw "the GitHub sign-in didn't finish. Run the command again to retry."
      }
      if (Test-CanRead $Gh) { return }
    }
    $login = 'you signed in with'
    if (Invoke-Native $Gh @('api', 'user', '--jq', '.login')) { $login = $State.Output }
    throw (@(
        "the GitHub account $login can't open $SkillsRepo yet.",
        "  - If a bacaltHQ admin invited you, accept the invitation at https://github.com/orgs/bacaltHQ/invitation, then run the command again.",
        "  - If not, send your GitHub username to a bacaltHQ admin and ask for access.",
        "  - To sign in with a different account, run this, then the command again:",
        "      & `"$Gh`" auth logout --hostname github.com"
      ) -join "`n")
  }

  function Get-RemoteSha {
    if ($ArchiveDir) {
      $path = Join-Path $ArchiveDir 'sha'
      if (-not (Test-Path -LiteralPath $path)) { return $null }
      return (Get-Content -LiteralPath $path -Raw).Trim()
    }
    $gh = Get-Gh
    if (-not $gh) { return $null }
    if (Invoke-Native $gh @('api', "repos/$SkillsRepo/commits/$Branch", '--jq', '.sha')) { return $State.Output }
    return $null
  }

  function Get-CurrentSha {
    if (Test-Path -LiteralPath $ShaFile) { return (Get-Content -LiteralPath $ShaFile -Raw).Trim() }
    return ''
  }

  # Downloads the skills at commit $Sha and swaps them in for the current copy.
  function Install-Snapshot([string]$Sha) {
    $tmp = New-TempDir '.download.'
    try {
      $zip = Join-Path $tmp 'skills.zip'
      if ($ArchiveDir) {
        Copy-Item -LiteralPath (Join-Path $ArchiveDir 'skills.zip') -Destination $zip
      } else {
        if (-not (Invoke-Native (Get-Gh) @('auth', 'token', '--hostname', 'github.com'))) { throw 'not signed in to GitHub' }
        # GitHub answers with a redirect to a download link that carries its own token.
        $headers = @{ Authorization = "Bearer $($State.Output)"; Accept = 'application/vnd.github+json' }
        Invoke-WebRequest -UseBasicParsing -Uri "https://api.github.com/repos/$SkillsRepo/zipball/$Sha" -Headers $headers -OutFile $zip
      }
      $new = Join-Path $tmp 'new'
      Expand-Archive -LiteralPath $zip -DestinationPath $new -Force
      $top = Get-ChildItem -LiteralPath $new -Directory | Select-Object -First 1
      if (-not $top) { throw 'the download is empty' }
      Set-Content -LiteralPath (Join-Path $top.FullName '.bacalt-sha') -Value $Sha
      if (Test-Path -LiteralPath $Snapshot) {
        Move-Item -LiteralPath $Snapshot -Destination (Join-Path $tmp 'old')
      }
      Move-Item -LiteralPath $top.FullName -Destination $Snapshot
      return $true
    } catch {
      $State.Output = $_.Exception.Message
      return $false
    } finally {
      Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
  }

  # Saves the latest installer as .bacalt\install.ps1. Returns 'updated',
  # 'same' or 'failed'.
  function Save-Installer {
    New-Item -ItemType Directory -Force -Path $Base | Out-Null
    $tmp = Join-Path $Base ('.install.' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
    try {
      $uri = [uri]$InstallerUrl
      if ($uri.IsFile) {
        Copy-Item -LiteralPath $uri.LocalPath -Destination $tmp
      } else {
        Invoke-WebRequest -UseBasicParsing -Uri $InstallerUrl -OutFile $tmp
      }
      $tokens = $null
      $errors = $null
      [System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tokens, [ref]$errors) | Out-Null
      if ($errors) { return 'failed' }
      if ((Test-Path -LiteralPath $Self) -and ((Get-FileHash -LiteralPath $tmp).Hash -eq (Get-FileHash -LiteralPath $Self).Hash)) {
        return 'same'
      }
      Move-Item -LiteralPath $tmp -Destination $Self -Force
      return 'updated'
    } catch {
      return 'failed'
    } finally {
      Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
  }

  # Returns where a junction or symbolic link points, or $null for anything else.
  function Get-LinkTarget([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or -not $item.LinkType) { return $null }
    $target = [string](@($item.Target)[0])
    if ($target.StartsWith('\??\')) { $target = $target.Substring(4) }
    return $target.TrimEnd('\')
  }

  function Test-InsideSkillsDir([string]$Path) {
    return $Path -and $Path.StartsWith($SkillsDir + '\', [StringComparison]::OrdinalIgnoreCase)
  }

  # Removes a junction without touching the folder it points to.
  function Remove-Link([string]$Path) {
    [System.IO.Directory]::Delete($Path, $false)
  }

  function Get-RepoSkill {
    if (-not (Test-Path -LiteralPath $SkillsDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $SkillsDir -Directory |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'SKILL.md') })
  }

  # Adds a link for every skill, removes links to skills that left the repo and
  # leaves alone anything the user installed under the same name.
  function Sync-Link([switch]$ShowSkipped) {
    $skills = Get-RepoSkill
    foreach ($target in $Targets) {
      New-Item -ItemType Directory -Force -Path $target | Out-Null

      foreach ($entry in @(Get-ChildItem -LiteralPath $target -Force -ErrorAction SilentlyContinue)) {
        $dest = Get-LinkTarget $entry.FullName
        if ((Test-InsideSkillsDir $dest) -and -not (Test-Path -LiteralPath $dest)) {
          Remove-Link $entry.FullName
          Write-Note "Removed $($entry.Name) from $target"
        }
      }

      foreach ($skill in $skills) {
        $link = Join-Path $target $skill.Name
        $dest = Get-LinkTarget $link
        if ($dest -and ($dest -ieq $skill.FullName.TrimEnd('\'))) { continue }
        if ($dest -or (Test-Path -LiteralPath $link)) {
          if ($ShowSkipped) {
            Write-Note "Skipped $($skill.Name): you already have your own skill called $($skill.Name) in $target. Yours stays."
          }
          continue
        }
        New-Item -ItemType Junction -Path $link -Target $skill.FullName | Out-Null
        Write-Note "Added $($skill.Name) to $target"
      }
    }
  }

  function Get-InstalledName {
    $claude = $Targets[0]
    $names = foreach ($skill in Get-RepoSkill) {
      $dest = Get-LinkTarget (Join-Path $claude $skill.Name)
      if ($dest -and ($dest -ieq $skill.FullName.TrimEnd('\'))) { $skill.Name }
    }
    return (@($names) -join ', ')
  }

  function Register-UpdateTask {
    if ($env:BACALT_SKILLS_NO_SCHEDULE) { return }
    $psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Self`" update"

    # conhost --headless runs the task without opening a window, even when
    # Windows Terminal is the default terminal. It exists from Windows 10 1809.
    $conhost = Join-Path $env:WINDIR 'System32\conhost.exe'
    if ([Environment]::OSVersion.Version.Build -ge 17763 -and (Test-Path -LiteralPath $conhost)) {
      $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless powershell.exe $psArgs"
    } else {
      $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $psArgs
    }

    # A daily trigger that repeats every hour for the rest of the day, plus one
    # at sign-in. Runs missed while the PC was off or asleep start once it's back.
    $start = (Get-Date).Date
    $hourly = New-ScheduledTaskTrigger -Daily -At $start
    $repeat = New-ScheduledTaskTrigger -Once -At $start -RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Hours 23 -Minutes 59)
    $hourly.Repetition = $repeat.Repetition
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $atLogOn = New-ScheduledTaskTrigger -AtLogOn -User $user

    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($hourly, $atLogOn) -Settings $settings -Principal $principal -Description 'Downloads the latest BacAlt skills every hour.' -Force -ErrorAction Stop | Out-Null
  }

  function Invoke-Setup {
    Write-Host 'Installing the BacAlt skills...'
    New-Item -ItemType Directory -Force -Path $Base | Out-Null
    if (-not $ArchiveDir) {
      $gh = Confirm-Gh
      Confirm-Access $gh
    }

    $sha = Get-RemoteSha
    if (-not $sha) { throw "couldn't look up the latest skills. Check your internet connection and run the command again." }
    if ($sha -ne (Get-CurrentSha)) {
      Write-Host 'Downloading the skills...'
      if (-not (Install-Snapshot $sha)) {
        throw "couldn't download the skills ($($State.Output)). Check your internet connection and run the command again."
      }
    }

    if ((Save-Installer) -eq 'failed' -and -not (Test-Path -LiteralPath $Self)) {
      throw "couldn't save the installer for hourly updates. Run the command again."
    }

    Sync-Link -ShowSkipped

    $scheduled = $true
    try {
      Register-UpdateTask
    } catch {
      $scheduled = $false
      Write-Host ''
      Write-Host "WARNING: couldn't create the hourly update task: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    $names = Get-InstalledName
    Write-Host ''
    if ($names) {
      Write-Host "Done. Installed skills: $names" -ForegroundColor Green
    } else {
      Write-Host "Done. There are no skills yet. They arrive by themselves once they're added." -ForegroundColor Green
    }
    if ($scheduled) {
      Write-Host 'This PC checks for new and changed skills every hour.'
    }
    Write-Host 'Start a new thread in T3 Code to use them.'
  }

  function Invoke-Update {
    if ((Test-Path -LiteralPath $LogFile) -and (Get-Item -LiteralPath $LogFile).Length -gt 512KB) {
      Set-Content -LiteralPath $LogFile -Value (Get-Content -LiteralPath $LogFile -Tail 200)
    }

    if (-not $env:BACALT_REFRESHED -and (Save-Installer) -eq 'updated') {
      Write-Note 'Updated the installer'
      $env:BACALT_REFRESHED = '1'
      try {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Self update
      } finally {
        Remove-Item Env:BACALT_REFRESHED -ErrorAction SilentlyContinue
      }
      return
    }

    $sha = Get-RemoteSha
    if (-not $sha) {
      $gh = Get-Gh
      if (-not $ArchiveDir -and $gh -and -not (Invoke-Native $gh @('auth', 'status', '--hostname', 'github.com'))) {
        Write-Note 'Signed out of GitHub, so no updates. Run the install command again to sign in.'
      } else {
        Write-Note "Couldn't reach GitHub. Will try again in an hour."
      }
      Sync-Link
      return
    }
    if ($sha -ne (Get-CurrentSha)) {
      if (Install-Snapshot $sha) {
        Write-Note ('Updated the skills to ' + $sha.Substring(0, [Math]::Min(7, $sha.Length)))
      } else {
        Write-Note "Couldn't download the skills ($($State.Output)). Will try again in an hour."
      }
    }
    Sync-Link
  }

  function Invoke-Uninstall {
    if (-not $env:BACALT_SKILLS_NO_SCHEDULE) {
      Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    foreach ($target in $Targets) {
      foreach ($entry in @(Get-ChildItem -LiteralPath $target -Force -ErrorAction SilentlyContinue)) {
        if (Test-InsideSkillsDir (Get-LinkTarget $entry.FullName)) {
          Remove-Link $entry.FullName
          Write-Host "Removed $($entry.Name) from $target"
        }
      }
    }
    Remove-Item -Recurse -Force -LiteralPath $Base -ErrorAction SilentlyContinue
    Write-Host ''
    Write-Host 'The BacAlt skills and the hourly update are removed.'
  }

  $failed = $false
  try {
    switch ($Mode) {
      'setup' { Invoke-Setup }
      'update' { Invoke-Update }
      'uninstall' { Invoke-Uninstall }
      default { throw "unknown command '$Mode'. Use setup, update or uninstall." }
    }
  } catch {
    $failed = $true
    if ($State.Background) {
      Write-Note "Update failed: $($_.Exception.Message)"
    } else {
      Write-Host ''
      Write-Host "Setup stopped: $($_.Exception.Message)" -ForegroundColor Red
    }
  }
  # Only exit when running from a file. Under Invoke-Expression, exit would
  # close the user's PowerShell window.
  if ($PSCommandPath -and $failed) { exit 1 }
} @args
