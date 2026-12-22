#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$appDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'app')).TrimEnd('\') + '\'
$mainExecutable = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'app\ChatGPT.exe'))

function Write-StopLog([string]$Message) {
    Write-Host "[$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss'))] $Message"
}

. (Join-Path $PSScriptRoot 'Processes.ps1')

function Initialize-WindowApi {
    if ('PortableStop.NativeWindows' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace PortableStop {
    public sealed class AppWindow {
        public long Handle;
        public uint ProcessId;
        public string Title;
    }

    public static class NativeWindows {
        private delegate bool EnumWindowProc(IntPtr handle, IntPtr state);
        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool EnumWindows(EnumWindowProc callback, IntPtr state);
        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr handle);
        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr handle, out uint processId);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowTextLength(IntPtr handle);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowText(IntPtr handle, StringBuilder text, int capacity);
        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool PostMessage(IntPtr handle, uint message, IntPtr wParam, IntPtr lParam);

        public static AppWindow[] List(uint[] processIds) {
            var allowed = new HashSet<uint>(processIds);
            var windows = new List<AppWindow>();
            if (!EnumWindows(delegate(IntPtr handle, IntPtr state) {
                uint processId;
                GetWindowThreadProcessId(handle, out processId);
                if (allowed.Contains(processId) && IsWindowVisible(handle)) {
                    var title = new StringBuilder(GetWindowTextLength(handle) + 1);
                    GetWindowText(handle, title, title.Capacity);
                    windows.Add(new AppWindow {
                        Handle = handle.ToInt64(), ProcessId = processId, Title = title.ToString()
                    });
                }
                return true;
            }, IntPtr.Zero)) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return windows.ToArray();
        }

        public static bool IsVisible(long handle, uint expectedProcessId) {
            uint processId;
            return GetWindowThreadProcessId(new IntPtr(handle), out processId) != 0
                && processId == expectedProcessId && IsWindowVisible(new IntPtr(handle));
        }

        public static void RequestClose(long handle, uint expectedProcessId) {
            if (!IsVisible(handle, expectedProcessId)) { return; }
            if (!PostMessage(new IntPtr(handle), 0x0010, IntPtr.Zero, IntPtr.Zero)) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
        }
    }
}
'@
}

function Get-PortableWindows([object[]]$Processes) {
    $processIds = [uint32[]]@($Processes | ForEach-Object { $_.ProcessId })
    return @([PortableStop.NativeWindows]::List($processIds) | Sort-Object ProcessId, Handle)
}

function Get-StopItems([object[]]$Processes, [object[]]$Windows) {
    $profileByProcessId = @{}
    $visibleProfiles = @{}
    $visibleProcessIds = @{}
    foreach ($processInfo in $Processes) { $profileByProcessId[[int]$processInfo.ProcessId] = $processInfo.ProfileName }
    foreach ($window in $Windows) {
        $profileName = $profileByProcessId[[int]$window.ProcessId]
        if ($profileName) { $visibleProfiles[$profileName] = $true }
        $visibleProcessIds[[int]$window.ProcessId] = $true
        [pscustomobject]@{ Type = 'Window'; ProfileName = $profileName; Window = $window }
    }
    foreach ($group in @($Processes | Where-Object { $_.ProfileName } | Group-Object ProfileName | Sort-Object Name)) {
        if (-not $visibleProfiles.ContainsKey($group.Name)) {
            [pscustomobject]@{ Type = 'Background'; ProfileName = $group.Name; ProcessCount = $group.Count }
        }
    }
    foreach ($processInfo in @($Processes | Where-Object { -not $_.ProfileName } | Sort-Object ProcessId)) {
        if (-not $visibleProcessIds.ContainsKey([int]$processInfo.ProcessId)) {
            [pscustomobject]@{
                Type = 'Background'; ProfileName = $null; ProcessId = $processInfo.ProcessId
                CreationDate = $processInfo.CreationDate; ProcessCount = 1
            }
        }
    }
}

function Get-BackgroundSelectionProcesses($Selection, [object[]]$PreviousProcesses = @()) {
    $previousById = @{}
    foreach ($processInfo in $PreviousProcesses) { $previousById[[int]$processInfo.ProcessId] = $processInfo }
    return @(Get-PortableProcesses | Where-Object {
        $previous = $previousById[[int]$_.ProcessId]
        ($Selection.ProfileName -and $_.ProfileName -ieq $Selection.ProfileName) -or
        (-not $Selection.ProfileName -and $_.ProcessId -eq $Selection.ProcessId -and $_.CreationDate -eq $Selection.CreationDate) -or
        ($previous -and $_.CreationDate -eq $previous.CreationDate)
    })
}

