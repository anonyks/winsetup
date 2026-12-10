# Windows VM Post-Install Setup
# Safer: irm ... -OutFile setup.ps1; notepad .\setup.ps1; .\setup.ps1
# Quick:  irm https://raw.githubusercontent.com/anonyks/winsetup/main/setup.ps1 | iex

param(
    [switch]$SkipApps,
    [switch]$NoLaunch
)

# Windows PowerShell's Invoke-WebRequest renders a progress bar that can make
# downloads 10-100x slower than the actual network allows. Nothing here needs
# a visible progress bar, so disable it globally for every download below.
$ProgressPreference = 'SilentlyContinue'

$SetupUrl = "https://raw.githubusercontent.com/anonyks/winsetup/main/setup.ps1"

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin)) {
    Write-Host "Restarting setup as Administrator..." -ForegroundColor Yellow

    $switchArgs = @()
    if ($SkipApps) { $switchArgs += "-SkipApps" }
    if ($NoLaunch) { $switchArgs += "-NoLaunch" }

    if ($PSCommandPath) {
        $scriptPath = $PSCommandPath
    } else {
        # Running via `irm ... | iex` with no backing file - fetch the script
        # to a temp file so the elevated relaunch can use -File instead of
        # -EncodedCommand. Base64-encoded command + -ExecutionPolicy Bypass
        # is a classic obfuscation pattern that trips antivirus heuristics
        # even when, like here, the decoded content is just a plain command.
        $scriptPath = "$env:TEMP\winsetup_$(Get-Random).ps1"
        $downloadOk = $false
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                Invoke-WebRequest -Uri $SetupUrl -OutFile $scriptPath -UseBasicParsing -ErrorAction Stop
                # A truncated/interrupted download would otherwise only
                # surface as a confusing parser error deep inside the
                # elevated window - verify it's a complete, valid script first.
                $parseErrors = $null
                [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$parseErrors) | Out-Null
                if ($parseErrors.Count -eq 0) { $downloadOk = $true; break }
            } catch {}
            Start-Sleep -Seconds 1
        }
        if (-not $downloadOk) {
            Write-Host "Could not download a complete copy of setup.ps1 after 3 attempts. Check your connection and try again." -ForegroundColor Red
            exit 1
        }
    }

    # -NoExit keeps the elevated window open once the script finishes (or
    # errors out early) instead of it flashing closed with nothing visible.
    $relaunchArgs = @("-NoProfile", "-NoExit", "-ExecutionPolicy", "Bypass", "-File", $scriptPath) + $switchArgs
    try {
        Start-Process -FilePath "powershell.exe" -ArgumentList $relaunchArgs -Verb RunAs -ErrorAction Stop
    } catch {
        Write-Host "Could not restart as Administrator: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "If a UAC prompt appeared, make sure to click Yes." -ForegroundColor Yellow
        exit 1
    }
    exit
}

$osVersion = [System.Environment]::OSVersion.Version
$buildNumber = $osVersion.Build

# Windows 11 = build 22000+, Windows 10 = build 10000-21999
# winget requires Windows 10 build 19041 or later
if ($buildNumber -lt 19041) {
    Write-Host "ERROR: This script requires Windows 10 build 19041 or later (or Windows 11)" -ForegroundColor Red
    Write-Host "Your system: Windows build $buildNumber" -ForegroundColor Red
    Write-Host "Please upgrade Windows and try again." -ForegroundColor Red
    exit 1
}

# Neither Windows Server nor Enterprise LTSC ships the Store/AppX licensing
# platform winget's execution alias depends on - no local repair can fix
# that (confirmed the hard way on both), so apps get installed via direct
# download instead of winget on either.
# ProductType: 1 = Workstation, 2 = Domain Controller, 3 = Server.
# EditionID for LTSC SKUs keeps the old "S"/LTSB-era naming internally
# (EnterpriseS, EnterpriseSN, IoTEnterpriseS) even though Microsoft
# externally renamed the channel to LTSC years ago.
$editionId = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -Name "EditionID" -ErrorAction SilentlyContinue).EditionID
$isServerOrLtsc = ((Get-CimInstance -ClassName Win32_OperatingSystem).ProductType -ne 1) -or ($editionId -match 'EnterpriseS|IoTEnterpriseS')

# Resolves the real Desktop path even when it's redirected (OneDrive Known
# Folder Move is common on managed/corporate Windows images), instead of
# assuming the default under USERPROFILE.
$LogFile = Join-Path ([Environment]::GetFolderPath('Desktop')) "setup-log.txt"

function Log {
    param([string]$msg, [string]$color = "Gray")
    $timestamp = Get-Date -Format "HH:mm:ss"
    Add-Content -Path $LogFile -Value "[$timestamp] $msg"
    Write-Host $msg -ForegroundColor $color
}

function SetReg {
    param([string]$path, [string]$name, $value, [string]$type = "DWord", [string]$label, [switch]$Quiet)
    try {
        if (-not (Test-Path $path)) { New-Item -Path $path -Force -ErrorAction Stop | Out-Null }
        $current = (Get-ItemProperty -Path $path -Name $name -ErrorAction SilentlyContinue).$name
        if ($null -ne $current -and $current -eq $value) {
            Log "  already set: $label" "Gray"
            return $false
        } else {
            Set-ItemProperty -Path $path -Name $name -Value $value -Type $type -Force -ErrorAction Stop | Out-Null
            Log "  applied: $label" "Green"
            return $true
        }
    } catch {
        if ($Quiet) {
            Log "  skipped: $label (not writable on this build)" "Gray"
        } else {
            Log "  FAILED to set $label : $($_.Exception.Message)" "Yellow"
        }
        return $false
    }
}

function Kill-ProcessSafe {
    param([string]$processName, [int]$maxRetries = 3)
    # Google Drive must never be terminated by this script.
    if ($processName -match '^(GoogleDriveFS|GoogleDrive|GoogleDriveFSHelper)$') { return $false }
    $retries = 0
    while ($retries -lt $maxRetries) {
        try {
            $procs = Get-Process -Name $processName -ErrorAction SilentlyContinue
            if ($procs) {
                $procs | Stop-Process -Force -ErrorAction Stop
                return $true
            }
            return $false
        } catch {
            $retries++
            if ($retries -lt $maxRetries) {
                Start-Sleep -Milliseconds 500
            }
        }
    }
    return $false
}

function Find-StartMenuConfigPath {
    $packagesPath = "$env:LOCALAPPDATA\Packages"
    if (Test-Path $packagesPath) {
        $startMenuPkg = Get-ChildItem $packagesPath -Filter "*StartMenuExperience*" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($startMenuPkg) {
            $configPath = Join-Path $startMenuPkg.FullName "LocalState\start2.bin"
            if (Test-Path $configPath) { return $configPath }
        }
    }
    return $null
}

function Find-TaskbarPinsPath {
    $taskbarPath = "$env:APPDATA\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar"
    if (Test-Path $taskbarPath) { return $taskbarPath }
    return $null
}

function Find-AppPath {
    param([string]$appName, [string]$searchPattern, [string[]]$commonPaths)
    
    try {
        # Try to find in common paths
        foreach ($path in $commonPaths) {
            if (Test-Path $path) {
                $found = Get-ChildItem $path -Include $searchPattern -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
                if ($found) { return $found }
            }
        }
        
        # Try Registry (Program Files uninstall entries)
        $regPaths = @(
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
            "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"
        )
        foreach ($regPath in $regPaths) {
            try {
                $apps = Get-ChildItem $regPath -ErrorAction SilentlyContinue
                foreach ($app in $apps) {
                    $displayName = $app.GetValue("DisplayName")
                    if ($displayName -like "*$appName*") {
                        $location = $app.GetValue("InstallLocation")
                        if ($location) {
                            $found = Get-ChildItem "$location" -Include $searchPattern -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
                            if ($found) { return $found }
                        }
                    }
                }
            } catch {}
        }
        
        # Try Windows PATH
        $pathVar = $env:PATH -split ";"
        foreach ($pathItem in $pathVar) {
            $fullPath = Join-Path $pathItem $searchPattern
            if (Test-Path $fullPath) { return $fullPath }
        }
    } catch {}
    
    return $null
}

