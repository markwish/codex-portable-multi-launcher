function Read-AppVersionFromAsar([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try {
        $reader = New-Object IO.BinaryReader($stream)
        [void]$reader.ReadBytes(4)
        $headerTotal = $reader.ReadUInt32()
        [void]$reader.ReadUInt32()
        $jsonLength = $reader.ReadUInt32()
        if ($jsonLength -gt [int]::MaxValue) { throw 'The app.asar index is too large to read.' }

        $indexBytes = $reader.ReadBytes([int]$jsonLength)
        if ($indexBytes.Length -ne $jsonLength) { throw 'The app.asar index is incomplete.' }
        $indexJson = [Text.Encoding]::UTF8.GetString($indexBytes)
        if (-not ('CodexPortable.AsarIndex' -as [type])) {
            Add-Type -TypeDefinition @'
using System;

namespace CodexPortable
{
    public static class AsarIndex
    {
        public static int FindRootFileEntry(string json, string fileName)
        {
            int filesKey = json.IndexOf("\"files\"", StringComparison.Ordinal);
            if (filesKey < 0) return -1;
            int colon = json.IndexOf(':', filesKey + 7);
            int open = colon < 0 ? -1 : json.IndexOf('{', colon + 1);
            if (open < 0) return -1;

            int depth = 0;
            bool inString = false;
            bool escaped = false;
            for (int i = open; i < json.Length; i++)
            {
                char c = json[i];
                if (inString)
                {
                    if (escaped) escaped = false;
                    else if (c == '\\') escaped = true;
                    else if (c == '"') inString = false;
                    continue;
                }

                if (c == '"')
                {
                    if (depth == 1 &&
                        i + fileName.Length + 1 < json.Length &&
                        string.CompareOrdinal(json, i + 1, fileName, 0, fileName.Length) == 0 &&
                        json[i + fileName.Length + 1] == '"')
                    {
                        int j = i + fileName.Length + 2;
                        while (j < json.Length && char.IsWhiteSpace(json[j])) j++;
                        if (j < json.Length && json[j] == ':') return i;
                    }
                    inString = true;
                    continue;
                }

                if (c == '{') depth++;
                else if (c == '}' && --depth == 0) return -1;
            }
            return -1;
        }
    }
}
'@ | Out-Null
        }

        $packageKeyIndex = [CodexPortable.AsarIndex]::FindRootFileEntry($indexJson, 'package.json')
        if ($packageKeyIndex -lt 0) { throw 'The app.asar package.json entry is missing.' }
        $entryText = $indexJson.Substring($packageKeyIndex,
            [Math]::Min(2048, $indexJson.Length - $packageKeyIndex))
        $sizeMatch = [regex]::Match($entryText, '"size"\s*:\s*(?<value>\d+)')
        $offsetMatch = [regex]::Match($entryText, '"offset"\s*:\s*"(?<value>\d+)"')
        if (-not $sizeMatch.Success -or -not $offsetMatch.Success) {
            throw 'The app.asar package.json entry is incomplete.'
        }

        $packageSize = [int]$sizeMatch.Groups['value'].Value
        $packageOffset = [int64]$offsetMatch.Groups['value'].Value
        $stream.Position = 8 + $headerTotal + $packageOffset
        $packageBytes = $reader.ReadBytes($packageSize)
        if ($packageBytes.Length -ne $packageSize) { throw 'The app.asar package.json is incomplete.' }
        $package = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($packageBytes))
        $version = [string]$package.version
        if ($version -notmatch '^\d+(\.\d+){1,3}$') { throw "Invalid app version in app.asar: $version" }
        return $version
    } finally {
        $stream.Dispose()
    }
}

function Assert-UpdatePath([string]$Path) {
    $root = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\') + '\'
    $resolved = [IO.Path]::GetFullPath($Path)
    if (-not $resolved.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Update path is outside the portable folder: $resolved"
    }
}

function Move-UpdateDirectory([string]$Source, [string]$Destination) {
    Assert-UpdatePath $Source
    Assert-UpdatePath $Destination
    [IO.Directory]::Move($Source, $Destination)
}