function Stop-PortableProcessSet([object[]]$Processes) {
    # Keep a snapshot so stopping a parent cannot lose ownership of its children.
    $ordered = @($Processes | Sort-Object @{ Expression = {
        ([IO.Path]::GetFullPath($_.ExecutablePath)).Equals($mainExecutable, [StringComparison]::OrdinalIgnoreCase)
    } }, ProcessId)
    foreach ($processInfo in $ordered) {
        $process = $null
        try {
            $process = Get-Process -Id $processInfo.ProcessId -ErrorAction SilentlyContinue
            if ($null -eq $process) { continue }
            # Retain this process handle and verify identity before terminating it.
            $null = $process.Handle
            if ($process.HasExited) { continue }
            if (-not $processInfo.CreationDate -or -not $process.Path -or
                -not ([IO.Path]::GetFullPath($process.Path)).Equals($processInfo.ExecutablePath, [StringComparison]::OrdinalIgnoreCase) -or
                ($process.StartTime.ToUniversalTime() - $processInfo.CreationDate.ToUniversalTime()).Duration().TotalMilliseconds -gt 1) {
                Write-StopLog "进程 PID $($processInfo.ProcessId) 的身份已变化或无法确认，已跳过。"
                continue
            }
            Write-StopLog "正在强制停止进程 PID $($processInfo.ProcessId)（$($processInfo.Name)）。"
            $process.Kill()
        } catch {
            Write-StopLog "停止进程 PID $($processInfo.ProcessId) 失败：$($_.Exception.Message)"
        } finally {
            if ($null -ne $process) { $process.Dispose() }
        }
    }
}