function Find-PythonExe {
    # Always returns a real python.exe FILE (never a folder) or $null.
    $roots = @(
        "$env:LOCALAPPDATA\Programs\Python",
        "$env:ProgramFiles\Python*",
        "${env:ProgramFiles(x86)}\Python*",
        "C:\Python*"
    )

    foreach ($root in $roots) {
        foreach ($dir in @(Get-Item -Path $root -ErrorAction SilentlyContinue)) {
            if (-not $dir.PSIsContainer) { continue }
            $hit = Get-ChildItem -LiteralPath $dir.FullName -Filter "python.exe" -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -notmatch '\\WindowsApps\\' } |
                Select-Object -First 1
            if ($hit) { return $hit.FullName }
        }
    }

    # Last resort: python on PATH, skipping the Store stub in WindowsApps.
    $pythonCmd = Get-Command python.exe -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -and $_.Source -notmatch '\\WindowsApps\\' } |
        Select-Object -First 1
    if ($pythonCmd) { return $pythonCmd.Source }

    $viaApp = Find-AppPath "Python" "python.exe" $roots
    if ($viaApp -and (Test-Path -LiteralPath $viaApp -PathType Leaf)) { return $viaApp }
    return $null
}

function Get-DownloadsFolder {
    # Respects a user-relocated Downloads folder instead of assuming the default path.
    try {
        $key = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders"
        $path = (Get-ItemProperty -Path $key -Name "{374DE290-123F-4565-9164-39C4925E467B}" -ErrorAction Stop)."{374DE290-123F-4565-9164-39C4925E467B}"
        if ($path) { return $path }
    } catch {}
    return "$env:USERPROFILE\Downloads"
}

function Wait-ForBrowserDownload {
    param([string]$Extension, [datetime]$Since, [int]$TimeoutSec = 600)
    $downloads = Get-DownloadsFolder
    Log "  waiting for the file in $downloads (up to $([int]($TimeoutSec/60)) min)..." "Cyan"
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $lastSize = -1
    $lastPath = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        $candidates = Get-ChildItem -Path $downloads -Filter "*$Extension" -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -ge $Since } | Sort-Object LastWriteTime -Descending
        if (-not $candidates) { continue }
        $f = $candidates[0]
        # Browsers keep a .crdownload/.tmp/.partial sibling until the save finishes.
        $stillSaving = Get-ChildItem -Path $downloads -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "$($f.BaseName)*" -and $_.Extension -in ".crdownload", ".tmp", ".partial" }
        if ($stillSaving) { continue }
        if ($f.FullName -eq $lastPath -and $f.Length -eq $lastSize -and $f.Length -gt 0) {
            return $f.FullName
        }
        $lastPath = $f.FullName
        $lastSize = $f.Length
    }
    return $null
}

function Get-FileRobust {
    # Tries a fast direct download with a real wall-clock cap (Invoke-WebRequest's
    # own -TimeoutSec only covers the initial connect, not a slow-but-progressing
    # transfer, so a background job + Wait-Job is what actually enforces this).
    # Falls back to opening the URL in the default browser and watching Downloads
    # for the saved file when the direct route is too big or too slow.
    param([string]$Uri, [string]$OutFile, [int]$FastTimeoutSec = 45, [int]$BrowserTimeoutSec = 600)

    $since = Get-Date
    $job = Start-Job -ScriptBlock {
        param($u, $o)
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $u -OutFile $o -UseBasicParsing
    } -ArgumentList $Uri, $OutFile

    $done = Wait-Job -Job $job -Timeout $FastTimeoutSec
    $ok = $done -and $job.State -eq 'Completed' -and (Test-Path $OutFile) -and (Get-Item $OutFile).Length -gt 0
    Stop-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    if ($ok) { return $true }
    if (Test-Path $OutFile) { Remove-Item $OutFile -Force -ErrorAction SilentlyContinue }

    Log "  direct download too slow, opening it in your browser instead - save the file, it'll be picked up automatically" "Yellow"
    Start-Process $Uri
    $ext = [IO.Path]::GetExtension(([Uri]$Uri).Segments[-1])
    if (-not $ext) { $ext = [IO.Path]::GetExtension($OutFile) }
    $found = Wait-ForBrowserDownload -Extension $ext -Since $since -TimeoutSec $BrowserTimeoutSec
    if (-not $found) {
        Log "  no browser download detected within $([int]($BrowserTimeoutSec/60)) min" "Red"
        return $false
    }
    Move-Item -Path $found -Destination $OutFile -Force
    Log "  picked up from Downloads: $([IO.Path]::GetFileName($found))" "Green"
    return $true
}

