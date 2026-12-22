#Requires -Version 5.1

function Get-CommandLineProfileName([string]$CommandLine) {
    $argument = [regex]::Match($CommandLine,
        '(?i)(?:^|\s)(?:"--user-data-dir=(?<path>[^"]+)"|--user-data-dir(?:=|\s+)(?:"(?<path>[^"]+)"|(?<path>[^\s"]+)))(?=\s|$)')
    if (-not $argument.Success) { return $null }

    try {
        $dataPath = $argument.Groups['path'].Value
        if (-not [IO.Path]::IsPathRooted($dataPath)) { return $null }
        $dataDirectory = [IO.DirectoryInfo]::new([IO.Path]::GetFullPath($dataPath))
        $profileDirectory = $dataDirectory.Parent
        $root = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
        if ($dataDirectory.Name -ieq 'desktop-data' -and $profileDirectory -and
            $profileDirectory.Name -match '^profile-.+' -and $profileDirectory.Parent -and
            $profileDirectory.Parent.FullName.TrimEnd('\').Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
            return $profileDirectory.Name
        }
    } catch {
        # A missing or invalid command-line path cannot establish profile ownership.
    }
    return $null
}

function Get-PortableProcessProfile($ProcessInfo, [hashtable]$ProcessById) {
    $visited = @{}
    while ($null -ne $ProcessInfo -and -not $visited.ContainsKey([int]$ProcessInfo.ProcessId)) {
        $visited[[int]$ProcessInfo.ProcessId] = $true
        $name = Get-CommandLineProfileName $ProcessInfo.CommandLine
        if ($name) { return $name }
        $ProcessInfo = $ProcessById[[int]$ProcessInfo.ParentProcessId]
    }
    return $null
}

function Get-PortableProcesses([string]$ProfileName) {
    $appPrefix = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'app')).TrimEnd('\') + '\'
    $processes = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop | Where-Object {
        $_.ExecutablePath -and
        ([IO.Path]::GetFullPath($_.ExecutablePath)).StartsWith($appPrefix, [StringComparison]::OrdinalIgnoreCase)
    })
    $processById = @{}
    foreach ($processInfo in $processes) { $processById[[int]$processInfo.ProcessId] = $processInfo }
    foreach ($processInfo in $processes) {
        $name = Get-PortableProcessProfile $processInfo $processById
        if ($ProfileName -and $name -ine $ProfileName) { continue }
        [pscustomobject]@{
            ProcessId = [int]$processInfo.ProcessId
            ParentProcessId = [int]$processInfo.ParentProcessId
            Name = $processInfo.Name
            ExecutablePath = $processInfo.ExecutablePath
            CommandLine = $processInfo.CommandLine
            ProfileName = $name
            CreationDate = $processInfo.CreationDate
        }
    }
}

function New-ProfileLaunchMutex([string]$ProfileName) {
    $profilePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $ProfileName)).TrimEnd('\').ToUpperInvariant()
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $identity = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($profilePath))).Replace('-', '')
    } finally {
        $hash.Dispose()
    }
    return [Threading.Mutex]::new($false, ('Local\CodexPortableProfile-' + $identity))
}
