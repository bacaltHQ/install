# Installs the BacAlt skills and tools on Windows and keeps them up to date.
#
# To install, repair or sign in again, paste this into PowerShell:
#
#   [Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://raw.githubusercontent.com/bacaltHQ/install/main/install.ps1 | iex
#
# After that, %USERPROFILE%\.bacalt\install.ps1 takes one of these commands:
#
#   setup      Same as the line above.
#   update     Download a new installer and a new snapshot, relink the skills
#              and update the tools. The hourly task and `bacalt update` run this.
#   uninstall  Remove the skills, the tools, the hourly task and %USERPROFILE%\.bacalt.
#
# Everything lives in %USERPROFILE%\.bacalt:
#
#   bin\gh.exe    The GitHub CLI, downloaded only when gh isn't installed. It signs
#                 in through the browser and keeps the sign-in in Credential Manager.
#   tooling\      The latest snapshot of the private bacaltHQ/tooling repo.
#   runtime\      Node.js for the tools, downloaded only when the one on PATH is
#                 too old, and checked against nodejs.org's checksums.
#   install.ps1   This script, refreshed from GitHub on every update.
#
# Each folder in .bacalt\tooling\skills is linked, as a directory junction, into
# %USERPROFILE%\.claude\skills (Claude Code) and %USERPROFILE%\.agents\skills
# (Codex), which T3 Code reads. Setup then runs Fair Share's setup.ps1, which
# installs Claude Code, Codex and the Antigravity CLI if they're missing and
# connects them to the BacAlt team proxy with the person's team key. Then the
# snapshot's scripts\tools\main.mjs installs and checks the tools listed in its
# tools\tools.json. A scheduled task runs update every hour and at sign-in. No
# step needs git. Only one needs admin rights: setup installs the Microsoft
# Visual C++ runtime if it's missing, and Windows asks for permission once.
#
# This script runs two ways: piped into Invoke-Expression, where it has no file
# and must never call exit, and as a file from the scheduled task.
#
# test\test.ps1 sets BACALT_HOME, BACALT_ARCHIVE_DIR, BACALT_INSTALLER_URL,
# BACALT_REPO, BACALT_NO_SCHEDULE, BACALT_GH_DOWNLOAD, BACALT_IGNORE_SYSTEM_NODE,
# FAIRSHARE_URL, FAIRSHARE_KEY and BACALT_FAIRSHARE_SCRIPTS, which serves
# setup.ps1 from somewhere else. BACALT_SKIP_TOOLS=1 installs the skills without
# the tools, and BACALT_SKIP_FAIRSHARE=1 without the team proxy.
#
# Keep this file ASCII only: Windows PowerShell 5.1 reads files as ANSI.