function Install-AppInstallerDependencies {
    # Newer App Installer releases depend on specific VCLibs/WindowsAppRuntime
    # framework versions that older/fresh Windows images don't have yet - and
    # which exact frameworks/versions has changed release to release (hit
    # WindowsAppRuntime first, then an outdated VCLibs). Rather than chase each
    # one individually, install Microsoft's own per-release dependency bundle,
    # which is guaranteed to match whatever AppInstaller version was just
    # downloaded since it comes from the same GitHub release.
    Log "    installing App Installer dependencies (VCLibs / WindowsAppRuntime)..." "Gray"
    $zipPath = "$env:TEMP\AppInstallerDeps_$(Get-Random).zip"
    $extractPath = "$env:TEMP\AppInstallerDeps_$(Get-Random)"
    if (-not (Get-FileRobust -Uri "https://github.com/microsoft/winget-cli/releases/latest/download/DesktopAppInstaller_Dependencies.zip" -OutFile $zipPath -FastTimeoutSec 90)) {
        return $false
    }
    try {
        Expand-Archive -Path $zipPath -DestinationPath $extractPath -Force -ErrorAction Stop
        $arch = switch ($env:PROCESSOR_ARCHITECTURE) {
            "ARM64" { "arm64" }
            "x86"   { "x86" }
            default { "x64" }
        }
        $depFiles = Get-ChildItem -Path (Join-Path $extractPath $arch) -Filter "*.appx" -ErrorAction Stop
        $anyOk = $false
        foreach ($dep in $depFiles) {
            try {
                Add-AppxPackage -Path $dep.FullName -ErrorAction Stop
                Log "    installed dependency: $($dep.Name)" "Green"
                $anyOk = $true
            } catch {
                Log "    dependency install failed ($($dep.Name)): $($_.Exception.Message)" "Yellow"
            }
        }
        return $anyOk
    } catch {
        Log "    dependency extraction failed: $($_.Exception.Message)" "Yellow"
        return $false
    } finally {
        Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
        Remove-Item $extractPath -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Install-WinGet {
    Log "winget not found. Installing..." "Yellow"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    # Direct AppInstaller download/install: the PSGallery/NuGet-provider/
    # Repair-WinGetPackageManager route is slower (a package provider prompt,
    # a full module download, then a repair call that often fails anyway) and
    # still falls back to this exact same download when it doesn't work out.
    $urls = @(
        "https://aka.ms/getwinget",
        "https://github.com/microsoft/winget-cli/releases/latest/download/Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle"
    )

    foreach ($url in $urls) {
        try {
            $installer = "$env:TEMP\AppInstaller_$(Get-Random).msixbundle"
            Log "  downloading App Installer from $url" "Gray"
            if (-not (Get-FileRobust -Uri $url -OutFile $installer)) {
                throw "download failed (direct and browser fallback both unsuccessful)"
            }

            Log "  installing AppInstaller..." "Gray"
            try {
                Add-AppxPackage -Path $installer -ErrorAction Stop
            } catch {
                # Match the HRESULT (0x80073CF3), not the English description text -
                # Windows keeps the hex code untranslated on every display language,
                # but the surrounding prose is localized and won't match on non-English builds.
                if ($_.Exception.Message -match "0x80073CF3") {
                    Log "  missing/outdated framework dependency, installing dependencies and retrying..." "Yellow"
                    if (Install-AppInstallerDependencies) {
                        Add-AppxPackage -Path $installer -ErrorAction Stop
                    } else {
                        throw
                    }
                } else {
                    throw
                }
            }
            Remove-Item $installer -Force -ErrorAction SilentlyContinue

            if (Get-Command winget -ErrorAction SilentlyContinue) {
                Log "winget installed successfully." "Green"
                return
            }
        } catch {
            Log "    failed via $url : $($_.Exception.Message)" "Yellow"
        }
    }

    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Log "ERROR: winget installation failed. Cannot proceed without package manager." "Red"
        exit 1
    }
}

"=== Setup Log - $(Get-Date) ===" | Set-Content $LogFile

$apps = @(
    @{ id = "Brave.Brave";                    name = "Brave Browser" },
    @{ id = "Telegram.TelegramDesktop";       name = "Telegram" },
    @{ id = "Emurasoft.EmEditor";             name = "EmEditor" },
    @{ id = "Python.Python.3.10";             name = "Python 3.10" },
    @{ id = "Google.GoogleDrive";             name = "Google Drive" },
    @{ id = "RARLab.WinRAR";                  name = "WinRAR" },
    @{ id = "Notepad++.Notepad++";            name = "Notepad++" },
    @{ id = "Microsoft.VisualStudioCode";     name = "VS Code" }
)

function Get-NppDownloadUrl {
    # Notepad++ assets are version-named (no fixed-filename "latest" alias
    # like winget-cli has), so the actual URL is resolved from the GitHub
    # API at runtime instead of being hardcoded - this one never goes stale.
    try {
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/notepad-plus-plus/notepad-plus-plus/releases/latest" -UseBasicParsing -TimeoutSec 15
        $asset = $release.assets | Where-Object { $_.name -match 'Installer\.x64\.exe$' } | Select-Object -First 1
        return $asset.browser_download_url
    } catch {
        return $null
    }
}

# Used only on Server/LTSC (see $isServerOrLtsc) where winget cannot
# work at all. Each URL and its silent-install flags were verified directly
# before being hardcoded here. EmEditor is deliberately absent: its download
# page is behind a Cloudflare challenge that couldn't be scripted around, so
# rather than guess at an unverified URL it's skipped on Server with a clear
# message - everything else here was confirmed to actually download.
$directDownloadApps = @(
    @{ name = "Brave Browser"; url = "https://laptop-updates.brave.com/latest/winx64"; args = "/silent /install" },
    @{ name = "Telegram";      url = "https://telegram.org/dl/desktop/win64"; args = "/VERYSILENT /NORESTART" },
    @{ name = "Python 3.10";   url = "https://www.python.org/ftp/python/3.10.11/python-3.10.11-amd64.exe"; args = "/quiet InstallAllUsers=1 PrependPath=1" },
    @{ name = "Google Drive";  url = "https://dl.google.com/drive-file-stream/GoogleDriveSetup.exe"; args = "--silent --desktop_shortcut" },
    @{ name = "WinRAR";        url = "https://www.win-rar.com/fileadmin/winrar-versions/winrar/winrar-x64-723.exe"; args = "/S" },
    @{ name = "Notepad++";     url = { Get-NppDownloadUrl }; args = "/S" },
    @{ name = "VS Code";       url = "https://code.visualstudio.com/sha/download?build=stable&os=win32-x64"; args = "/VERYSILENT /NORESTART /MERGETASKS=!runcode" }
)

# -------------------------------------------------------
# 1. winget check / update
# -------------------------------------------------------
Log "`n=== Windows Setup ===" "Cyan"

function Repair-WinGetLicense {
    # "No applicable app licenses found" has two known causes:
    # 1. Sideloading the Store-signed App Installer package via Add-AppxPackage
    #    while elevated can leave its license unregistered for this session.
    # 2. The Client License Service (ClipSVC), required for ANY AppX license
    #    check to succeed at all, is disabled on some fresh/locked-down
    #    Windows images - re-registering a package does nothing if the
    #    service that validates licenses can't even run.
    # ClipSVC handles license checks; AppXSvc handles the actual package
    # activation those checks are part of - only checked ClipSVC before,
    # which came back healthy without fixing anything, so AppXSvc (the more
    # fundamental of the two) is worth ruling in or out too.
    foreach ($svcName in @('ClipSVC', 'AppXSvc')) {
        try {
            $svc = Get-Service -Name $svcName -ErrorAction Stop
            Log "  $svcName (app deployment/licensing service): status=$($svc.Status) startType=$($svc.StartType)" "Gray"
            if ($svc.StartType -eq 'Disabled') {
                Set-Service -Name $svcName -StartupType Manual -ErrorAction Stop
                Log "  $svcName was disabled, set to Manual" "Gray"
            }
            if ($svc.Status -ne 'Running') {
                Start-Service -Name $svcName -ErrorAction Stop
                Log "  started $svcName" "Gray"
            }
        } catch {
            Log "  $svcName check/start failed: $($_.Exception.Message)" "Yellow"
        }
    }

    # Diagnostics: two fix attempts (re-registration, ClipSVC) haven't
    # resolved this on some machines, so log what's actually installed
    # before guessing again - Status often carries the real reason
    # (e.g. LicenseIssue, Modified, NotAvailable) as flag text.
    try {
        $pkgs = @(Get-AppxPackage -Name "Microsoft.DesktopAppInstaller" -ErrorAction SilentlyContinue)
        if ($pkgs.Count -eq 0) {
            Log "  no Microsoft.DesktopAppInstaller package found for current user" "Yellow"
        } else {
            foreach ($p in $pkgs) {
                Log "  package: $($p.PackageFullName) status=[$($p.Status)] signature=$($p.SignatureKind)" "Gray"
            }
        }
        $allUsersPkgs = @(Get-AppxPackage -Name "Microsoft.DesktopAppInstaller" -AllUsers -ErrorAction SilentlyContinue)
        if ($allUsersPkgs.Count -gt $pkgs.Count) {
            Log "  $($allUsersPkgs.Count) copies installed across all users (vs $($pkgs.Count) for current user) - possible version conflict" "Yellow"
        }
        $sideloadPolicy = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Appx" -Name "AllowAllTrustedApps" -ErrorAction SilentlyContinue).AllowAllTrustedApps
        if ($null -ne $sideloadPolicy -and $sideloadPolicy -eq 0) {
            Log "  Group Policy blocks sideloaded app execution (AllowAllTrustedApps=0) - this is almost certainly the real cause" "Red"
        }
        # Desktop App Installer's licensing checks can have a soft dependency
        # on the Store platform component being present, even for a
        # sideloaded install - some stripped-down VM images remove it.
        $storePkg = Get-AppxPackage -Name "Microsoft.WindowsStore" -ErrorAction SilentlyContinue
        Log "  Windows edition: $editionId" "Gray"
        if (-not $storePkg) {
            if ($isServerOrLtsc) {
                Log "  Server/LTSC editions ship without the Store/AppX licensing platform by design - winget is not supported here, no local fix exists" "Red"
            } else {
                Log "  Microsoft Store package not present on this machine - may be a stripped-down image missing app platform components" "Yellow"
            }
        }
    } catch {
        Log "  package diagnostics failed: $($_.Exception.Message)" "Yellow"
    }

    $anyRepair = $false
    try {
        Add-AppxPackage -RegisterByFamilyName -MainPackage "Microsoft.DesktopAppInstaller_8wekyb3d8bbwe" -ErrorAction Stop
        Log "  re-registered by family name" "Gray"
        $anyRepair = $true
    } catch {
        Log "  re-register by family name failed: $($_.Exception.Message)" "Yellow"
    }

    # A package can show Status=Ok (as confirmed above) and still fail to
    # launch - re-registering by family name alone hasn't been enough on
    # some machines. Registering directly from its AppXManifest.xml forces
    # a more thorough re-registration that catches inconsistencies the
    # family-name lookup doesn't, and is the standard fix for "AppX package
    # looks fine but won't launch" issues generally, not just winget.
    try {
        $installedPkg = Get-AppxPackage -Name "Microsoft.DesktopAppInstaller" -ErrorAction Stop | Select-Object -First 1
        $manifestPath = Join-Path $installedPkg.InstallLocation "AppXManifest.xml"
        if (Test-Path $manifestPath) {
            Add-AppxPackage -DisableDevelopmentMode -Register $manifestPath -ErrorAction Stop
            Log "  re-registered via AppXManifest.xml" "Gray"
            $anyRepair = $true
        }
    } catch {
        Log "  manifest re-register failed: $($_.Exception.Message)" "Yellow"
    }

    return $anyRepair
}

$script:wingetLicenseRepairAttempted = $false

function Get-WingetVersion {
    # A native-launch failure like "No applicable app licenses found" is
    # thrown as a terminating exception that bypasses normal 2>&1 stream
    # redirection, so it has to be caught explicitly or it leaks straight
    # to the console instead of being captured here.
    try {
        $out = (& winget --version *>&1 | Out-String).Trim()
    } catch {
        $out = $_.Exception.Message
    }
    if ($out -match '^v?\d+(\.\d+)+') { return $out }
    # Right after AppInstaller installs/updates, the execution alias can
    # also briefly misbehave and print the help text instead of a version -
    # that case just falls through here and the caller retries.
    if ($out -match 'No applicable app licenses' -and -not $script:wingetLicenseRepairAttempted) {
        $script:wingetLicenseRepairAttempted = $true
        Log "  winget license not registered for this session, repairing..." "Yellow"
        Repair-WinGetLicense | Out-Null
    }
    return $null
}

function Wait-WingetReady {
    param([int]$TimeoutSec = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $v = Get-WingetVersion
        if ($v) { return $v }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    return $null
}

if ($isServerOrLtsc) {
    Log "Windows Server or LTSC detected ($editionId) - winget's Store/AppX licensing platform isn't supported here, skipping straight to direct-download installs." "Yellow"
} else {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Install-WinGet
    }
    $wingetBefore = Wait-WingetReady
    if ($wingetBefore) {
        Log "winget $wingetBefore detected." "Gray"
    } else {
        Log "winget is installed but not responding yet, continuing anyway" "Yellow"
    }
    Write-Host "Checking for winget update..." -NoNewline
    try {
        # Same native-launch-failure caveat as Get-WingetVersion: 2>&1 doesn't
        # catch this error type, it has to be a real try/catch.
        winget upgrade --id Microsoft.AppInstaller --silent --accept-package-agreements --accept-source-agreements *>&1 | Out-Null
    } catch {}
    $wingetAfter = Wait-WingetReady
    if ($wingetAfter -and $wingetAfter -ne $wingetBefore) {
        Log "updated to $wingetAfter" "Green"
    } else {
        Log "already up to date" "Gray"
    }
}

# -------------------------------------------------------
# 2. Install apps
# -------------------------------------------------------
function Invoke-InstallBatch {
    # Runs winget installs as background jobs, at most $Throttle at a time.
    # A per-job timeout keeps one hung installer from stalling the whole run
    # (stopping the job abandons it; the installer process itself may linger).
    param([object[]]$Apps, [int]$Throttle = 4, [int]$JobTimeoutSec = 900)

    # --source winget skips the msstore lookup: faster, and avoids msstore
    # source failures that are common on fresh VMs.
    $installBlock = {
        param($id, $version)
        $ProgressPreference = 'SilentlyContinue'
        $versionArg = if ($version) { @("-v", $version) } else { @() }
        $out = winget install --id $id -e --source winget --silent @versionArg --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = ($out | Out-String); TimedOut = $false }
    }

    $results = @{}
    $pending = New-Object System.Collections.Queue
    foreach ($a in $Apps) { $pending.Enqueue($a) }
    $running = @()

    while ($pending.Count -gt 0 -or $running.Count -gt 0) {
        while ($pending.Count -gt 0 -and $running.Count -lt $Throttle) {
            $app = $pending.Dequeue()
            $job = Start-Job -ScriptBlock $installBlock -ArgumentList $app.id, $app.version
            $running += [pscustomobject]@{ Job = $job; App = $app; Started = Get-Date }
            Log "  started: $($app.name)" "Gray"
        }

        Start-Sleep -Milliseconds 500
        $stillRunning = @()
        foreach ($r in $running) {
            $timedOut = ((Get-Date) - $r.Started).TotalSeconds -gt $JobTimeoutSec
            if ($r.Job.State -eq 'Running' -and -not $timedOut) { $stillRunning += $r; continue }

            if ($r.Job.State -eq 'Running') { Stop-Job -Job $r.Job -ErrorAction SilentlyContinue }
            $res = @(Receive-Job -Job $r.Job -ErrorAction SilentlyContinue) |
                Where-Object { $_.PSObject.Properties['Code'] } | Select-Object -Last 1
            Remove-Job -Job $r.Job -Force -ErrorAction SilentlyContinue

            if ($timedOut) {
                $res = [pscustomobject]@{ Code = -1; Output = "timed out after ${JobTimeoutSec}s"; TimedOut = $true }
            } elseif (-not $res) {
                $res = [pscustomobject]@{ Code = -1; Output = "install job returned no result"; TimedOut = $false }
            }
            $results[$r.App.name] = $res
            Log "  finished: $($r.App.name) (exit $($res.Code))" "Gray"
        }
        $running = $stillRunning
    }
    return $results
}