function Compare-AppVersion([string]$Left, [string]$Right) {
    $leftParts = $Left.Split('.')
    $rightParts = $Right.Split('.')
    $partCount = [Math]::Max($leftParts.Length, $rightParts.Length)
    for ($index = 0; $index -lt $partCount; $index++) {
        $leftPart = if ($index -lt $leftParts.Length) { [long]$leftParts[$index] } else { 0L }
        $rightPart = if ($index -lt $rightParts.Length) { [long]$rightParts[$index] } else { 0L }
        if ($leftPart -gt $rightPart) { return 1 }
        if ($leftPart -lt $rightPart) { return -1 }
    }
    return 0
}

function Get-RemoteLatestAppVersion {
    Write-Log "Requesting the official version manifest: $versionManifestUrl"
    $headers = @{ 'Cache-Control' = 'no-cache'; Pragma = 'no-cache' }
    try {
        $response = Invoke-WebRequest -Uri $versionManifestUrl -Headers $headers -UseBasicParsing -TimeoutSec 5
    } catch {
        if ($_.Exception -is [Net.WebException] -and $_.Exception.Status -eq [Net.WebExceptionStatus]::Timeout) {
            throw [TimeoutException]::new('检查更新超时', $_.Exception)
        }
        throw
    }
    $manifest = ConvertFrom-Json -InputObject $response.Content
    $version = [string]$manifest.releaseVersion
    if ($version -notmatch '^\d+(\.\d+){1,3}$') {
        throw "The official update manifest returned an invalid app releaseVersion: $version"
    }
    Write-Log "Official latest app version: $version"
    return $version
}

function Get-UpdateStatus {
    $currentVersion = $null
    if (Test-Path -LiteralPath $appDirectory) {
        if (-not (Test-Path -LiteralPath $asarPath -PathType Leaf)) {
            throw "The current app folder is missing its version manifest: $asarPath"
        }
        Write-Log "Reading the installed app version from $asarPath."
        $currentVersion = Read-AppVersionFromAsar -Path $asarPath
    }
    Write-Log "Installed app version: $(if ($currentVersion) { $currentVersion } else { 'not installed' })"
    $latestVersion = Get-RemoteLatestAppVersion
    $updateAvailable = -not $currentVersion -or (Compare-AppVersion $currentVersion $latestVersion) -lt 0
    Write-Log "Update check completed. Update available: $updateAvailable"
    return [pscustomobject]@{
        currentVersion = $currentVersion
        latestVersion = $latestVersion
        updateAvailable = [bool]$updateAvailable
    }
}

function Get-MatchingStoreAppDirectory([string]$ExpectedVersion) {
    try {
        $packages = @(Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction Stop)
    } catch {
        Write-Log "Could not inspect the installed Store package; the normal download path will be used. $($_.Exception.Message)"
        return $null
    }

    foreach ($package in $packages) {
        if ($package.Name -ne 'OpenAI.Codex' -or -not $package.InstallLocation) { continue }
        $storeAppDirectory = Join-Path $package.InstallLocation 'app'
        $storeAsarPath = Join-Path $storeAppDirectory 'resources\app.asar'
        if (-not (Test-Path -LiteralPath $storeAsarPath -PathType Leaf)) {
            Write-Log "A registered Store package has no readable app version manifest: $storeAsarPath"
            continue
        }
        try {
            $storeVersion = Read-AppVersionFromAsar -Path $storeAsarPath
        } catch {
            Write-Log "Could not read an installed Store package version: $($_.Exception.Message)"
            continue
        }
        Write-Log "Installed Store app version: $storeVersion"
        if ((Compare-AppVersion $storeVersion $ExpectedVersion) -eq 0) {
            foreach ($required in (Join-Path $storeAppDirectory 'ChatGPT.exe'),
                (Join-Path $storeAppDirectory 'resources\codex.exe')) {
                if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
                    Write-Log "The matching Store app is missing a required file: $required"
                    continue
                }
            }
            if ((Test-Path -LiteralPath (Join-Path $storeAppDirectory 'ChatGPT.exe') -PathType Leaf) -and
                (Test-Path -LiteralPath (Join-Path $storeAppDirectory 'resources\codex.exe') -PathType Leaf)) {
                return $storeAppDirectory
            }
        }
    }
    return $null
}