& {
  $Mode = if ($args.Count -gt 0) { [string]$args[0] } else { 'setup' }
  # The scheduled task runs `update background`. A person or agent running
  # `bacalt update` sees the output instead of the log file getting it.
  $InBackground = ($args.Count -gt 1 -and [string]$args[1] -eq 'background')

  $InstallerUrl = if ($env:BACALT_INSTALLER_URL) { $env:BACALT_INSTALLER_URL } else { 'https://raw.githubusercontent.com/bacaltHQ/install/main/install.ps1' }
  $Repo = if ($env:BACALT_REPO) { $env:BACALT_REPO } else { 'bacaltHQ/tooling' }
  $ArchiveDir = $env:BACALT_ARCHIVE_DIR
  $UserHome = if ($env:BACALT_HOME) { $env:BACALT_HOME } else { $HOME }
  $Branch = 'main'
  $GhFallbackVersion = '2.108.0'

  $Base = Join-Path $UserHome '.bacalt'
  $Self = Join-Path $Base 'install.ps1'
  $Snapshot = Join-Path $Base 'tooling'
  $SkillsDir = Join-Path $Snapshot 'skills'
  $ShaFile = Join-Path $Snapshot '.bacalt-sha'
  $Bin = Join-Path $Base 'bin'
  $Runtime = Join-Path $Base 'runtime'
  $TaskName = 'BacAlt tooling update'
  $OldTaskName = 'BacAlt skills update'
  $LogFile = Join-Path $Base 'update.log'
  $Targets = @(
    (Join-Path $UserHome '.claude\skills'),
    (Join-Path $UserHome '.agents\skills')
  )
  # The BacAlt team proxy, which runs Fair Share. It's on the BacAlt network only.
  $Proxy = if ($env:FAIRSHARE_URL) { $env:FAIRSHARE_URL } else { 'https://proxy.tail.bacalt.ai' }
  $Proxy = $Proxy.TrimEnd('/')
  $FsDir = Join-Path $UserHome '.config\fairshare'
  $FsScriptsFile = Join-Path $Base 'fairshare-scripts'
  $FsT3File = Join-Path $Base 'fairshare-t3'
  # Fair Share's setup.ps1 looks in %USERPROFILE%\.t3, and Windows PowerShell's
  # $HOME can point somewhere else. BACALT_HOME is for the tests.
  $T3Base = if ($env:BACALT_HOME) { $env:BACALT_HOME } elseif ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
  $T3Home = if ($env:T3CODE_HOME) { $env:T3CODE_HOME } else { Join-Path $T3Base '.t3' }
  $FsScriptsPattern = '^https://raw\.githubusercontent\.com/isinghmitesh/cli-proxy-plugins/fairshare-v[0-9]+\.[0-9]+\.[0-9]+/fairshare/$'

  # Shared state. A hashtable, so functions can write to it without scope tricks.
  $State = @{
    Output = ''; Background = ($Mode -eq 'update' -and $InBackground)
    TeamKey = ''; FsUrl = $Proxy; FsAgyModel = ''; FsAgyModels = ''
  }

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
    return (Invoke-Native $Gh @('api', "repos/$Repo", '--silent'))
  }

  function Invoke-SignIn([string]$Gh) {
    # An older gh already on the PC may lack either flag, and stops at one it
    # doesn't know.
    $null = Invoke-Native $Gh @('auth', 'login', '--help')
    $help = $State.Output
    Write-Host ''
    Write-Host 'Sign in to GitHub:'
    Write-Host '  1. Your browser opens the GitHub device page.'
    if ($help -match '--clipboard') {
      Write-Host '  2. The code shown below is already copied. Paste it there with Ctrl and V.'
    } else {
      Write-Host '  2. Type the code shown below there.'
    }
    Write-Host '  3. Click Continue, then Authorize GitHub CLI.'
    Write-Host 'This window waits here until you are done.'
    Write-Host ''
    Start-Process 'https://github.com/login/device'
    # No console input, so gh prints the code and waits instead of asking questions.
    $empty = [System.IO.Path]::GetTempFileName()
    try {
      $argList = @('auth', 'login', '--hostname', 'github.com', '--git-protocol', 'https', '--web')
      if ($help -match '--clipboard') { $argList += '--clipboard' }
      # Since gh 2.108 a new sign-in expires after 8 hours unless gh renews it.
      # When a renewal fails, the hourly updates stop until the person signs in
      # again.
      if ($help -match '--no-expiring') { $argList += '--no-expiring' }
      $process = Start-Process -FilePath $Gh -ArgumentList $argList -RedirectStandardInput $empty -NoNewWindow -Wait -PassThru
      return ($process.ExitCode -eq 0)
    } finally {
      Remove-Item -LiteralPath $empty -ErrorAction SilentlyContinue
    }
  }

  # Whether the GitHub sign-in is the kind gh has to renew every 8 hours.
  function Test-SignInExpires([string]$Gh) {
    $null = Invoke-Native $Gh @('auth', 'status', '--active', '--hostname', 'github.com')
    return ($State.Output -match 'Expiring token')
  }

  # Makes sure this PC's GitHub sign-in can read the tooling repo.
  function Confirm-Access([string]$Gh) {
    if (Test-CanRead $Gh) {
      if (-not (Test-SignInExpires $Gh)) { return }
      Write-Host ''
      Write-Host "This PC's GitHub sign-in expires after 8 hours, which can stop the hourly updates. Sign in once more to get one that doesn't expire."
      if (-not (Invoke-SignIn $Gh)) {
        Write-Host "WARNING: the new GitHub sign-in didn't finish, so the old one stays. Run the command again to retry." -ForegroundColor Yellow
        return
      }
      if (Test-CanRead $Gh) { return }
    }
    if (-not (Invoke-Native $Gh @('auth', 'status', '--hostname', 'github.com'))) {
      if (-not (Invoke-SignIn $Gh)) {
        throw "the GitHub sign-in didn't finish. Run the command again to retry."
      }
      if (Test-CanRead $Gh) { return }
    }
    $login = 'you signed in with'
    if (Invoke-Native $Gh @('api', 'user', '--jq', '.login')) { $login = $State.Output }
    throw (@(
        "the GitHub account $login can't open $Repo yet.",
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
    if (Invoke-Native $gh @('api', "repos/$Repo/commits/$Branch", '--jq', '.sha')) { return $State.Output }
    return $null
  }

  function Get-CurrentSha {
    if (Test-Path -LiteralPath $ShaFile) { return (Get-Content -LiteralPath $ShaFile -Raw).Trim() }
    return ''
  }

  # The token from `gh auth token`, from stdout only. For a token that expires,
  # gh 2.108 and later first writes a warning to stderr ("This token will
  # expire..."). Invoke-Native merges stderr into its output, and a header
  # holding that warning fails with "Specified value has invalid CRLF
  # characters". The warning comes back as an ErrorRecord and is dropped here:
  # with 2>$null, Windows PowerShell 5.1 still writes it to a transcript.
  function Get-GhToken {
    $gh = Get-Gh
    if (-not $gh) { return $null }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $lines = @(& $gh auth token --hostname github.com 2>&1 | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
      if ($LASTEXITCODE -ne 0) { return $null }
      return (@($lines | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\S+$' }) | Select-Object -Last 1)
    } catch {
      return $null
    } finally {
      $ErrorActionPreference = $previous
    }
  }

  # Whether the GitHub sign-in is gone, rather than GitHub out of reach.
  # `gh auth status` can't tell: offline, as in the seconds after a PC wakes
  # up, it calls a good sign-in invalid.
  function Test-SignedOut([string]$Gh) {
    if (-not (Get-GhToken)) { return $true }
    return (-not (Invoke-Native $Gh @('api', 'user', '--silent')) -and $State.Output -match 'HTTP 401')
  }

  # Downloads the repo at commit $Sha and swaps it in for the current snapshot.
  function Install-Snapshot([string]$Sha) {
    $tmp = New-TempDir '.download.'
    try {
      $zip = Join-Path $tmp 'snapshot.zip'
      if ($ArchiveDir) {
        Copy-Item -LiteralPath (Join-Path $ArchiveDir 'snapshot.zip') -Destination $zip
      } else {
        $token = Get-GhToken
        if (-not $token) { throw 'not signed in to GitHub' }
        # GitHub answers with a redirect to a download link that carries its own token.
        $headers = @{ Authorization = "Bearer $token"; Accept = 'application/vnd.github+json' }
        Invoke-WebRequest -UseBasicParsing -Uri "https://api.github.com/repos/$Repo/zipball/$Sha" -Headers $headers -OutFile $zip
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

  # True for a link this installer made, including ones into the first
  # version's snapshot in .bacalt\skills.
  function Test-OurLink([string]$Path) {
    return $Path -and $Path.StartsWith($Base + '\', [StringComparison]::OrdinalIgnoreCase)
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
        # A link into the first version's snapshot stays until this version's
        # snapshot exists, so an offline PC keeps its skills.
        $replaced = (Test-Path -LiteralPath $ShaFile) -and -not (Test-InsideSkillsDir $dest)
        if ((Test-OurLink $dest) -and ($replaced -or -not (Test-Path -LiteralPath $dest))) {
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

  function Test-NodeVersion([string]$Path, [string]$Minimum) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
    try {
      $text = (& $Path --version 2>$null | Out-String).Trim().TrimStart('v')
      return ([version]$text -ge [version]$Minimum)
    } catch {
      return $false
    }
  }

  # Returns a node.exe the tools can use: the one on PATH when it's new enough,
  # otherwise the pinned version downloaded into .bacalt\runtime.
  function Get-ToolsNode {
    $spec = Get-Content -Raw -LiteralPath (Join-Path $Snapshot 'tools\node.json') | ConvertFrom-Json
    $system = Get-Command node -ErrorAction SilentlyContinue
    if (-not $env:BACALT_IGNORE_SYSTEM_NODE -and $system -and (Test-NodeVersion $system.Source $spec.minimum)) { return $system.Source }

    $node = Join-Path $Runtime 'node\node.exe'
    if ((Test-Path -LiteralPath $node) -and ((& $node --version 2>$null) -eq "v$($spec.version)")) { return $node }

    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $name = "node-v$($spec.version)-win-$arch"
    $url = "https://nodejs.org/dist/v$($spec.version)"
    Write-Note "Downloading Node.js $($spec.version), which the tools need..."
    $work = New-TempDir '.node.'
    try {
      $zip = Join-Path $work "$name.zip"
      Invoke-WebRequest -UseBasicParsing -Uri "$url/$name.zip" -OutFile $zip
      $sums = (Invoke-WebRequest -UseBasicParsing -Uri "$url/SHASUMS256.txt").Content
      if ($sums -is [byte[]]) { $sums = [Text.Encoding]::ASCII.GetString($sums) }
      $line = @($sums -split "`n" | Where-Object { $_ -match "\s$([regex]::Escape($name)).zip\s*$" })[0]
      $expected = if ($line) { ($line -split '\s+')[0] } else { '' }
      $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash
      if (-not $expected -or ($expected -ne $actual.ToLower())) {
        Write-Note 'The Node.js download failed its checksum check, so it was not installed.'
        return $null
      }
      New-Item -ItemType Directory -Force -Path $Runtime | Out-Null
      $tar = Join-Path $env:WINDIR 'System32\tar.exe'
      $unpackedOk = $true
      if (Test-Path -LiteralPath $tar) {
        & $tar -xf $zip -C $Runtime
        $unpackedOk = ($LASTEXITCODE -eq 0)
      } else {
        Expand-Archive -LiteralPath $zip -DestinationPath $Runtime -Force
      }
      # The junction moves only to a Node.js that unpacked fully and runs, so a
      # failed download never replaces a working one.
      $unpacked = Join-Path $Runtime "$name\node.exe"
      if (-not $unpackedOk -or -not (Test-Path -LiteralPath $unpacked) -or ((& $unpacked --version 2>$null) -ne "v$($spec.version)")) {
        Remove-Item -Recurse -Force -LiteralPath (Join-Path $Runtime $name) -ErrorAction SilentlyContinue
        Write-Note "Couldn't unpack Node.js $($spec.version)."
        return $null
      }
      $link = Join-Path $Runtime 'node'
      if (Get-LinkTarget $link) { Remove-Link $link } elseif (Test-Path -LiteralPath $link) { Remove-Item -Recurse -Force -LiteralPath $link }
      New-Item -ItemType Junction -Path $link -Target (Join-Path $Runtime $name) | Out-Null
      return $node
    } catch {
      Write-Note "Couldn't download Node.js from nodejs.org: $($_.Exception.Message)"
      return $null
    } finally {
      Remove-Item -Recurse -Force -LiteralPath $work -ErrorAction SilentlyContinue
    }
  }

  # True when the Microsoft Visual C++ runtime (2015 to 2022, x64) is installed.
  # rtk and markitdown need it, and a fresh Windows doesn't have it. The registry key is
  # the check Microsoft documents for the redistributable.
  function Test-VcRuntime {
    foreach ($key in @('HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\X64',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\X64')) {
      $item = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
      if ($item -and $item.Installed -eq 1) { return $true }
    }
    return $false
  }

  # Installs the Visual C++ runtime if it's missing. It needs admin rights, so
  # Windows asks once. If the person says no, setup goes on and the tools check
  # reports that rtk and markitdown can't run. Only setup calls this, never the hourly task.
  function Install-VcRuntime {
    if ($ArchiveDir -or $env:BACALT_SKIP_TOOLS -or (Test-VcRuntime)) { return }
    Write-Host ''
    Write-Host 'Two of the tools, rtk and markitdown, need the Microsoft Visual C++ runtime,'
    Write-Host "which this PC doesn't have yet. Windows asks for permission to install it: click Yes."
    $tmp = New-TempDir '.vcredist.'
    try {
      $exe = Join-Path $tmp 'vc_redist.x64.exe'
      Invoke-WebRequest -UseBasicParsing -Uri 'https://aka.ms/vs/17/release/vc_redist.x64.exe' -OutFile $exe
      $signature = Get-AuthenticodeSignature -LiteralPath $exe
      if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "the download isn't signed by Microsoft"
      }
      $process = Start-Process -FilePath $exe -ArgumentList '/install /quiet /norestart' -Verb RunAs -Wait -PassThru
      # 1638 means a newer version is already installed. 3010 means it works
      # after the next restart.
      if (@(0, 1638, 3010) -notcontains $process.ExitCode) { throw "the installer stopped with code $($process.ExitCode)" }
      Write-Host 'Installed the Microsoft Visual C++ runtime.'
    } catch {
      $reason = $_.Exception.Message
      if ($_.Exception -is [ComponentModel.Win32Exception] -and $_.Exception.NativeErrorCode -eq 1223) { $reason = 'permission was declined' }
      Write-Host "WARNING: couldn't install the Microsoft Visual C++ runtime ($reason), so rtk and markitdown stay off. Everything else works. To try again, run the install command again." -ForegroundColor Yellow
    } finally {
      Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
  }

  # Runs the snapshot's scripts\tools\main.mjs: update, repair, check or remove.
  function Invoke-Tools([string]$Command) {
    if ($env:BACALT_SKIP_TOOLS) { return $true }
    $main = Join-Path $Snapshot 'scripts\tools\main.mjs'
    if (-not (Test-Path -LiteralPath $main)) { return $true }
    $node = Get-ToolsNode
    if (-not $node) {
      Write-Note 'WARNING: the BacAlt tools need Node.js, and setup could not install it.'
      return $false
    }
    $savedNode = $env:BACALT_NODE
    $savedInstaller = $env:BACALT_INSTALLER
    $env:BACALT_NODE = $node
    $env:BACALT_INSTALLER = $Self
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      if ($State.Background) {
        # main.mjs adds its own timestamps when it isn't writing to a console.
        & $node $main $Command 2>&1 | ForEach-Object { Add-Content -LiteralPath $LogFile -Value "$_" }
        return ($LASTEXITCODE -eq 0)
      }
      # Start-Process keeps main.mjs on this console, so its output shows as it
      # runs and none of it becomes this function's return value.
      $process = Start-Process -FilePath $node -ArgumentList "`"$main`" $Command" -NoNewWindow -Wait -PassThru
      return ($process.ExitCode -eq 0)
    } finally {
      $ErrorActionPreference = $previous
      $env:BACALT_NODE = $savedNode
      $env:BACALT_INSTALLER = $savedInstaller
    }
  }

  # The first version of this installer kept its snapshot in .bacalt\skills and
  # ran a task called "BacAlt skills update". Sync-Link re-points the links;
  # this removes the rest. The old task goes only during setup, because the
  # hourly update may be running as that task, and it runs this same script.
  function Remove-OldLayout([switch]$Setup) {
    $old = Join-Path $Base 'skills'
    if ((Test-Path -LiteralPath $ShaFile) -and (Test-Path -LiteralPath (Join-Path $old '.bacalt-sha'))) {
      Remove-Item -Recurse -Force -LiteralPath $old -ErrorAction SilentlyContinue
    }
    if ($Setup -and -not $env:BACALT_NO_SCHEDULE) {
      Unregister-ScheduledTask -TaskName $OldTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
  }

  # ---- The BacAlt team proxy ----
  # Fair Share's setup.ps1 connects Claude Code, Codex and the Antigravity CLI
  # to the team proxy. It installs any of them that's missing with the vendor's
  # own installer, and saves the person's team key in the FAIRSHARE_KEY user
  # variable. This part finds the key, asks the proxy which version of
  # setup.ps1 to run, and runs it. .bacalt\fairshare-scripts records that
  # version.

  # Sets $State.TeamKey: FAIRSHARE_KEY, the saved key, or with -Ask, one the
  # person pastes. It asks only in a console a person uses, never in the
  # hourly task or in tests.
  function Get-TeamKey([switch]$Ask) {
    $key = $env:FAIRSHARE_KEY
    if (-not $key) { $key = [Environment]::GetEnvironmentVariable('FAIRSHARE_KEY', 'User') }
    if (-not $key -and $Ask -and -not $State.Background -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
      Write-Host 'Paste your team key from a BacAlt admin and press Enter. It stays hidden.'
      Write-Host 'To skip this for now, press Enter alone.'
      $secure = Read-Host -AsSecureString 'Team key'
      $key = (New-Object System.Net.NetworkCredential('', $secure)).Password
    }
    $State.TeamKey = ([string]$key) -replace '\s', ''
  }

  # Returns the folder of setup scripts for the Fair Share version the proxy
  # runs, which the proxy's usage page names, or $null. Only Fair Share's own
  # release tags on GitHub count, so a changed page can't send this anywhere
  # else.
  function Get-FsScriptsUrl {
    try {
      $page = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 20 -Uri "$Proxy/v0/resource/plugins/fairshare/usage").Content
    } catch {
      return $null
    }
    if ($page -is [byte[]]) { $page = [Text.Encoding]::UTF8.GetString($page) }
    $m = [regex]::Match([string]$page, 'const SCRIPTS = "([^"]*)"')
    if ($m.Success -and $m.Groups[1].Value -cmatch $FsScriptsPattern) { return $m.Groups[1].Value }
    return $null
  }

  # Reads this person's settings from the proxy into $State, as the usage page
  # does. Returns 0, 2 when the proxy refuses the key, or 1 when it can't be
  # reached.
  function Get-FsSettings {
    $State.FsUrl = $Proxy
    $State.FsAgyModel = ''
    $State.FsAgyModels = ''
    try {
      $headers = @{ Authorization = "Bearer $($State.TeamKey)"; 'X-Fairshare-Usage' = '1' }
      $content = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 20 -Uri "$Proxy/v1/models" -Headers $headers).Content
    } catch {
      $response = $_.Exception.Response
      if ($response -and [int]$response.StatusCode -eq 401) { return 2 }
      return 1
    }
    if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
    $setup = $null
    try { $setup = (ConvertFrom-Json ([string]$content)).setup } catch { $setup = $null }
    if ($setup) {
      if ($setup.public_url) { $State.FsUrl = ([string]$setup.public_url).TrimEnd('/') }
      if ($setup.agy_model) { $State.FsAgyModel = [string]$setup.agy_model }
      if ($setup.agy_models) { $State.FsAgyModels = (@($setup.agy_models) -join ' ') }
    }
    return 0
  }

  # Downloads setup.ps1 from the scripts folder and runs it in its own
  # PowerShell, with -NoInstall or -Undo when given. The key and settings go in
  # FAIRSHARE_* variables, which setup.ps1 reads, so they stay off the command
  # line. setup.ps1 reports a failure in $LASTEXITCODE, not with exit, and
  # powershell -File would exit 0 then, so a -Command wrapper passes it on.
  function Invoke-FairShare([string]$Scripts, [string]$Switch = '') {
    $from = if ($env:BACALT_FAIRSHARE_SCRIPTS) { $env:BACALT_FAIRSHARE_SCRIPTS } else { $Scripts }
    New-Item -ItemType Directory -Force -Path $Base | Out-Null
    $script = Join-Path $Base ('.fairshare.' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
    try {
      $uri = [uri]($from + 'setup.ps1')
      if ($uri.IsFile) {
        Copy-Item -LiteralPath $uri.LocalPath -Destination $script
      } else {
        Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Uri $uri -OutFile $script
      }
    } catch {
      Remove-Item -LiteralPath $script -ErrorAction SilentlyContinue
      Write-Note "Couldn't download Fair Share's setup script from $Scripts"
      return $false
    }
    # FAIRSHARE_ENABLE_T3_ANTIGRAVITY turns Antigravity on in T3 Code, which
    # leaves it off by default. Fair Share versions before 0.14.0 ignore it.
    $vars = @{ FAIRSHARE_URL = $State.FsUrl; FAIRSHARE_KEY = $State.TeamKey; FAIRSHARE_AGY_MODEL = $State.FsAgyModel; FAIRSHARE_AGY_MODELS = $State.FsAgyModels; FAIRSHARE_ENABLE_T3_ANTIGRAVITY = '1' }
    $saved = @{}
    foreach ($name in $vars.Keys) {
      $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
      [Environment]::SetEnvironmentVariable($name, $vars[$name], 'Process')
    }
    $command = "`$global:LASTEXITCODE = 0; & '" + $script.Replace("'", "''") + "' $Switch; exit `$LASTEXITCODE"
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      if ($State.Background) {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command 2>&1 | ForEach-Object { Write-Note "$_" }
        return ($LASTEXITCODE -eq 0)
      }
      $process = Start-Process -FilePath 'powershell.exe' -ArgumentList "-NoProfile -ExecutionPolicy Bypass -Command `"$command`"" -NoNewWindow -Wait -PassThru
      return ($process.ExitCode -eq 0)
    } finally {
      $ErrorActionPreference = $previous
      foreach ($name in $vars.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
      Remove-Item -LiteralPath $script -ErrorAction SilentlyContinue
    }
  }

  # What Fair Share's setup found of T3 Code: 'none' before T3 Code has been
  # opened, then the Gemini models T3 Code has listed for Antigravity. Fair
  # Share sets up T3 Code's Antigravity only once T3 Code exists, and hides the
  # models the proxy doesn't serve only once T3 Code has listed them, so a
  # change here calls for another run. T3 Code rewrites that cache on every
  # check, with new times in it, so only the models count, read the way Fair
  # Share reads them.
  function Get-T3State {
    if (-not (Test-Path -LiteralPath (Join-Path $T3Home 'userdata'))) { return 'none' }
    $text = [string](Get-Content -LiteralPath (Join-Path $T3Home 'caches\antigravity.json') -Raw -ErrorAction SilentlyContinue)
    $models = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($m in [regex]::Matches($text, '"slug"\s*:\s*"(gemini-[A-Za-z0-9._-]*)"')) { [void]$models.Add($m.Groups[1].Value) }
    if ($models.Count -eq 0) { return 'models: none' }
    return 'models: ' + (@($models) -join ' ')
  }

  # The vendor installers add the agents to the user PATH, which this process
  # doesn't see yet. The tools step looks for them on PATH.
  function Update-ProcessPath {
    $all = @([Environment]::GetEnvironmentVariable('Path', 'User'), [Environment]::GetEnvironmentVariable('Path', 'Machine'), $env:Path) -join ';'
    $env:Path = (@($all -split ';' | Where-Object { $_ } | Select-Object -Unique) -join ';')
  }

  # Connects the agents to the team proxy during setup. When it can't, it says
  # why and returns $false, and setup goes on: the skills and tools don't need
  # it.
  function Connect-TeamProxy {
    if ($env:BACALT_SKIP_FAIRSHARE) { return $true }
    Write-Host ''
    Get-TeamKey -Ask
    if (-not $State.TeamKey) {
      Write-Host "Skipped connecting Claude Code, Codex and Antigravity to the BacAlt team proxy, because there's no team key. Run the command again once a BacAlt admin gives you one."
      return $false
    }
    if ($State.TeamKey -notmatch '^[A-Za-z0-9._-]+$') {
      Write-Host "WARNING: that doesn't look like a team key. Copy it again from the BacAlt admin's message, then run the command again." -ForegroundColor Yellow
      return $false
    }
    $status = Get-FsSettings
    if ($status -eq 2) {
      Write-Host "WARNING: the BacAlt team proxy didn't accept that team key. Check it with a BacAlt admin, then run the command again." -ForegroundColor Yellow
      return $false
    }
    if ($status -ne 0) {
      Write-Host "WARNING: couldn't reach the BacAlt team proxy at $Proxy. Connect this PC to the BacAlt network (step 1), then run the command again." -ForegroundColor Yellow
      return $false
    }
    $scripts = Get-FsScriptsUrl
    if (-not $scripts) {
      Write-Host "WARNING: the BacAlt team proxy didn't say which version of its setup to run. Run the command again later, or ask IT." -ForegroundColor Yellow
      return $false
    }
    Write-Host 'Connecting Claude Code, Codex and Antigravity to the BacAlt team proxy...'
    $t3 = Get-T3State
    $ok = Invoke-FairShare $scripts
    Update-ProcessPath
    if (-not $ok) {
      Write-Host 'WARNING: connecting to the BacAlt team proxy stopped. The reason is above. Run the command again, or ask IT.' -ForegroundColor Yellow
      return $false
    }
    Set-Content -LiteralPath $FsScriptsFile -Value $scripts
    Set-Content -LiteralPath $FsT3File -Value $t3
    if ($t3 -eq 'none') {
      Write-Host "T3 Code hasn't been opened on this PC yet, so Antigravity isn't set up in it. Open T3 Code once. The hourly update then sets it up."
    }
    return $true
  }

  # Runs Fair Share's setup again, installing nothing, once the proxy moves to
  # a new Fair Share version or Get-T3State changes. Every run backs up each
  # file it changes, so it doesn't run every hour.
  function Update-TeamProxy {
    if ($env:BACALT_SKIP_FAIRSHARE -or -not (Test-Path -LiteralPath $FsScriptsFile)) { return }
    Get-TeamKey
    if (-not $State.TeamKey) { return }
    $scripts = Get-FsScriptsUrl
    if (-not $scripts) { return }
    $t3 = Get-T3State
    # Quotes, not [string]: in Windows PowerShell 5.1 a [string] cast of a
    # missing file's output stays $null, and Trim() then throws. A PC set up
    # before fairshare-t3 existed doesn't have the file.
    $savedT3 = "$(Get-Content -LiteralPath $FsT3File -Raw -ErrorAction SilentlyContinue)".Trim()
    $savedScripts = "$(Get-Content -LiteralPath $FsScriptsFile -Raw)".Trim()
    if ($scripts -eq $savedScripts -and $t3 -ceq $savedT3) { return }
    if ((Get-FsSettings) -ne 0) { return }
    $tag = ($scripts.TrimEnd('/') -split '/')[-2]
    if (Invoke-FairShare $scripts '-NoInstall') {
      Set-Content -LiteralPath $FsScriptsFile -Value $scripts
      Set-Content -LiteralPath $FsT3File -Value $t3
      Write-Note "Updated the BacAlt team proxy setup to $tag"
    } else {
      Write-Note "Couldn't update the BacAlt team proxy setup to $tag. Will try again in an hour."
    }
  }

  # Removes what Fair Share's setup changed, if this installer ran it. The
  # agents stay installed. Uninstall stops when that fails, so .bacalt stays
  # for another try.
  function Disconnect-TeamProxy {
    if ($env:BACALT_SKIP_FAIRSHARE -or -not (Test-Path -LiteralPath $FsScriptsFile) -or -not (Test-Path -LiteralPath (Join-Path $FsDir 'setup-state'))) { return }
    $scripts = (Get-Content -LiteralPath $FsScriptsFile -Raw).Trim()
    if ($scripts -cnotmatch $FsScriptsPattern) { return }
    if (-not (Invoke-FairShare $scripts '-Undo')) {
      throw "couldn't disconnect the agents from the BacAlt team proxy, so $Base stays for another try. The reason is above. Run the uninstall command again, or ask IT."
    }
  }

  function Register-UpdateTask {
    if ($env:BACALT_NO_SCHEDULE) { return }
    $psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Self`" update background"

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

    try {
      Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($hourly, $atLogOn) -Settings $settings -Principal $principal -Description 'Downloads the latest BacAlt skills and tools every hour.' -Force -ErrorAction Stop | Out-Null
    } catch {
      # A setup run in PowerShell as administrator makes a task that a normal
      # setup can't change. If it's on, has its triggers and already runs this
      # same command, it stays.
      $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Select-Object -First 1
      $actions = @(if ($task) { $task.Actions })
      if ($task -and $task.State -ne 'Disabled' -and @($task.Triggers).Count -gt 0 -and $actions.Count -eq 1 -and $actions[0].Execute -eq $action.Execute -and $actions[0].Arguments -eq $action.Arguments) { return }
      throw
    }
  }

  function Invoke-Setup {
    Write-Host 'Installing the BacAlt skills and tools...'
    New-Item -ItemType Directory -Force -Path $Base | Out-Null
    if (-not $ArchiveDir) {
      $gh = Confirm-Gh
      Confirm-Access $gh
    }

    $sha = Get-RemoteSha
    if (-not $sha) { throw "couldn't look up the latest version. Check your internet connection and run the command again." }
    if ($sha -ne (Get-CurrentSha)) {
      Write-Host 'Downloading the skills and tools...'
      if (-not (Install-Snapshot $sha)) {
        throw "couldn't download the skills and tools ($($State.Output)). Check your internet connection and run the command again."
      }
    }

    if ((Save-Installer) -eq 'failed' -and -not (Test-Path -LiteralPath $Self)) {
      throw "couldn't save the installer for hourly updates. Run the command again."
    }

    Sync-Link -ShowSkipped
    Remove-OldLayout -Setup
    Install-VcRuntime
    # The team proxy step installs the agents, so it goes before the tools,
    # which need them.
    $proxyOk = Connect-TeamProxy
    $toolsOk = Invoke-Tools 'update'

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
    if (-not $toolsOk) {
      Write-Host "WARNING: some BacAlt tools didn't install. The reason is above. Run the command again, or run: bacalt repair" -ForegroundColor Yellow
    }
    if (-not $proxyOk) {
      Write-Host "WARNING: Claude Code, Codex and Antigravity aren't connected to the BacAlt team proxy. The reason is above." -ForegroundColor Yellow
    }
    if ($scheduled) {
      Write-Host 'This PC checks for new and changed skills and tools every hour.'
    }
    # T3 Code reads PATH and the agents' settings only when it starts, and
    # closing its last window quits it on Windows.
    Write-Host 'Close T3 Code, open it again, then start a new thread to use them.'
  }

  function Invoke-Update {
    if ((Test-Path -LiteralPath $LogFile) -and (Get-Item -LiteralPath $LogFile).Length -gt 512KB) {
      Set-Content -LiteralPath $LogFile -Value (Get-Content -LiteralPath $LogFile -Tail 200)
    }

    if (-not $env:BACALT_REFRESHED -and (Save-Installer) -eq 'updated') {
      Write-Note 'Updated the installer'
      $env:BACALT_REFRESHED = '1'
      try {
        if ($State.Background) {
          & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Self update background
        } else {
          & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Self update
        }
      } finally {
        Remove-Item Env:BACALT_REFRESHED -ErrorAction SilentlyContinue
      }
      return
    }

    $sha = Get-RemoteSha
    if (-not $sha) {
      $gh = Get-Gh
      if (-not $ArchiveDir -and $gh -and (Test-SignedOut $gh)) {
        Write-Note 'Signed out of GitHub, so no updates. Run the install command again to sign in.'
      } else {
        Write-Note "Couldn't reach GitHub. Will try again in an hour."
      }
      Sync-Link
      return
    }
    if ($sha -ne (Get-CurrentSha)) {
      if (Install-Snapshot $sha) {
        Write-Note ('Updated the skills and tools to ' + $sha.Substring(0, [Math]::Min(7, $sha.Length)))
      } else {
        Write-Note "Couldn't download the skills and tools ($($State.Output)). Will try again in an hour."
      }
    }
    Sync-Link
    Remove-OldLayout
    Invoke-Tools 'update' | Out-Null
    Update-TeamProxy
  }

  function Invoke-Uninstall {
    if (-not $env:BACALT_NO_SCHEDULE) {
      Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
      Unregister-ScheduledTask -TaskName $OldTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    if ((Test-Path -LiteralPath $Snapshot) -and -not (Invoke-Tools 'remove')) {
      throw "couldn't remove every tool, so $Base stays for another try. The reason is above. Run the uninstall command again, or ask IT."
    }
    Disconnect-TeamProxy
    foreach ($target in $Targets) {
      foreach ($entry in @(Get-ChildItem -LiteralPath $target -Force -ErrorAction SilentlyContinue)) {
        if (Test-OurLink (Get-LinkTarget $entry.FullName)) {
          Remove-Link $entry.FullName
          Write-Host "Removed $($entry.Name) from $target"
        }
      }
    }
    $nodeLink = Join-Path $Runtime 'node'
    if (Get-LinkTarget $nodeLink) { Remove-Link $nodeLink }
    Remove-Item -Recurse -Force -LiteralPath $Base -ErrorAction SilentlyContinue
    Write-Host ''
    Write-Host 'The BacAlt skills, tools and hourly update are removed.'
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
      $label = if ($Mode -eq 'uninstall') { 'Uninstall stopped' } else { 'Setup stopped' }
      Write-Host "${label}: $($_.Exception.Message)" -ForegroundColor Red
    }
  }
  # Only exit when running from a file. Under Invoke-Expression, exit would
  # close the user's PowerShell window.
  if ($PSCommandPath -and $failed) { exit 1 }
} @args