function Test-WingetInJob {
    # Start-Job spawns a separate process, which can resolve winget's AppX
    # license differently than the main script process - so a working
    # winget here doesn't guarantee winget install works inside the actual
    # install jobs below. Checked the same way those jobs run it.
    $job = Start-Job -ScriptBlock {
        $ProgressPreference = 'SilentlyContinue'
        try { (& winget --version *>&1 | Out-String).Trim() } catch { $_.Exception.Message }
    }
    $null = Wait-Job -Job $job -Timeout 20
    $out = Receive-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    return [bool]($out -match '^v?\d+(\.\d+)+')
}

function Install-Apps {
    param([object[]]$Apps)

    if (-not (Test-WingetInJob)) {
        Log "  winget not usable from a background job yet, repairing and rechecking..." "Yellow"
        Repair-WinGetLicense | Out-Null
        if (-not (Test-WingetInJob)) {
            Log "  winget still not usable from a background job - installs below will likely fail" "Red"
        }
    }

    $okCodes = @(0, -1978335189)
    $results = Invoke-InstallBatch -Apps $Apps -Throttle 4

    # Retry failures once, one at a time: covers the Windows Installer
    # single-instance lock (two MSI installs at once) and transient network
    # errors. Timed-out installs aren't retried (they'd likely hang again).
    $retry = @($Apps | Where-Object { $okCodes -notcontains $results[$_.name].Code -and -not $results[$_.name].TimedOut })
    if ($retry.Count -gt 0) {
        Log "  retrying $($retry.Count) failed install(s) one at a time..." "Yellow"
        $second = Invoke-InstallBatch -Apps $retry -Throttle 1
        foreach ($name in $second.Keys) { $results[$name] = $second[$name] }
    }
    return $results
}

function Invoke-DirectInstallBatch {
    # winget-free fallback for Windows Server/LTSC, mirroring Invoke-InstallBatch's
    # job-based parallelism and progress logging exactly. Installers are saved
    # into the real Downloads folder (not a hidden temp path) and kept there,
    # not deleted after install.
    param([object[]]$Apps, [int]$Throttle = 4, [int]$JobTimeoutSec = 900)
    $downloadsDir = Get-DownloadsFolder

    $installBlock = {
        param($name, $url, $instArgs, $downloadsDir)
        $ProgressPreference = 'SilentlyContinue'
        try {
            $fileName = "$($name -replace '[^a-zA-Z0-9]', '')_$([IO.Path]::GetRandomFileName().Replace('.',''))setup.exe"
            $installerPath = Join-Path $downloadsDir $fileName
            Invoke-WebRequest -Uri $url -OutFile $installerPath -UseBasicParsing -ErrorAction Stop -TimeoutSec 120
            $proc = Start-Process -FilePath $installerPath -ArgumentList $instArgs -Wait -PassThru -ErrorAction Stop
            [pscustomobject]@{ Code = $proc.ExitCode; Output = "installer exit code $($proc.ExitCode); saved to $installerPath"; TimedOut = $false }
        } catch {
            [pscustomobject]@{ Code = -1; Output = $_.Exception.Message; TimedOut = $false }
        }
    }

    $results = @{}
    $pending = New-Object System.Collections.Queue
    foreach ($a in $Apps) { $pending.Enqueue($a) }
    $running = @()

    while ($pending.Count -gt 0 -or $running.Count -gt 0) {
        while ($pending.Count -gt 0 -and $running.Count -lt $Throttle) {
            $app = $pending.Dequeue()
            $url = if ($app.url -is [scriptblock]) { & $app.url } else { $app.url }
            if (-not $url) {
                $results[$app.name] = [pscustomobject]@{ Code = -1; Output = "could not resolve a download URL"; TimedOut = $false }
                Log "  skipped: $($app.name) (no download URL)" "Red"
                continue
            }
            $job = Start-Job -ScriptBlock $installBlock -ArgumentList $app.name, $url, $app.args, $downloadsDir
            $running += [pscustomobject]@{ Job = $job; App = $app; Started = Get-Date }
            Log "  started: $($app.name)" "Gray"
        }

        Start-Sleep -Milliseconds 500
        $stillRunning = @()
        foreach ($r in $running) {
            $timedOut = ((Get-Date) - $r.Started).TotalSeconds -gt $JobTimeoutSec
            if ($r.Job.State -eq 'Running' -and -not $timedOut) { $stillRunning += $r; continue }

            if ($r.Job.State -eq 'Running') { Stop-Job -Job $r.Job -ErrorAction SilentlyContinue }
            $res = @(Receive-Job -Job $r.Job -ErrorAction SilentlyContinue) |
                Where-Object { $_.PSObject.Properties['Code'] } | Select-Object -Last 1
            Remove-Job -Job $r.Job -Force -ErrorAction SilentlyContinue

            if ($timedOut) {
                $res = [pscustomobject]@{ Code = -1; Output = "timed out after ${JobTimeoutSec}s"; TimedOut = $true }
            } elseif (-not $res) {
                $res = [pscustomobject]@{ Code = -1; Output = "install job returned no result"; TimedOut = $false }
            }
            $results[$r.App.name] = $res
            Log "  finished: $($r.App.name) (exit $($res.Code))" "Gray"
        }
        $running = $stillRunning
    }
    return $results
}