function Get-NewestInstalledStoreApp {
    try {
        $packages = @(Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction Stop)
    } catch {
        Write-Log "Could not inspect the installed Store package before startup. $($_.Exception.Message)"
        return $null
    }

    $newest = $null
    foreach ($package in $packages) {
        if ($package.Name -ne 'OpenAI.Codex' -or -not $package.InstallLocation) { continue }
        $storeAppDirectory = Join-Path $package.InstallLocation 'app'
        $storeAsarPath = Join-Path $storeAppDirectory 'resources\app.asar'
        if (-not (Test-Path -LiteralPath $storeAsarPath -PathType Leaf)) {
            Write-Log "A registered Store package has no readable app version manifest: $storeAsarPath"
            continue
        }
        try {
            $storeVersion = Read-AppVersionFromAsar -Path $storeAsarPath
        } catch {
            Write-Log "Could not read an installed Store package version: $($_.Exception.Message)"
            continue
        }
        $requiredFilesExist = (Test-Path -LiteralPath (Join-Path $storeAppDirectory 'ChatGPT.exe') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $storeAppDirectory 'resources\codex.exe') -PathType Leaf)
        Write-Log "Installed Store app candidate: version=$storeVersion, complete=$requiredFilesExist, path=$storeAppDirectory"
        if (-not $requiredFilesExist) { continue }
        if ($null -eq $newest -or (Compare-AppVersion $storeVersion $newest.Version) -gt 0) {
            $newest = [pscustomobject]@{ Version = $storeVersion; Directory = $storeAppDirectory }
        }
    }
    return $newest
}