try {
    Write-StopLog "正在检查当前便携目录的进程：$appDirectory"
    $running = @(Get-PortableProcesses)
    if ($running.Count -eq 0) {
        Write-StopLog '当前便携目录没有正在运行的应用进程。'
        exit 0
    }

    Write-StopLog "找到 $($running.Count) 个便携版应用进程。"
    Initialize-WindowApi
    $windows = @(Get-PortableWindows $running)
    $items = @(Get-StopItems $running $windows)
    Write-Host ''
    for ($index = 0; $index -lt $items.Count; $index++) {
        $item = $items[$index]
        $profileName = $item.ProfileName
        if (-not $profileName) { $profileName = '（未知 profile）' }
        if ($item.Type -eq 'Background') {
            $details = if ($item.ProfileName) { "$($item.ProcessCount) 个进程" } else { "进程 PID $($item.ProcessId)" }
            Write-Host ('  [{0}] {1} | 后台运行（无可见窗口，{2}）' -f ($index + 1), $profileName, $details)
            continue
        }
        $window = $item.Window
        $title = ($window.Title -replace '[\r\n\t]', ' ').Trim()
        if (-not $title) { $title = '（无标题）' }
        Write-Host ('  [{0}] {1} | 窗口运行中：{2}（进程 PID {3}，窗口 0x{4:X}）' -f ($index + 1), $profileName, $title, $window.ProcessId, $window.Handle)
    }
    if ($windows.Count -eq 0) {
        Write-StopLog '没有可见窗口，应用可能仍在托盘或后台运行。'
    }
    Write-Host ''
    Write-Host '  [a] 停止当前便携目录的全部应用进程'
    Write-Host '  [q] 取消（直接回车也可取消）'
    do {
        Write-Host ''
        $choice = (Read-Host '请输入编号选择窗口或后台实例，输入 a 停止全部，输入 q 或直接回车取消').Trim()
        if (-not $choice -or $choice -ieq 'q') {
            Write-StopLog '已取消，未发送关闭请求。'
            exit 0
        }
        if ($choice -ieq 'a') { break }
        $number = 0
        if ([int]::TryParse($choice, [ref]$number) -and $number -ge 1 -and $number -le $items.Count) {
            break
        }
        Write-Host '输入无效，请输入列表中的编号、a 或 q。'
    } while ($true)

    # Recheck process paths after the user has made a selection.
    $running = @(Get-PortableProcesses)
    if ($choice -ine 'a') {
        $selection = $items[$number - 1]
        if ($selection.Type -eq 'Background') {
            $targets = @(Get-BackgroundSelectionProcesses $selection)
            if ($targets.Count -eq 0) {
                Write-StopLog '所选后台实例已经退出。'
                exit 0
            }
            if (@(Get-PortableWindows $targets).Count -gt 0) {
                Write-StopLog '所选实例已出现可见窗口，请重新运行脚本选择。'
                exit 2
            }
            $label = if ($selection.ProfileName) { $selection.ProfileName } else { "未知 profile 的进程 PID $($selection.ProcessId)" }
            Write-StopLog "所选后台实例：$label，共 $($targets.Count) 个进程，PID：$(($targets | ForEach-Object { $_.ProcessId }) -join ', ')"
            $answer = Read-Host "是否强制停止 $label 的后台进程？输入 y 确认，直接回车取消（y/N）"
            if ($answer -notmatch '^y(es)?$') {
                Write-StopLog '已取消，后台进程继续运行。'
                exit 2
            }
            $targets = @(Get-BackgroundSelectionProcesses $selection)
            if (@(Get-PortableWindows $targets).Count -gt 0) {
                Write-StopLog '所选实例已出现可见窗口，已取消强制停止，请重新运行脚本选择。'
                exit 2
            }
            Stop-PortableProcessSet $targets
            Start-Sleep -Milliseconds 500
            $remaining = @(Get-BackgroundSelectionProcesses $selection $targets)
            if ($remaining.Count -eq 0) {
                Write-StopLog "$label 的后台进程已停止。"
                exit 0
            }
            Write-StopLog "$label 仍有 $($remaining.Count) 个后台进程未停止，请重新运行脚本检查。"
            exit 1
        }
        $selected = $selection.Window
        if (@($running | Where-Object { $_.ProcessId -eq $selected.ProcessId }).Count -eq 0) {
            Write-StopLog '所选窗口对应的进程已经退出。'
            exit 0
        }
        Write-StopLog "正在请求关闭窗口 0x$($selected.Handle.ToString('X'))（进程 PID $($selected.ProcessId)）。"
        [PortableStop.NativeWindows]::RequestClose($selected.Handle, $selected.ProcessId)
        $deadline = [DateTime]::UtcNow.AddSeconds(45)
        while ([PortableStop.NativeWindows]::IsVisible($selected.Handle, $selected.ProcessId)) {
            if ([DateTime]::UtcNow -ge $deadline) {
                Write-StopLog '所选窗口在 45 秒内未关闭。为避免影响同进程的其他窗口，未强制停止进程。'
                exit 2
            }
            Start-Sleep -Milliseconds 500
        }
        Write-StopLog '所选窗口已关闭或隐藏，后台进程可能仍在运行。'
        exit 0
    }

    foreach ($window in @(Get-PortableWindows $running)) {
        try {
            Write-StopLog "正在请求关闭窗口 0x$($window.Handle.ToString('X'))（进程 PID $($window.ProcessId)）。"
            [PortableStop.NativeWindows]::RequestClose($window.Handle, $window.ProcessId)
        } catch {
            Write-StopLog "发送关闭请求失败：$($_.Exception.Message)"
        }
    }

    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    do {
        Start-Sleep -Milliseconds 500
        $running = @(Get-PortableProcesses)
    } while ($running.Count -gt 0 -and [DateTime]::UtcNow -lt $deadline)

    if ($running.Count -eq 0) {
        Write-StopLog '当前便携目录的全部应用进程已退出。'
        exit 0
    }

    $processIds = ($running | ForEach-Object { $_.ProcessId }) -join ', '
    Write-StopLog "以下便携版应用进程仍在运行，PID：$processIds"
    $answer = Read-Host '是否强制停止当前便携目录中剩余的应用进程？输入 y 确认，直接回车取消（y/N）'
    if ($answer -notmatch '^y(es)?$') {
        Write-StopLog '已取消强制停止，剩余进程继续运行。'
        exit 2
    }

    $remaining = @(Get-PortableProcesses)
    Stop-PortableProcessSet $remaining

    Start-Sleep -Milliseconds 500
    $remaining = @(Get-PortableProcesses)
    if ($remaining.Count -eq 0) {
        Write-StopLog '当前便携目录的全部应用进程已停止。'
        exit 0
    }

    $processIds = ($remaining | ForEach-Object { $_.ProcessId }) -join ', '
    Write-StopLog "部分便携版应用进程未能停止，PID：$processIds"
    exit 1
} catch {
    Write-StopLog "检查或停止便携版应用进程失败：$($_.Exception.Message)"
    exit 1
}