function Install-AppsDirect {
    # Same two-stage shape as Install-Apps: a fast parallel pass, then a
    # slower one-at-a-time retry (using Get-FileRobust's full browser-fallback
    # robustness, not available inside a parallel job) for whatever failed.
    param([object[]]$Apps)
    $okCodes = @(0)
    $results = Invoke-DirectInstallBatch -Apps $Apps -Throttle 4

    $retry = @($Apps | Where-Object { $okCodes -notcontains $results[$_.name].Code -and -not $results[$_.name].TimedOut })
    if ($retry.Count -gt 0) {
        Log "  retrying $($retry.Count) failed install(s) one at a time..." "Yellow"
        $downloadsDir = Get-DownloadsFolder
        foreach ($app in $retry) {
            $url = if ($app.url -is [scriptblock]) { & $app.url } else { $app.url }
            if (-not $url) {
                $results[$app.name] = [pscustomobject]@{ Code = -1; Output = "could not resolve a download URL"; TimedOut = $false }
                Log "  skipped: $($app.name) (no download URL)" "Red"
                continue
            }
            Log "  started: $($app.name)" "Gray"
            $fileName = "$($app.name -replace '[^a-zA-Z0-9]', '')_$(Get-Random)setup.exe"
            $installerPath = Join-Path $downloadsDir $fileName
            if (-not (Get-FileRobust -Uri $url -OutFile $installerPath)) {
                $results[$app.name] = [pscustomobject]@{ Code = -1; Output = "download failed"; TimedOut = $false }
                Log "  finished: $($app.name) (download failed)" "Red"
                continue
            }
            try {
                $proc = Start-Process -FilePath $installerPath -ArgumentList $app.args -Wait -PassThru -ErrorAction Stop
                $results[$app.name] = [pscustomobject]@{ Code = $proc.ExitCode; Output = "installer exit code $($proc.ExitCode); saved to $installerPath"; TimedOut = $false }
            } catch {
                $results[$app.name] = [pscustomobject]@{ Code = -1; Output = "failed to launch installer: $($_.Exception.Message)"; TimedOut = $false }
            }
            Log "  finished: $($app.name) (exit $($results[$app.name].Code))" "Gray"
        }
    }
    return $results
}

$installed  = @()
$alreadyHad = @()
$failed     = @()

if ($SkipApps) {
    Log "`nSkipping app installs (-SkipApps)" "Yellow"
} elseif ($isServerOrLtsc) {
    Log "`nInstalling $($directDownloadApps.Count) apps via direct download (winget unsupported on Server/LTSC)..." "Gray"
    Log "  EmEditor skipped: no verified direct-download URL (install manually)" "Yellow"

    $apps = $directDownloadApps
    # Install-AppsDirect already logs "started: name" / "finished: name
    # (exit N)" live as each job completes, matching the winget path's
    # style, so this loop just tallies the already-reported results.
    $results = Install-AppsDirect -Apps $apps

    foreach ($app in $apps) {
        $res  = $results[$app.name]
        $code = $res.Code
        if ($res.Output) { Add-Content -Path $LogFile -Value "    $($res.Output)" }

        if ($code -eq 0) {
            $installed += $app.name
        } else {
            $failed += $app.name
        }
    }
} else {
    Log "`nInstalling $($apps.Count) apps..." "Gray"

    $results = Install-Apps -Apps $apps

    foreach ($app in $apps) {
        $n = [array]::IndexOf($apps, $app) + 1
        Log "[$n/$($apps.Count)] $($app.name)" "Cyan"

        $res  = $results[$app.name]
        $code = $res.Code
        foreach ($line in ($res.Output -split "`r?`n")) {
            if ($line.Trim()) { Add-Content -Path $LogFile -Value "    $line" }
        }

        if ($code -eq 0) {
            Log "  -> installed" "Green"
            $installed += $app.name
        } elseif ($code -eq -1978335189) {
            Log "  -> already installed" "Yellow"
            $alreadyHad += $app.name
        } else {
            Log "  -> FAILED (exit $code)" "Red"
            $failed += $app.name
        }
    }

    Log "`n--- App Summary ---" "Cyan"
    Log "Installed   : $($installed.Count)  $(if ($installed.Count)  { "($($installed  -join ', '))" })" "Green"
    Log "Already had : $($alreadyHad.Count) $(if ($alreadyHad.Count) { "($($alreadyHad -join ', '))" })" "Yellow"
    if ($failed.Count -gt 0) {
        Log "Failed      : $($failed.Count)  ($($failed -join ', '))" "Red"
    } else {
        Log "Failed      : 0" "Gray"
    }
}

# -------------------------------------------------------
# 3. Python env vars
# -------------------------------------------------------
Log "`n=== Setting Python environment variables ===" "Cyan"

$pythonExe = Find-PythonExe

if ($pythonExe -and (Test-Path -LiteralPath $pythonExe -PathType Leaf)) {
    $pythonDir     = Split-Path $pythonExe
    $pythonScripts = Join-Path $pythonDir "Scripts"
    [System.Environment]::SetEnvironmentVariable("PYTHON_HOME", $pythonDir, "User")
    $curPath  = [System.Environment]::GetEnvironmentVariable("PATH", "User")
    $candidatePaths = @($pythonDir, $pythonScripts)

    # pip falls back to installing into this per-user folder (and creates
    # it on first use) whenever it's run without admin rights after a
    # system-wide Python install, but never adds it to PATH itself - a
    # missing PATH entry is silently skipped when resolving a command, so
    # adding it now means that fallback just works the first time it
    # happens instead of needing a manual PATH fix afterward.
    $pyVerTag = & $pythonExe -c "import sys; print(f'{sys.version_info.major}{sys.version_info.minor}')" 2>$null
    if ($pyVerTag) {
        $candidatePaths += Join-Path $env:APPDATA "Python\Python$pyVerTag\Scripts"
    }

    $addPaths = $candidatePaths | Where-Object { $curPath -notlike "*$_*" }
    if ($addPaths) {
        [System.Environment]::SetEnvironmentVariable("PATH", ($curPath + ";" + ($addPaths -join ";")), "User")
    }
    Log "  PYTHON_HOME = $pythonDir" "Green"
    Log "  PATH updated with Python, Scripts, and per-user pip Scripts" "Green"
} else {
    Log "  Python not found, skipping env vars" "Yellow"
}

# -------------------------------------------------------
# 4. Disable annoying startup apps
# -------------------------------------------------------
Log "`n=== Disabling startup apps ===" "Cyan"

$runKey       = "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"
$startupNames = @("OneDrive", "PhoneLink", "Microsoft Teams", "com.squirrel.Teams.Teams", "msedge", "Microsoft Edge")

foreach ($name in $startupNames) {
    $val = (Get-ItemProperty -Path $runKey -ErrorAction SilentlyContinue).$name
    if ($val) {
        Remove-ItemProperty -Path $runKey -Name $name -ErrorAction SilentlyContinue
        Log "  disabled startup: $name" "Green"
    }
}

$edgePolicyPath = "HKLM:\SOFTWARE\Policies\Microsoft\Edge"
$null = SetReg $edgePolicyPath "StartupBoostEnabled"   0 "DWord" "Edge startup boost"
$null = SetReg $edgePolicyPath "BackgroundModeEnabled" 0 "DWord" "Edge background mode"

# Disable Edge autorun via registry
try {
    $edgeAutorun = @(
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run",
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"
    )
    foreach ($regPath in $edgeAutorun) {
        foreach ($edgeKey in @("msedge", "Microsoft Edge")) {
            try {
                $val = (Get-ItemProperty -Path $regPath -Name $edgeKey -ErrorAction SilentlyContinue).$edgeKey
                if ($val) {
                    Remove-ItemProperty -Path $regPath -Name $edgeKey -ErrorAction SilentlyContinue
                    Log "  disabled Edge autorun from: $regPath" "Green"
                }
            } catch {}
        }
    }
} catch {}

$copilotPath = "HKCU:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot"
$null = SetReg $copilotPath "TurnOffWindowsCopilot" 1 "DWord" "Windows Copilot (policy)"

try {
    $oneDriveTasks = Get-ScheduledTask -TaskName "*OneDrive*" -ErrorAction SilentlyContinue
    if ($oneDriveTasks) {
        $oneDriveTasks | Disable-ScheduledTask -ErrorAction Stop | Out-Null
        Log "  disabled: OneDrive scheduled tasks" "Green"
    }
} catch {
    Log "  OneDrive tasks disable failed (may need admin or may already be disabled)" "Yellow"
}