function Copy-StoreAppWithProgress([string]$Source, [string]$Destination, [string]$ProgressTitle) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $sourcePath = [IO.Path]::GetFullPath($Source).TrimEnd('\')
    $destinationPath = [IO.Path]::GetFullPath($Destination).TrimEnd('\')
    $destinationParent = [IO.Path]::GetDirectoryName($destinationPath)
    $driveRoot = [IO.Path]::GetPathRoot($destinationPath)
    $shortStageRoot = Join-Path $driveRoot ('.cpm-stage-' + [Guid]::NewGuid().ToString('N'))
    $copyPath = Join-Path $shortStageRoot 'app'
    $files = @(Get-ChildItem -LiteralPath $sourcePath -File -Recurse -Force -ErrorAction Stop)
    $directories = @(Get-ChildItem -LiteralPath $sourcePath -Directory -Recurse -Force -ErrorAction Stop)
    $totalBytes = [int64]0
    foreach ($file in $files) { $totalBytes += [int64]$file.Length }

    $form = New-Object Windows.Forms.Form
    $form.Text = $ProgressTitle
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = [Drawing.Size]::new(520, 142)
    $form.FormBorderStyle = 'FixedDialog'
    $form.ControlBox = $false
    $form.ShowInTaskbar = $true
    $form.TopMost = $true
    $status = New-Object Windows.Forms.Label
    $status.Text = '环境准备中：正在从本机 Store 版复制应用文件…'
    $status.SetBounds(18, 16, 484, 24)
    $bar = New-Object Windows.Forms.ProgressBar
    $bar.Minimum = 0
    $bar.Maximum = 100
    $bar.Style = 'Continuous'
    $bar.SetBounds(18, 48, 484, 22)
    $detail = New-Object Windows.Forms.Label
    $detail.Text = '正在准备复制…'
    $detail.SetBounds(18, 82, 484, 24)
    $form.Controls.AddRange(@($status, $bar, $detail))
    $form.Show()
    $form.Refresh()
    [Windows.Forms.Application]::DoEvents()

    $copiedBytes = [int64]0
    $copiedFiles = 0
    $lastLoggedPercent = -1
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        Write-Log "Using a short same-volume staging path to avoid Windows path-length limits: $copyPath"
        [IO.Directory]::CreateDirectory($copyPath) | Out-Null
        foreach ($directory in $directories) {
            $relativeDirectory = $directory.FullName.Substring($sourcePath.Length).TrimStart('\')
            [IO.Directory]::CreateDirectory((Join-Path $copyPath $relativeDirectory)) | Out-Null
        }

        $buffer = New-Object byte[] (1024 * 1024)
        foreach ($file in $files) {
            $relativePath = $file.FullName.Substring($sourcePath.Length).TrimStart('\')
            $targetPath = Join-Path $copyPath $relativePath
            [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($targetPath)) | Out-Null
            $inputStream = $null
            $outputStream = $null
            try {
                $inputShare = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
                $inputStream = [IO.FileStream]::new($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, $inputShare)
                $outputStream = [IO.FileStream]::new($targetPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
                while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $outputStream.Write($buffer, 0, $read)
                    $copiedBytes += $read
                    if ($totalBytes -gt 0) {
                        $percent = [int][Math]::Min(99, [Math]::Floor(($copiedBytes * 100.0) / $totalBytes))
                    } else {
                        $percent = [int][Math]::Min(99, [Math]::Floor((($copiedFiles + 1) * 100.0) / [Math]::Max(1, $files.Count)))
                    }
                    $bar.Value = $percent
                    $detail.Text = if ($totalBytes -gt 0) {
                        "{0}%  ·  已复制 {1:N0} / {2:N0} MB" -f $percent, ($copiedBytes / 1MB), ($totalBytes / 1MB)
                    } else {
                        "{0}%  ·  已处理 {1} / {2} 个文件" -f $percent, ($copiedFiles + 1), $files.Count
                    }
                    if ($percent -ge ($lastLoggedPercent + 10)) {
                        $lastLoggedPercent = [int]([Math]::Floor($percent / 10) * 10)
                        Write-Log "Local Store app preparation progress: $percent%."
                    }
                    [Windows.Forms.Application]::DoEvents()
                }
                $outputStream.Flush()
            } finally {
                if ($outputStream) { $outputStream.Dispose() }
                if ($inputStream) { $inputStream.Dispose() }
            }
            [IO.File]::SetLastWriteTimeUtc($targetPath, $file.LastWriteTimeUtc)
            $copiedFiles++
        }

        $timer.Stop()
        $bar.Value = 100
        $status.Text = '环境准备完成，正在启动…'
        $detail.Text = "已复制 $copiedFiles 个文件，用时 $($timer.Elapsed.ToString('mm\:ss'))"
        [Windows.Forms.Application]::DoEvents()
        Write-Log "Local Store app copy completed: $copiedFiles files, $($copiedBytes / 1MB) MB, elapsed $($timer.Elapsed)."
        if (Test-Path -LiteralPath $destinationPath) { throw "The Store app copy destination already exists: $destinationPath" }
        [IO.Directory]::CreateDirectory($destinationParent) | Out-Null
        Write-Log "Moving the completed app directory from the short staging path into the update workspace: $destinationPath"
        [IO.Directory]::Move($copyPath, $destinationPath)
        Start-Sleep -Milliseconds 450
    } catch {
        $timer.Stop()
        Write-Log "Local Store app copy failed after $copiedFiles files and $($copiedBytes / 1MB) MB: $($_.Exception.Message)"
        throw
    } finally {
        $form.Close()
        $form.Dispose()
        if (Test-Path -LiteralPath $shortStageRoot) {
            try {
                Remove-Item -LiteralPath $shortStageRoot -Recurse -Force -ErrorAction Stop
                Write-Log "Removed short Store app staging directory: $shortStageRoot"
            } catch {
                Write-Log "Could not remove short Store app staging directory ${shortStageRoot}: $($_.Exception.Message)"
            }
        }
    }
}

function Get-RunningAppProcesses {
    if (-not (Test-Path -LiteralPath $appExe -PathType Leaf)) { return @() }
    $expectedPath = [IO.Path]::GetFullPath($appExe)
    return @(Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue | Where-Object {
        $_.Path -and [IO.Path]::GetFullPath($_.Path).Equals($expectedPath, [StringComparison]::OrdinalIgnoreCase)
    })
}

function Close-RunningAppProcesses {
    $running = @(Get-RunningAppProcesses)
    if ($running.Count -eq 0) {
        Write-Log 'No running portable app processes need to be closed.'
        return
    }
    Write-Log "Requesting graceful exit for $($running.Count) portable app process(es)."

    foreach ($process in $running | Where-Object { $_.MainWindowHandle -ne 0 }) {
        try {
            Write-Log "Sending close request to process $($process.Id)."
            [void]$process.CloseMainWindow()
        } catch { Write-Log "Could not send close request to process $($process.Id): $($_.Exception.Message)" }
    }

    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    do {
        Start-Sleep -Milliseconds 500
        $running = @(Get-RunningAppProcesses)
    } while ($running.Count -gt 0 -and [DateTime]::UtcNow -lt $deadline)

    if ($running.Count -gt 0) {
        $processIds = ($running | ForEach-Object { $_.Id }) -join ', '
        Write-Log "App exit wait timed out. Remaining process IDs: $processIds"
        throw "Codex did not exit within 45 seconds. Close the remaining app window(s) and retry. Process ID(s): $processIds"
    }
    Write-Log 'All portable app processes exited.'
}

function Download-UpdatePackage([string]$Uri, [string]$Destination, [string]$ProgressTitle) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $estimatedBytes = [int64](737.86 * 1MB)
    $form = New-Object Windows.Forms.Form
    $form.Text = $ProgressTitle
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = [Drawing.Size]::new(520, 132)
    $form.FormBorderStyle = 'FixedDialog'
    $form.ControlBox = $false
    $form.ShowInTaskbar = $true
    $form.TopMost = $true

    $status = New-Object Windows.Forms.Label
    $status.Text = '正在连接更新服务器…'
    $status.SetBounds(18, 16, 484, 22)
    $bar = New-Object Windows.Forms.ProgressBar
    $bar.Minimum = 0
    $bar.Maximum = 100
    $bar.Style = 'Continuous'
    $bar.SetBounds(18, 45, 484, 22)
    $detail = New-Object Windows.Forms.Label
    $detail.Text = '正在准备下载…'
    $detail.SetBounds(18, 77, 484, 22)
    $form.Controls.AddRange(@($status, $bar, $detail))
    $form.Show()
    $form.Refresh()
    [Windows.Forms.Application]::DoEvents()

    $request = $null
    $response = $null
    $responseTask = $null
    $inputStream = $null
    $outputStream = $null
    $downloaded = [int64]0
    $lastLoggedPercent = -1
    $completed = $false
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        Write-Log "Starting package download from $Uri"
        Write-Log "Download destination: $Destination"
        $request = [Net.HttpWebRequest]::Create($Uri)
        $request.Method = 'GET'
        $request.Timeout = 30000
        $request.ReadWriteTimeout = 600000
        $request.AllowAutoRedirect = $true
        $responseTask = $request.GetResponseAsync()
        $connectTimer = [Diagnostics.Stopwatch]::StartNew()
        while (-not $responseTask.IsCompleted) {
            [Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 50
            if ($connectTimer.Elapsed.TotalSeconds -ge 30) {
                $request.Abort()
                throw 'Timed out after 30 seconds while connecting to the update server.'
            }
        }
        $connectTimer.Stop()
        $response = $responseTask.GetAwaiter().GetResult()
        Write-Log "Update server responded in $($connectTimer.Elapsed)."

        $totalBytes = [int64]$response.ContentLength
        $usingEstimate = $totalBytes -le 0
        if ($usingEstimate) {
            $totalBytes = $estimatedBytes
            Write-Log 'The server did not provide Content-Length; using the 737.86 MB estimate for the progress display.'
        } else {
            Write-Log ("Server Content-Length: {0:N2} MB ({1} bytes)." -f ($totalBytes / 1MB), $totalBytes)
        }

        $form.Text = '正在下载更新包'
        $inputStream = $response.GetResponseStream()
        $outputStream = [IO.File]::Open($Destination, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $buffer = New-Object byte[] (1024 * 1024)
        while ($true) {
            $readTask = $inputStream.ReadAsync($buffer, 0, $buffer.Length)
            $readTimer = [Diagnostics.Stopwatch]::StartNew()
            while (-not $readTask.IsCompleted) {
                [Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 25
                if ($readTimer.Elapsed.TotalSeconds -ge 600) {
                    $request.Abort()
                    throw 'Timed out after 10 minutes while waiting for download data.'
                }
            }
            $readTimer.Stop()
            $read = $readTask.GetAwaiter().GetResult()
            if ($read -le 0) { break }
            $outputStream.Write($buffer, 0, $read)
            $downloaded += $read
            $percent = [int][Math]::Min(99, [Math]::Floor(($downloaded * 100.0) / $totalBytes))
            $bar.Value = $percent
            $sizeLabel = if ($usingEstimate) { '估算' } else { '总计' }
            $detail.Text = ("{0}%  ·  已下载 {1:N2} / {2:N2} MB（{3}）" -f $percent, ($downloaded / 1MB), ($totalBytes / 1MB), $sizeLabel)
            if ($percent -ge ($lastLoggedPercent + 10)) {
                $lastLoggedPercent = [int]([Math]::Floor($percent / 10) * 10)
                Write-Log ("Download progress: {0}% ({1:N2} / {2:N2} MB)." -f $percent, ($downloaded / 1MB), ($totalBytes / 1MB))
            }
            [Windows.Forms.Application]::DoEvents()
        }
        if (-not $usingEstimate -and $downloaded -ne $totalBytes) {
            throw "The downloaded package is incomplete: received $downloaded bytes, expected $totalBytes bytes."
        }
        $outputStream.Flush()
        $completed = $true
        $timer.Stop()
        $bar.Value = 100
        $status.Text = '下载完成'
        $detail.Text = ("已下载 {0:N2} MB，用时 {1:mm\:ss}" -f ($downloaded / 1MB), $timer.Elapsed)
        [Windows.Forms.Application]::DoEvents()
        Write-Log ("Package download completed: {0:N2} MB in {1}." -f ($downloaded / 1MB), $timer.Elapsed)
    } catch {
        $timer.Stop()
        Write-Log "Package download failed after $downloaded bytes: $($_.Exception.Message)"
        throw
    } finally {
        if ($request) { $request.Abort() }
        if ($outputStream) { $outputStream.Dispose() }
        if ($inputStream) { $inputStream.Dispose() }
        if ($response) { $response.Dispose() }
        if ($form) {
            if (-not $completed) {
                $form.Close()
            } else {
                Start-Sleep -Milliseconds 700
                $form.Close()
            }
            $form.Dispose()
        }
    }
}

function Update-App([string]$ExpectedVersion, [string]$StoreAppDirectory) {
    Write-Log "Update requested for version $ExpectedVersion."
    $mutexHash = [Security.Cryptography.SHA256]::Create()
    try {
        $pathBytes = [Text.Encoding]::UTF8.GetBytes($PSScriptRoot.ToLowerInvariant())
        $hash = [BitConverter]::ToString($mutexHash.ComputeHash($pathBytes)).Replace('-', '')
    } finally {
        $mutexHash.Dispose()
    }
    $mutex = New-Object System.Threading.Mutex($false, "Local\CodexPortableUpdate_$hash")
    $mutexAcquired = $false
    $updateDirectory = Join-Path $PSScriptRoot ('.update-' + [Guid]::NewGuid().ToString('N'))
    $preserveWorkspace = $false

    try {
        try {
            $mutexAcquired = $mutex.WaitOne(0)
        } catch [Threading.AbandonedMutexException] {
            $mutexAcquired = $true
        }
        if (-not $mutexAcquired) { throw 'Another updater is already running for this folder.' }
        Write-Log 'Update lock acquired.'

        $currentVersion = $null
        if (Test-Path -LiteralPath $appDirectory) {
            if (-not (Test-Path -LiteralPath $asarPath -PathType Leaf)) {
                throw "The current app folder is missing its version manifest: $asarPath"
            }
            $currentVersion = Read-AppVersionFromAsar -Path $asarPath
        }
        Close-RunningAppProcesses

        Write-Log "Creating update workspace on the app drive: $updateDirectory"
        Assert-UpdatePath $updateDirectory
        New-Item -ItemType Directory -Path $updateDirectory -Force | Out-Null
        Write-Log 'Preparing the package extraction directory.'
        $packageDirectory = Join-Path $updateDirectory 'package'
        New-Item -ItemType Directory -Path $packageDirectory -Force | Out-Null

        $stagedApp = Join-Path $packageDirectory 'app'
        if ($StoreAppDirectory) {
            $StoreAppDirectory = [IO.Path]::GetFullPath($StoreAppDirectory)
            $storeAsarPath = Join-Path $StoreAppDirectory 'resources\app.asar'
            if (-not (Test-Path -LiteralPath $storeAsarPath -PathType Leaf)) {
                throw 'The matching Store app is no longer available. Run the update check again.'
            }
            Write-Log "Reading the version of the local Store app: $storeAsarPath"
            $downloadedVersion = Read-AppVersionFromAsar -Path $storeAsarPath
            if ((Compare-AppVersion $downloadedVersion $ExpectedVersion) -ne 0) {
                throw "The local Store app changed during update startup (found $downloadedVersion, expected $ExpectedVersion). Run the update check again."
            }
            foreach ($required in (Join-Path $StoreAppDirectory 'ChatGPT.exe'),
                (Join-Path $StoreAppDirectory 'resources\codex.exe')) {
                if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
                    throw "The local Store app is missing a required file: $required"
                }
            }
            Write-Log "Copying the Store app locally from $StoreAppDirectory to $stagedApp. No package download is needed."
            $copyTimer = [Diagnostics.Stopwatch]::StartNew()
            $copyTitle = if ($currentVersion) { 'Codex Profile Manager · 更新' } else { 'Codex Profile Manager · 环境准备中' }
            Copy-StoreAppWithProgress -Source $StoreAppDirectory -Destination $stagedApp -ProgressTitle $copyTitle
            $copyTimer.Stop()
            Write-Log "Local Store app copy completed in $($copyTimer.Elapsed)."
        } else {
            $msixPath = Join-Path $updateDirectory 'ChatGPT-x64.msix'
            Download-UpdatePackage -Uri 'https://persistent.oaistatic.com/codex-app-prod/ChatGPT-x64.msix' `
                -Destination $msixPath -ProgressTitle 'Codex Profile Manager · 更新'

            $tarPath = Join-Path $env:SystemRoot 'System32\tar.exe'
            if (-not (Test-Path -LiteralPath $tarPath -PathType Leaf)) { throw 'Windows tar.exe was not found.' }
            Write-Log 'Reading the app version from the downloaded package.'
            $versionReadTimer = [Diagnostics.Stopwatch]::StartNew()
            & $tarPath -xf $msixPath -C $packageDirectory 'app/resources/app.asar'
            if ($LASTEXITCODE -ne 0) { throw "Could not read app.asar from the MSIX (tar exit $LASTEXITCODE)." }
            $downloadedAsar = Join-Path $packageDirectory 'app\resources\app.asar'
            $downloadedVersion = Read-AppVersionFromAsar -Path $downloadedAsar
            $versionReadTimer.Stop()
            Write-Log "Package version inspection completed in $($versionReadTimer.Elapsed)."
            Write-Log "Downloaded package app version: $downloadedVersion"

            Write-Log 'Extracting the app folder into the same-drive update workspace.'
            $extractTimer = [Diagnostics.Stopwatch]::StartNew()
            & $tarPath -xf $msixPath -C $packageDirectory app
            if ($LASTEXITCODE -ne 0) { throw "Could not extract the app folder (tar exit $LASTEXITCODE)." }
            $extractTimer.Stop()
            Write-Log "App extraction completed in $($extractTimer.Elapsed)."
        }

        if ((Compare-AppVersion $downloadedVersion $ExpectedVersion) -ne 0) {
            throw "The update manifest reports version $ExpectedVersion, but the selected app source contains app version $downloadedVersion. No files were changed."
        }
        if ($currentVersion -and (Compare-AppVersion $downloadedVersion $currentVersion) -le 0) {
            if ((Compare-AppVersion $downloadedVersion $currentVersion) -lt 0) {
                throw "The downloaded app version $downloadedVersion is older than the installed version $currentVersion. No files were changed."
            }
            Write-Log "The downloaded app version is already installed ($currentVersion). No files were changed."
            return
        }

        foreach ($required in (Join-Path $stagedApp 'ChatGPT.exe'), (Join-Path $stagedApp 'resources\codex.exe')) {
            if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
                throw "The downloaded MSIX is missing required app file: $required"
            }
        }
        Write-Log 'Required app files were found in the extracted package.'

        $backupDirectory = $null
        if ($currentVersion) {
            $backupVersion = $currentVersion
            if ($currentVersion.Split('.').Length -eq 3) { $backupVersion = "$currentVersion.0" }
            $backupDirectory = Join-Path $PSScriptRoot "app.backup-$backupVersion"
            $displacedBackup = Join-Path $updateDirectory 'displaced-backup'
            try {
                if (Test-Path -LiteralPath $backupDirectory) {
                    Write-Log "Moving the existing backup into the update workspace: $backupDirectory"
                    Move-UpdateDirectory $backupDirectory $displacedBackup
                }
                Write-Log "Moving the installed app into its backup: $backupDirectory"
                Move-UpdateDirectory $appDirectory $backupDirectory
                try {
                    Write-Log 'Moving the extracted app into the live app folder (same drive).'
                    Move-UpdateDirectory $stagedApp $appDirectory
                } catch {
                    Write-Log "Could not install the staged app; restoring the previous app: $($_.Exception.Message)"
                    try {
                        Move-UpdateDirectory $backupDirectory $appDirectory
                        Write-Log 'The previous app was restored.'
                    } catch {
                        $preserveWorkspace = $true
                        Write-Log "App recovery failed. Previous app remains at $backupDirectory. Update workspace retained at $updateDirectory."
                        throw
                    }
                    throw
                }
            } catch {
                if ((Test-Path -LiteralPath $displacedBackup) -and
                    -not (Test-Path -LiteralPath $backupDirectory)) {
                    Write-Log 'Restoring the previous backup after an incomplete update.'
                    try {
                        Move-UpdateDirectory $displacedBackup $backupDirectory
                    } catch {
                        $preserveWorkspace = $true
                        Write-Log "Backup recovery failed. Update workspace retained at $updateDirectory."
                        throw
                    }
                }
                throw
            }
        } else {
            Write-Log 'Moving the extracted app into the live app folder (same drive).'
            Move-UpdateDirectory $stagedApp $appDirectory
        }
        Write-Log "App files replaced successfully with version $downloadedVersion."

        $allBackups = @(Get-ChildItem -LiteralPath $PSScriptRoot -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'app.backup-*' } |
            Sort-Object LastWriteTime -Descending)
        $preservedBackup = $backupDirectory
        if (-not $preservedBackup -and $allBackups.Count -gt 0) {
            $preservedBackup = $allBackups[0].FullName
            Write-Log "No installed app was available to back up; retaining the newest existing backup: $preservedBackup"
        }
        foreach ($retiredBackup in $allBackups | Where-Object { $_.FullName -ne $preservedBackup }) {
            Write-Log "Removing older backup: $($retiredBackup.FullName)"
            try {
                Assert-UpdatePath $retiredBackup.FullName
                Remove-Item -LiteralPath $retiredBackup.FullName -Recurse -Force -ErrorAction Stop
                Write-Log "Removed older backup: $($retiredBackup.FullName)"
            } catch {
                Write-Log "Could not remove older backup $($retiredBackup.FullName): $($_.Exception.Message)"
            }
        }
    } catch {
        Write-Log "App update failed: $($_.Exception.Message)"
        throw
    } finally {
        if ($preserveWorkspace) {
            Write-Log "Skipping cleanup to preserve recovery files: $updateDirectory"
        } elseif (Test-Path -LiteralPath $updateDirectory) {
            Write-Log "Cleaning update workspace: $updateDirectory"
            $cleanupTimer = [Diagnostics.Stopwatch]::StartNew()
            Assert-UpdatePath $updateDirectory
            Remove-Item -LiteralPath $updateDirectory -Recurse -Force -ErrorAction SilentlyContinue
            $cleanupTimer.Stop()
            if (Test-Path -LiteralPath $updateDirectory) {
                Write-Log "Update workspace cleanup is incomplete after $($cleanupTimer.Elapsed)."
            } else {
                Write-Log "Update workspace cleanup completed in $($cleanupTimer.Elapsed)."
            }
        }
        if ($mutexAcquired) {
            $mutex.ReleaseMutex()
            Write-Log 'Update lock released.'
        }
        $mutex.Dispose()
    }
    Write-Log "Updated to app version $downloadedVersion."
}
