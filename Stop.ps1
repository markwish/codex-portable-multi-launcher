#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$appDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'app')).TrimEnd('\') + '\'
$mainExecutable = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'app\ChatGPT.exe'))

function Write-StopLog([string]$Message) {
    Write-Host "[$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss'))] $Message"
}

function Get-PortableProcesses {
    $processes = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop)
    return @($processes | Where-Object {
        $_.ExecutablePath -and
        ([IO.Path]::GetFullPath($_.ExecutablePath)).StartsWith($appDirectory, [StringComparison]::OrdinalIgnoreCase)
    })
}

try {
    Write-StopLog "Checking for processes running from $appDirectory"
    $running = @(Get-PortableProcesses)
    if ($running.Count -eq 0) {
        Write-StopLog 'No portable app processes are running from this folder.'
        exit 0
    }

    $processIds = ($running | ForEach-Object { $_.ProcessId }) -join ', '
    Write-StopLog "Found $($running.Count) portable app process(es). PID(s): $processIds"
    foreach ($processInfo in $running) {
        try {
            $process = Get-Process -Id $processInfo.ProcessId -ErrorAction Stop
            if ($process.MainWindowHandle -ne 0) {
                Write-StopLog "Requesting graceful exit from PID $($processInfo.ProcessId)."
                [void]$process.CloseMainWindow()
            }
        } catch {
            Write-StopLog "Could not send a close request to PID $($processInfo.ProcessId): $($_.Exception.Message)"
        }
    }

    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    do {
        Start-Sleep -Milliseconds 500
        $running = @(Get-PortableProcesses)
    } while ($running.Count -gt 0 -and [DateTime]::UtcNow -lt $deadline)

    if ($running.Count -eq 0) {
        Write-StopLog 'All portable app processes have exited.'
        exit 0
    }

    $processIds = ($running | ForEach-Object { $_.ProcessId }) -join ', '
    Write-StopLog "These portable app processes are still running. PID(s): $processIds"
    $answer = Read-Host 'Force stop the remaining processes from this portable app folder? (y/N)'
    if ($answer -notmatch '^y(es)?$') {
        Write-StopLog 'Remaining processes were left running.'
        exit 2
    }

    $remaining = @(Get-PortableProcesses)
    $sideProcesses = @($remaining | Where-Object {
        -not ([IO.Path]::GetFullPath($_.ExecutablePath)).Equals($mainExecutable, [StringComparison]::OrdinalIgnoreCase)
    })
    $mainProcesses = @($remaining | Where-Object {
        ([IO.Path]::GetFullPath($_.ExecutablePath)).Equals($mainExecutable, [StringComparison]::OrdinalIgnoreCase)
    })
    foreach ($processInfo in @($sideProcesses) + @($mainProcesses)) {
        try {
            Write-StopLog "Force stopping PID $($processInfo.ProcessId) ($($processInfo.Name))."
            Stop-Process -Id $processInfo.ProcessId -Force -ErrorAction Stop
        } catch {
            Write-StopLog "Could not stop PID $($processInfo.ProcessId): $($_.Exception.Message)"
        }
    }

    Start-Sleep -Milliseconds 500
    $remaining = @(Get-PortableProcesses)
    if ($remaining.Count -eq 0) {
        Write-StopLog 'All portable app processes have been stopped.'
        exit 0
    }

    $processIds = ($remaining | ForEach-Object { $_.ProcessId }) -join ', '
    Write-StopLog "Some portable app processes could not be stopped. PID(s): $processIds"
    exit 1
} catch {
    Write-StopLog "Could not inspect or stop portable app processes: $($_.Exception.Message)"
    exit 1
}