# Kill Edge, OneDrive, Copilot if running
Log "`n=== Killing unwanted processes ===" "Cyan"
@("msedge", "OneDrive", "Copilot") | ForEach-Object {
    if (Kill-ProcessSafe $_) {
        Log "  killed: $_" "Green"
    } else {
        $procs = Get-Process -Name $_ -ErrorAction SilentlyContinue
        if (-not $procs) {
            Log "  not running: $_" "Gray"
        }
    }
}

# -------------------------------------------------------
# 5. Windows tweaks
# -------------------------------------------------------
Log "`n=== Applying Windows tweaks ===" "Cyan"

$explorerKey = "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
$explorerRestartNeeded = $false

# Show file extensions
if (SetReg $explorerKey "HideFileExt" 0 "DWord" "show file extensions") { $explorerRestartNeeded = $true }

# Collapse/hide File Explorer ribbon
if (SetReg "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Ribbon" "Minimized" 1 "DWord" "collapse File Explorer ribbon") { $explorerRestartNeeded = $true }

# Desktop icons - show only Recycle Bin
$desktopIcons = "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel"
if (SetReg $desktopIcons "{645FF040-5081-101B-9F08-00AA002F954E}" 0 "DWord" "Recycle Bin on desktop (visible)") { $explorerRestartNeeded = $true }
if (SetReg $desktopIcons "{20D04FE0-3AEA-1069-A2D8-08002B30309D}" 1 "DWord" "This PC desktop icon (hidden)") { $explorerRestartNeeded = $true }
if (SetReg $desktopIcons "{59031a47-3f72-44a7-89c5-5595fe6b30ee}" 1 "DWord" "User folder desktop icon (hidden)") { $explorerRestartNeeded = $true }
if (SetReg $desktopIcons "{F02C1A0D-BE21-4350-88B0-7367FC96EF3C}" 1 "DWord" "Network desktop icon (hidden)") { $explorerRestartNeeded = $true }
if (SetReg $desktopIcons "{018D5C66-4533-4307-9B53-224DE2ED1FE6}" 1 "DWord" "OneDrive desktop icon (hidden)") { $explorerRestartNeeded = $true }

# Unpin all Start menu groups/pins
$winBuild = [System.Environment]::OSVersion.Version.Build
try {
    if ($winBuild -ge 22000) {
        # Windows 11 - delete start2.bin, Windows recreates it clean on next login
        $start2 = Find-StartMenuConfigPath
        if ($start2) {
            $fileSize = (Get-Item $start2 -ErrorAction SilentlyContinue).Length
            # Only delete if file size is significant (not already cleared)
            if ($fileSize -gt 1000) {
                Remove-Item $start2 -Force -ErrorAction Stop
                Log "  cleared Start menu pins (Win11 - takes effect after re-login)" "Green"
            } else {
                Log "  Start menu already cleared" "Gray"
            }
        }
    } else {
        # Windows 10 - import a blank start layout
        $start10RegPath = "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApps"
        $start10Check = Get-ChildItem $start10RegPath -ErrorAction SilentlyContinue | Measure-Object | Select-Object -ExpandProperty Count
        
        if ($start10Check -gt 0) {
            $xml = @"
<LayoutModificationTemplate xmlns:defaultlayout="http://schemas.microsoft.com/Start/2014/FullDefaultLayout"
    xmlns:start="http://schemas.microsoft.com/Start/2014/StartLayout" Version="1"
    xmlns="http://schemas.microsoft.com/Start/2014/LayoutModification">
  <LayoutOptions StartTileGroupCellWidth="6" />
  <DefaultLayoutOverride>
    <StartLayoutCollection>
      <defaultlayout:StartLayout GroupCellWidth="6" />
    </StartLayoutCollection>
  </DefaultLayoutOverride>
</LayoutModificationTemplate>
"@
            $xmlPath = "$env:TEMP\StartLayout.xml"
            $xml | Set-Content $xmlPath -Encoding UTF8 -ErrorAction Stop
            Import-StartLayout -LayoutPath $xmlPath -MountPath "$env:SystemDrive\" -ErrorAction Stop
            Log "  cleared Start menu pins (Win10)" "Green"
        } else {
            Log "  Start menu already cleared" "Gray"
        }
    }
    Log "  desktop: only Recycle Bin visible" "Green"
} catch {
    Log "  Start menu customization failed (may require reboot): $($_.Exception.Message)" "Yellow"
}

# Disable Start menu ads & suggestions
$cdm = "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager"
$null = SetReg $cdm "SystemPaneSuggestionsEnabled"    0 "DWord" "Start menu suggestions"
$null = SetReg $cdm "SubscribedContent-338388Enabled" 0 "DWord" "Start menu tips"
$null = SetReg $cdm "SubscribedContent-338389Enabled" 0 "DWord" "Start menu highlights"
$null = SetReg $cdm "SubscribedContent-353698Enabled" 0 "DWord" "Timeline suggestions"

# Disable telemetry
$null = SetReg "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection" "AllowTelemetry" 0 "DWord" "telemetry"

# Stop Windows Update from auto-rebooting while someone's logged on. This
# doesn't disable updates themselves, just the unattended restart - updates
# still download/install, they just wait to be restarted manually.
$auPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU"
$null = SetReg $auPath "NoAutoRebootWithLoggedOnUsers" 1 "DWord" "no auto-restart for updates while logged on"

# Belt and suspenders: Windows Update's own reboot-trigger scheduled task,
# in case the policy above doesn't catch every path to a restart.
try {
    $rebootTask = Get-ScheduledTask -TaskName "Reboot" -TaskPath "\Microsoft\Windows\UpdateOrchestrator\" -ErrorAction SilentlyContinue
    if ($rebootTask -and $rebootTask.State -ne 'Disabled') {
        $rebootTask | Disable-ScheduledTask -ErrorAction Stop | Out-Null
        Log "  disabled: Windows Update reboot task" "Green"
    } elseif ($rebootTask) {
        Log "  already disabled: Windows Update reboot task" "Gray"
    }
} catch {
    Log "  Windows Update reboot task disable failed: $($_.Exception.Message)" "Yellow"
}

# Disable Windows Update entirely, plus every path to an automatic restart.
# Policy values first (these are what Windows honors), then the services and
# scheduled tasks so nothing wakes it back up.
$null = SetReg $auPath "NoAutoUpdate" 1 "DWord" "Windows Update: automatic updates off"
$null = SetReg $auPath "AUOptions" 1 "DWord" "Windows Update: never check/download/install"
$null = SetReg $auPath "AlwaysAutoRebootAtScheduledTime" 0 "DWord" "Windows Update: no scheduled forced restart"
$null = SetReg $auPath "AutoInstallMinorUpdates" 0 "DWord" "Windows Update: no silent minor installs"
$null = SetReg "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" "SetAutoRestartNotificationDisable" 1 "DWord" "Windows Update: no restart nag"
$null = SetReg "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" "UxOption" 1 "DWord" "Windows Update: restart option off" -Quiet

foreach ($svcName in @("wuauserv", "UsoSvc")) {
    try {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if (-not $svc) { Log "  service not found, skipping: $svcName" "Gray"; continue }
        if ($svc.Status -ne 'Stopped') { Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue }
        if ($svc.StartType -ne 'Disabled') {
            Set-Service -Name $svcName -StartupType Disabled -ErrorAction Stop
            Log "  disabled service: $svcName" "Green"
        } else {
            Log "  already disabled: service $svcName" "Gray"
        }
    } catch {
        Log "  could not disable service $svcName : $($_.Exception.Message)" "Yellow"
    }
}

foreach ($taskPath in @("\Microsoft\Windows\UpdateOrchestrator\", "\Microsoft\Windows\WindowsUpdate\")) {
    try {
        $tasks = @(Get-ScheduledTask -TaskPath $taskPath -ErrorAction SilentlyContinue | Where-Object { $_.State -ne 'Disabled' })
        foreach ($t in $tasks) {
            try {
                $t | Disable-ScheduledTask -ErrorAction Stop | Out-Null
                Log "  disabled task: $($t.TaskName)" "Green"
            } catch {
                Log "  could not disable task $($t.TaskName) (protected)" "Gray"
            }
        }
        if ($tasks.Count -eq 0) { Log "  already disabled: tasks under $taskPath" "Gray" }
    } catch {
        Log "  task scan failed for $taskPath : $($_.Exception.Message)" "Yellow"
    }
}

# Dark theme
$themePath = "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize"
if (SetReg $themePath "AppsUseLightTheme"    0 "DWord" "dark theme (apps)") { $explorerRestartNeeded = $true }
if (SetReg $themePath "SystemUsesLightTheme" 0 "DWord" "dark theme (system)") { $explorerRestartNeeded = $true }

# Hide search bar
if (SetReg "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Search" "SearchboxTaskbarMode" 0 "DWord" "taskbar search bar") { $explorerRestartNeeded = $true }

# Hide Copilot button
if (SetReg $explorerKey "ShowCopilotButton"   0 "DWord" "taskbar Copilot button") { $explorerRestartNeeded = $true }

# Hide Task View button
if (SetReg $explorerKey "ShowTaskViewButton"  0 "DWord" "taskbar Task View button") { $explorerRestartNeeded = $true }

# Hide News/Interests/Feeds. The policy line below is what actually disables it;
# this per-user toggle is a legacy add-on and is locked down on newer Windows 11
# builds (News & Interests was replaced by Widgets), so its failure is harmless.
$feedsPath = "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Feeds"
if (Test-Path $feedsPath) {
    if (SetReg $feedsPath "ShellFeedsTaskbarViewMode" 2 "DWord" "News & Interests feed" -Quiet) { $explorerRestartNeeded = $true }
} else {
    Log "  News & Interests path not found (may not apply to this system)" "Gray"
}
$null = SetReg "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Feeds" "EnableFeeds" 0 "DWord" "Windows Feeds policy"

# Remove pinned taskbar shortcuts (Edge, Store, Mail)
$taskbarPins = Find-TaskbarPinsPath
if ($taskbarPins) {
    @("Microsoft Edge.lnk", "Microsoft Store.lnk", "Mail.lnk") | ForEach-Object {
        $p = Join-Path $taskbarPins $_
        if (Test-Path $p) { Remove-Item $p -Force; Log "  removed taskbar pin: $_" "Green"; $explorerRestartNeeded = $true }
    }
}

# Explorer is deliberately NOT restarted: on a remote VPS a failed restart
# leaves a black screen. Desktop/taskbar tweaks show up at the next sign-in.
if ($explorerRestartNeeded) {
    Log "  some desktop changes appear after you sign out and back in" "Gray"
} else {
    Log "  no Explorer changes needed" "Gray"
}

# -------------------------------------------------------
# 6. USA region, language, time zone and time sync
# -------------------------------------------------------
Log "`n=== Applying USA settings ===" "Cyan"

$usaRestartNeeded = $false

try {
    Set-Culture en-US -ErrorAction Stop
    Set-WinSystemLocale en-US -ErrorAction Stop
    Set-WinHomeLocation -GeoId 244 -ErrorAction Stop
    Set-WinUserLanguageList en-US -Force -ErrorAction Stop
    Log "  applied: culture, system locale, home location and language set to en-US" "Green"
    $usaRestartNeeded = $true
} catch {
    Log "  FAILED to set en-US region/language: $($_.Exception.Message)" "Yellow"
}

try {
    if ((Get-TimeZone).Id -ne "Eastern Standard Time") {
        Set-TimeZone -Id "Eastern Standard Time" -ErrorAction Stop
        Log "  applied: time zone Eastern Standard Time" "Green"
    } else {
        Log "  already set: time zone Eastern Standard Time" "Gray"
    }
} catch {
    Log "  FAILED to set time zone: $($_.Exception.Message)" "Yellow"
}

# Same international values for the current user and for the default/system
# profile (login screen, new users).
$intlValues = @{
    "Locale"     = "00000409"
    "LocaleName" = "en-US"
    "iCountry"   = "1"
    "sCountry"   = "United States"
    "iMeasure"   = "1"
    "sLanguage"  = "ENU"
}
foreach ($intlPath in @("HKCU:\Control Panel\International", "Registry::HKEY_USERS\.DEFAULT\Control Panel\International")) {
    foreach ($name in $intlValues.Keys) {
        $null = SetReg $intlPath $name $intlValues[$name] "String" "region $name ($($intlPath.Split('\')[0]))"
    }
}
$null = SetReg "Registry::HKEY_USERS\.DEFAULT\Control Panel\International\Geo" "Nation" "244" "String" "default profile home location (US)"

# Time sync
try {
    Set-Service -Name w32time -StartupType Automatic -ErrorAction Stop
    & w32tm /config /manualpeerlist:"time.windows.com,0x8" /syncfromflags:manual /reliable:yes /update 2>&1 | Out-Null
    Restart-Service -Name w32time -Force -ErrorAction Stop
    & w32tm /resync /force 2>&1 | Out-Null
    Log "  applied: time sync via time.windows.com" "Green"
} catch {
    Log "  time sync setup failed: $($_.Exception.Message)" "Yellow"
}

if ($usaRestartNeeded) {
    Log "  note: restart the VM when convenient so the system locale fully applies" "Yellow"
}

# -------------------------------------------------------
# 7. Keep Google Drive running: if it stops for any reason (quit, crash,
#    killed by anyone), it is started again within a few seconds.
# -------------------------------------------------------
Log "`n=== Keeping Google Drive running ===" "Cyan"
try {
    $gdDir = Join-Path $env:ProgramData "winsetup"
    New-Item -ItemType Directory -Path $gdDir -Force | Out-Null
    $gdScript = Join-Path $gdDir "keep-gdrive.ps1"
    @'
# Long-running guard: waits on Drive's process and restarts it the moment
# it exits. Scheduled task re-launches this guard if the guard itself dies.
function Find-DriveExe {
    foreach ($r in @("$env:ProgramFiles\Google\Drive File Stream", "${env:ProgramFiles(x86)}\Google\Drive File Stream")) {
        if (Test-Path -LiteralPath $r) {
            $e = Get-ChildItem -LiteralPath $r -Filter "GoogleDriveFS.exe" -Recurse -File -ErrorAction SilentlyContinue |
                Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
            if ($e) { return $e }
        }
    }
    return $null
}
function Test-DesktopReady {
    # Never act during sign-in: wait for a settled desktop (the earlier
    # black-screen hang happened while Windows was still signing in).
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) { return $false }
    if (Get-Process -Name runonce, userinit, LogonUI -ErrorAction SilentlyContinue) { return $false }
    return $true
}
$restarts = New-Object System.Collections.Generic.List[datetime]
while ($true) {
    $p = Get-Process -Name GoogleDriveFS -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) {
        try { $p.WaitForExit() } catch { Start-Sleep -Seconds 2 }
        Start-Sleep -Seconds 2
        continue
    }
    if (-not (Test-DesktopReady)) { Start-Sleep -Seconds 5; continue }
    $exe = Find-DriveExe
    if (-not $exe) { Start-Sleep -Seconds 60; continue }
    # Back off if Drive keeps dying instantly (e.g. mid-update), so we never thrash the machine.
    $cut = (Get-Date).AddMinutes(-5)
    $restarts.RemoveAll({ param($t) $t -lt $cut }) | Out-Null
    if ($restarts.Count -ge 6) { Start-Sleep -Seconds 60; continue }
    $restarts.Add((Get-Date))
    try { Start-Process -FilePath $exe -ErrorAction Stop } catch {}
    Start-Sleep -Seconds 10
}
'@ | Set-Content -Path $gdScript -Encoding UTF8

    $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $conhost = "$env:SystemRoot\System32\conhost.exe"
    if (Test-Path $conhost) {
        # conhost --headless: no console window at all
        $gdAction = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$psExe`" -NoProfile -ExecutionPolicy Bypass -File `"$gdScript`""
    } else {
        $gdAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$gdScript`""
    }
    $gdLogon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
    $gdLogon.Delay = "PT1M"
    $gdTriggers = @(
        $gdLogon,
        (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1))
    )
    $gdPrincipal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
    # IgnoreNew keeps exactly one guard running; the 1-minute trigger only revives it if it died. No time limit.
    $gdSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask -TaskName "KeepGoogleDriveRunning" -Action $gdAction -Trigger $gdTriggers -Principal $gdPrincipal -Settings $gdSettings -Force -ErrorAction Stop | Out-Null
    Log "  applied: Google Drive guard (restarts it within seconds if it stops; never acts during sign-in)" "Green"
} catch {
    Log "  FAILED to set up Google Drive guard: $($_.Exception.Message)" "Yellow"
}

# -------------------------------------------------------
# 8. Keep Surfshark from running (stops it every 15 minutes, as SYSTEM)
# -------------------------------------------------------
Log "`n=== Stopping Surfshark every 15 minutes ===" "Cyan"
try {
    $ssDir = Join-Path $env:ProgramData "winsetup"
    New-Item -ItemType Directory -Path $ssDir -Force | Out-Null
    $ssScript = Join-Path $ssDir "kill-surfshark.ps1"
    @'
Get-Process | Where-Object { $_.ProcessName -like '*Surfshark*' } | Stop-Process -Force -ErrorAction SilentlyContinue
Get-Service | Where-Object { $_.Name -like '*Surfshark*' -and $_.Status -eq 'Running' } | Stop-Service -Force -ErrorAction SilentlyContinue
'@ | Set-Content -Path $ssScript -Encoding UTF8

    $ssAction = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$ssScript`""
    $ssTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 15)
    $ssPrincipal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $ssSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName "KillSurfsharkEvery15Min" -Action $ssAction -Trigger $ssTrigger -Principal $ssPrincipal -Settings $ssSettings -Force -ErrorAction Stop | Out-Null
    Log "  applied: Surfshark kill task (every 15 minutes, runs as SYSTEM)" "Green"
} catch {
    Log "  FAILED to set up Surfshark kill task: $($_.Exception.Message)" "Yellow"
}

# -------------------------------------------------------
Log "`n=== All done! Log saved to: $LogFile ===" "Cyan"

# Launch only newly installed apps (skip on re-runs / -NoLaunch)
$shouldLaunch = -not $NoLaunch -and -not $SkipApps -and $installed.Count -gt 0

if (-not $shouldLaunch) {
    if ($NoLaunch) {
        Log "`nSkipping app launch (-NoLaunch)" "Yellow"
    } elseif ($SkipApps) {
        Log "`nSkipping app launch (-SkipApps)" "Yellow"
    } else {
        Log "`nNo new apps installed — skipping launch" "Gray"
    }
} else {
    Log "`n=== Launching apps ===" "Cyan"

    $launch = @(
        @{ name = "Brave";        pathFinder = { Find-AppPath "Brave" "brave.exe" @("$env:LOCALAPPDATA\BraveSoftware", "$env:ProgramFiles\BraveSoftware") } },
        @{ name = "Telegram";     pathFinder = { Find-AppPath "Telegram" "Telegram.exe" @("$env:APPDATA\Telegram Desktop", "$env:ProgramFiles\Telegram Desktop") } },
        @{ name = "VS Code";      pathFinder = { Find-AppPath "Visual Studio Code" "code.exe" @("$env:LOCALAPPDATA\Programs\Microsoft VS Code", "$env:ProgramFiles\Microsoft VS Code") } },
        @{ name = "Google Drive"; pathFinder = { Find-AppPath "Google Drive" "GoogleDriveFS.exe" @("$env:ProgramFiles\Google\Drive File Stream", "$env:ProgramFiles (x86)\Google\Drive File Stream") } }
    )

    foreach ($app in $launch) {
        try {
            $appPath = & $app.pathFinder
            if ($appPath -and (Test-Path $appPath)) {
                try {
                    # VS Code (Electron) is known to explicitly attach to a
                    # parent console for debug logging when one is available,
                    # which bleeds its startup noise into this window well
                    # after the script itself has finished. Redirecting its
                    # streams stops it from having anything to attach to;
                    # harmless for the other apps too. Start-Process refuses
                    # the same path for both streams, hence two temp files -
                    # left in TEMP rather than deleted immediately, since the
                    # launched app (no -Wait) may still be writing to them.
                    $stdOut = "$env:TEMP\launch_out_$(Get-Random).log"
                    $stdErr = "$env:TEMP\launch_err_$(Get-Random).log"
                    Start-Process $appPath -WindowStyle Hidden -RedirectStandardOutput $stdOut -RedirectStandardError $stdErr -ErrorAction Stop
                    Log "  launched: $($app.name)" "Green"
                } catch {
                    Log "  failed to launch: $($app.name) ($($_.Exception.Message))" "Yellow"
                }
            } else {
                Log "  not found, skipping: $($app.name)" "Yellow"
            }
        } catch {
            Log "  error finding path for $($app.name): $($_.Exception.Message)" "Yellow"
        }
    }

    # Wait for installers to drop desktop shortcuts, then clean
    Start-Sleep -Seconds 5
}

# Clean user desktop
$desktopPath = [System.Environment]::GetFolderPath("Desktop")
$shortcuts = @(Get-ChildItem $desktopPath -Filter "*.lnk" -ErrorAction SilentlyContinue) + @(Get-ChildItem $desktopPath -Filter "*.url" -ErrorAction SilentlyContinue)
if ($shortcuts.Count -gt 0) {
    $shortcuts | Remove-Item -Force -ErrorAction SilentlyContinue
    Log "`n  cleaned up desktop: removed $($shortcuts.Count) shortcut(s)" "Green"
} else {
    Log "`n  desktop is clean (no shortcuts)" "Gray"
}

# Clean Public Desktop (if accessible). Resolved dynamically instead of
# assuming C:\, since the OS drive letter isn't always C: (e.g. some Azure
# VM images).
$publicDesktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
if (Test-Path $publicDesktop) {
    $publicShortcuts = @(Get-ChildItem $publicDesktop -Filter "*.lnk" -ErrorAction SilentlyContinue) + @(Get-ChildItem $publicDesktop -Filter "*.url" -ErrorAction SilentlyContinue)
    if ($publicShortcuts.Count -gt 0) {
        $publicShortcuts | Remove-Item -Force -ErrorAction SilentlyContinue
        Log "  cleaned up Public Desktop: removed $($publicShortcuts.Count) shortcut(s)" "Green"
    }
}

# Unpin Store / Outlook / Mail / Edge. Win11 keeps these pins in the shell
# (not as .lnk files), so ask the shell to run each app's own "Unpin from
# taskbar" verb.
$unpinNames = @("Microsoft Store", "Outlook", "Outlook (new)", "Outlook (classic)", "Mail", "Microsoft Edge")
$unpinnedAny = $false
try {
    $shellApp = New-Object -ComObject Shell.Application
    $appsFolder = $shellApp.NameSpace("shell:::{4234d49b-0245-4df3-b780-3893943456e1}")
    foreach ($item in @($appsFolder.Items())) {
        if ($unpinNames -contains $item.Name) {
            $verb = @($item.Verbs()) | Where-Object { ($_.Name -replace '&', '') -match 'unpin from taskbar' } | Select-Object -First 1
            if ($verb) {
                $verb.DoIt()
                $unpinnedAny = $true
                Log "  unpinned from taskbar: $($item.Name)" "Green"
            }
        }
    }
    [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shellApp)
} catch {
    Log "  taskbar unpin via shell failed: $($_.Exception.Message)" "Yellow"
}
# .lnk-based pins (older builds / classic Outlook)
$lnkPins = Find-TaskbarPinsPath
if ($lnkPins) {
    Get-ChildItem $lnkPins -Filter "*.lnk" -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -match 'outlook|microsoft store|^store$|^mail$|edge' } |
        ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue; Log "  removed taskbar pin: $($_.BaseName)" "Green"; $unpinnedAny = $true }
}
if ($unpinnedAny) {
    Log "  taskbar pins removed (Explorer is not restarted; the taskbar refreshes by itself or at next sign-in)" "Gray"
}

# Remove all extra taskbar pins (keep only Brave, File Explorer, and PowerShell Admin)
$taskbarPath = Find-TaskbarPinsPath
if ($taskbarPath -and (Test-Path $taskbarPath)) {
    $taskbarPins = @(Get-ChildItem $taskbarPath -Filter "*.lnk" -ErrorAction SilentlyContinue)
    
    # First, remove all pins except Brave, File Explorer, PowerShell
    foreach ($pin in $taskbarPins) {
        $pinName = $pin.BaseName.ToLower()
        if ($pinName -notmatch "(brave|file explorer|explorer|powershell)") {
            Remove-Item $pin.FullName -Force -ErrorAction SilentlyContinue
            Log "  unpinned from taskbar: $($pin.BaseName)" "Gray"
        }
    }
    
    # Add PowerShell Admin to taskbar if not already pinned
    $psAdminPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    if (Test-Path $psAdminPath) {
        $psShortcutPath = Join-Path $taskbarPath "Windows PowerShell.lnk"
        if (-not (Test-Path $psShortcutPath)) {
            try {
                $shell = New-Object -ComObject WScript.Shell
                $shortcut = $shell.CreateShortcut($psShortcutPath)
                $shortcut.TargetPath = $psAdminPath
                $shortcut.Arguments = ""
                $shortcut.Description = "Windows PowerShell"
                $shortcut.Save()
                [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
                Log "  pinned to taskbar: Windows PowerShell" "Gray"
            } catch {
                # Silent fail if can't create
            }
        }
    }
}
