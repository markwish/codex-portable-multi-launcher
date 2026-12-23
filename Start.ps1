#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Profile,
    [string]$LauncherName,
    [switch]$ManagerLaunch
)

if ([string]::IsNullOrWhiteSpace($Profile) -and $LauncherName -match '^Start-(?<profile>.+)$') {
    $Profile = $Matches['profile']
}

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$appDirectory = Join-Path $PSScriptRoot 'app'
$appExe = Join-Path $appDirectory 'ChatGPT.exe'
$coreExe = Join-Path $appDirectory 'resources\codex.exe'
$asarPath = Join-Path $appDirectory 'resources\app.asar'
$versionManifestUrl = 'https://persistent.oaistatic.com/codex-app-prod/windows-store-update.json'
$profileHome = $null
$profileConfig = $null
$authFile = $null
$desktopData = $null
$profileDisplayName = $null
$providerName = 'portable_gateway'
$dialogTitle = 'Codex Profile Manager'
$providerPattern = '(?m)^[ \t]*\[model_providers\.portable_gateway\][ \t]*(?:#[^\r\n]*)?\r?\n(?<body>(?:(?!^[ \t]*\[)[\s\S])*)'
$urlPattern = '(?m)^(?<indent>[ \t]*)base_url[ \t]*=[ \t]*(?:"(?<basic>(?:\\.|[^"\\\r\n])*)"|''(?<literal>[^''\r\n]*)'')(?<suffix>[ \t]*(?:#[^\r\n]*)?)(?=\r?$)'
$logPath = Join-Path $PSScriptRoot 'app.log'
$ignoredVersionPath = Join-Path $PSScriptRoot 'ignored-version.txt'
$profileLaunchMutex = $null
$profileLaunchMutexOwned = $false

if ($ManagerLaunch -and -not ('CodexPortable.ConsoleWindow' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace CodexPortable {
    public static class ConsoleWindow {
        [DllImport("kernel32.dll")]
        public static extern IntPtr GetConsoleWindow();
        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool ShowWindow(IntPtr handle, int command);
    }
}
'@
}

if ($ManagerLaunch) {
    try {
        $consoleHandle = [CodexPortable.ConsoleWindow]::GetConsoleWindow()
        if ($consoleHandle -ne [IntPtr]::Zero) { [void][CodexPortable.ConsoleWindow]::ShowWindow($consoleHandle, 0) }
    } catch { }
}

function Write-Log([string]$Message) {
    $line = "[$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss'))] $Message"
    Write-Host $line
    try {
        [IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    } catch {
        Write-Host "Could not append to log file: $($_.Exception.Message)"
    }
}

. (Join-Path $PSScriptRoot 'Update.ps1')
. (Join-Path $PSScriptRoot 'Processes.ps1')

function Get-GatewayUrl([string]$Value) {
    $uri = $null
    if (-not [Uri]::TryCreate($Value.Trim(), [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -notin 'http', 'https' -or -not $uri.Host -or $uri.UserInfo -or
        $uri.Query -or $uri.Fragment) {
        return $null
    }
    $url = $uri.AbsoluteUri.TrimEnd('/')
    if ($uri.AbsolutePath.TrimEnd('/').EndsWith('/responses', [StringComparison]::Ordinal)) {
        $url = $url.Substring(0, $url.Length - '/responses'.Length)
    }
    return $url
}

function Set-ActiveProfile([string]$Name) {
    if ($Name -notmatch '^profile-(.+)$') { throw "Invalid profile folder name: $Name" }
    $profileDirectory = Join-Path $PSScriptRoot $Name
    $script:profileDisplayName = $Matches[1]
    $script:profileHome = Join-Path $profileDirectory 'codex-home'
    $script:profileConfig = Join-Path $script:profileHome 'config.toml'
    $script:authFile = Join-Path $script:profileHome 'auth.json'
    $script:desktopData = Join-Path $profileDirectory 'desktop-data'
}

function Test-ActiveProfileAvailable([string]$Name) {
    $running = @(Get-PortableProcesses -ProfileName $Name)
    if ($running.Count -eq 0) { return $true }
    $processIds = ($running | ForEach-Object { $_.ProcessId }) -join ', '
    Add-Type -AssemblyName System.Windows.Forms
    Write-Log "$Name is already running (PIDs: $processIds); asking the existing single instance to show its window."

    $activationProcess = $null
    $activationAccepted = $false
    $activationFailure = $null
    try {
        $info = New-IsolatedProcessInfo $appExe
        $info.Arguments = '--user-data-dir="' + $desktopData + '"'
        $info.EnvironmentVariables['CODEX_ELECTRON_USER_DATA_PATH'] = $desktopData
        $info.EnvironmentVariables['CODEX_CLI_PATH'] = $coreExe
        $activationProcess = [System.Diagnostics.Process]::Start($info)
        if ($null -eq $activationProcess) { throw 'The app did not accept the window activation request.' }
        Write-Log "Sent a second-instance activation request for $Name (PID $($activationProcess.Id))."

        if ($activationProcess.WaitForExit(10000)) {
            if ($activationProcess.ExitCode -ne 0) {
                $activationFailure = "唤回请求进程退出代码：$($activationProcess.ExitCode)"
                Write-Log "The activation request process exited with code $($activationProcess.ExitCode)."
            } else {
                $activationAccepted = $true
                Write-Log "The activation request was accepted by the existing $Name instance."
            }
        } else {
            $activationFailure = '唤回请求进程等待超过 10 秒，进程仍在运行'
            Write-Log "The activation request process is still running after 10 seconds; leaving it untouched."
        }
    } catch {
        $activationFailure = $_.Exception.Message
        Write-Log "Could not send the window activation request for ${Name}: $($_.Exception.Message)"
    } finally {
        if ($null -ne $activationProcess) { $activationProcess.Dispose() }
    }

    if (-not $activationAccepted) {
        $failureText = if ($activationFailure) { "错误：$activationFailure" } else { '未能确认唤回请求已被现有实例接收。' }
        $message = "$Name 已在后台运行，但唤回窗口失败。" + [Environment]::NewLine +
            $failureText + [Environment]::NewLine +
            '请用 Stop.cmd 停止该 profile 的后台进程，再重新启动。'
        $null = [Windows.Forms.MessageBox]::Show($message, $dialogTitle, 'OK', 'Warning')
    }
    return $false
}

function Enter-ProfileLaunch([string]$Name) {
    $script:profileLaunchMutex = New-ProfileLaunchMutex $Name
    try {
        $script:profileLaunchMutexOwned = $script:profileLaunchMutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        $script:profileLaunchMutexOwned = $true
    }
    if (-not $script:profileLaunchMutexOwned) {
        Write-Log "$Name 正在由另一个启动器启动，本次重复启动已取消。"
        Add-Type -AssemblyName System.Windows.Forms
        $message = "$Name 正在由另一个启动器启动，请勿重复启动。"
        $null = [Windows.Forms.MessageBox]::Show($message, $dialogTitle, 'OK', 'Information')
        return $false
    }
    return (Test-ActiveProfileAvailable $Name)
}

function Get-ProfileNames {
    return @(
        Get-ChildItem -LiteralPath $PSScriptRoot -Directory |
            Where-Object { $_.Name -match '^profile-.+' } |
            Sort-Object Name |
            ForEach-Object { $_.Name }
    )
}

function Ensure-ProfileConfig {
    if (-not (Test-Path -LiteralPath $profileConfig -PathType Leaf)) {
        $displayNameLiteral = ConvertTo-Json -InputObject $profileDisplayName -Compress
        $defaultConfig = @"
cli_auth_credentials_store = "file"
model = "gpt-6.1-sol"
model_context_window = 272000
model_reasoning_effort = "high"
model_provider = "$providerName"

[model_providers.$providerName]
name = $displayNameLiteral
base_url = "https://api.openai.com/v1"
wire_api = "responses"
requires_openai_auth = true
"@
        [IO.Directory]::CreateDirectory($profileHome) | Out-Null
        [IO.File]::WriteAllText($profileConfig, $defaultConfig + [Environment]::NewLine, [Text.Encoding]::UTF8)
        return
    }
}

function Set-ProfileProviderName {
    if ([string]::IsNullOrWhiteSpace($profileDisplayName)) {
        throw 'The active profile name is missing.'
    }
    Ensure-ProfileConfig
    $config = [IO.File]::ReadAllText($profileConfig)
    # Imported profiles keep their provider ID so their existing history stays visible.
    $rootConfig = ($config -split '(?m)^[ \t]*\[', 2)[0]
    $activeProvider = [regex]::Match($rootConfig, '(?m)^[ \t]*model_provider[ \t]*=[ \t]*["''](?<id>[A-Za-z0-9_-]+)["'']')
    if ($activeProvider.Success) {
        $script:providerName = $activeProvider.Groups['id'].Value
        $script:providerPattern = '(?m)^[ \t]*\[model_providers\.' + [regex]::Escape($providerName) + '\][ \t]*(?:#[^\r\n]*)?\r?\n(?<body>(?:(?!^[ \t]*\[)[\s\S])*)'
    }
    $provider = [regex]::Match($config, $providerPattern)
    if (-not $provider.Success) { throw "The $providerName provider is missing from config.toml." }

    $body = $provider.Groups['body']
    $namePattern = '(?m)^(?<indent>[ \t]*)name[ \t]*=[ \t]*(?:"(?:\\.|[^"\\\r\n])*"|''[^''\r\n]*'')(?<suffix>[ \t]*(?:#[^\r\n]*)?)(?=\r?$)'
    $nameEntry = [regex]::Match($body.Value, $namePattern)
    $nameLiteral = ConvertTo-Json -InputObject $profileDisplayName -Compress
    if ($nameEntry.Success) {
        $index = $body.Index + $nameEntry.Index
        $line = $nameEntry.Groups['indent'].Value + 'name = ' + $nameLiteral + $nameEntry.Groups['suffix'].Value
        $config = $config.Remove($index, $nameEntry.Length).Insert($index, $line)
    } else {
        $newline = if ($config.Contains([Environment]::NewLine)) { [Environment]::NewLine } else { [string][char]10 }
        $config = $config.Insert($body.Index, "name = $nameLiteral$newline")
    }

    $temporaryConfig = "$profileConfig.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporaryConfig, $config)
        [IO.File]::Replace($temporaryConfig, $profileConfig, [System.Management.Automation.Language.NullString]::Value)
    } finally {
        if ([IO.File]::Exists($temporaryConfig)) { [IO.File]::Delete($temporaryConfig) }
    }
}

function Save-ProfileGatewayUrl([string]$Url) {
    Ensure-ProfileConfig
    $config = [IO.File]::ReadAllText($profileConfig)
    $provider = [regex]::Match($config, $providerPattern)
    if (-not $provider.Success) { throw "The $providerName provider is missing from config.toml." }
    $body = $provider.Groups['body']
    $urlEntry = [regex]::Match($body.Value, $urlPattern)
    $urlLiteral = ConvertTo-Json -InputObject $Url -Compress
    if ($urlEntry.Success) {
        $index = $body.Index + $urlEntry.Index
        $line = $urlEntry.Groups['indent'].Value + 'base_url = ' + $urlLiteral + $urlEntry.Groups['suffix'].Value
        $config = $config.Remove($index, $urlEntry.Length).Insert($index, $line)
    } elseif ($body.Value -match '(?m)^[ \t]*base_url[ \t]*=') {
        throw 'The existing base_url in config.toml must be a single-line TOML string.'
    } else {
        $newline = if ($config.Contains([Environment]::NewLine)) { [Environment]::NewLine } else { [string][char]10 }
        $config = $config.Insert($body.Index, "base_url = $urlLiteral$newline")
    }

    $temporaryConfig = "$profileConfig.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporaryConfig, $config)
        [IO.File]::Replace($temporaryConfig, $profileConfig, [System.Management.Automation.Language.NullString]::Value)
    } finally {
        if ([IO.File]::Exists($temporaryConfig)) { [IO.File]::Delete($temporaryConfig) }
    }
}

function Test-SavedApiKey {
    if (-not (Test-Path -LiteralPath $authFile -PathType Leaf)) { return $false }
    try {
        $auth = Get-Content -LiteralPath $authFile -Raw -Encoding UTF8 | ConvertFrom-Json
        return ($auth.auth_mode -eq 'apikey' -and
            $auth.OPENAI_API_KEY -is [string] -and
            -not [string]::IsNullOrWhiteSpace($auth.OPENAI_API_KEY))
    } catch {
        return $false
    }
}

function New-IsolatedProcessInfo([string]$Executable) {
    $info = [System.Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false
    $info.WorkingDirectory = $appDirectory
    foreach ($name in 'CODEX_SQLITE_HOME', 'CODEX_APP_SERVER_URL', 'OPENAI_API_KEY', 'OPENAI_BASE_URL',
        'AGREE_API_KEY', 'CODEX_SECOND_API_KEY', 'CODEX_ACCESS_TOKEN') {
        $info.EnvironmentVariables.Remove($name)
    }
    $info.EnvironmentVariables['CODEX_HOME'] = $profileHome
    return $info
}

function Save-ApiKey([string]$Key) {
    if ([string]::IsNullOrWhiteSpace($Key)) { throw 'API key cannot be empty.' }
    [IO.Directory]::CreateDirectory($profileHome) | Out-Null
    $auth = [ordered]@{
        auth_mode = 'apikey'
        OPENAI_API_KEY = $Key
    }
    $temporaryAuth = "$authFile.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $json = ConvertTo-Json -InputObject $auth
        [IO.File]::WriteAllText($temporaryAuth, $json + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $authFile -PathType Leaf) {
            [IO.File]::Replace($temporaryAuth, $authFile, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temporaryAuth, $authFile)
        }
    } finally {
        if ([IO.File]::Exists($temporaryAuth)) { [IO.File]::Delete($temporaryAuth) }
        $Key = $null
        $auth = $null
    }
}

function Show-ProfileChooser([string[]]$Names) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object Windows.Forms.Form
    $form.Text = $dialogTitle
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.AutoScaleMode = 'Font'

    $label = New-Object Windows.Forms.Label
    $label.Text = '选择要启动的 profile，或新增一个 profile'
    $label.SetBounds(18, 15, 344, 24)
    $listHeight = [Math]::Min(264, [Math]::Max(98, ($Names.Count * 44) + 10))
    $list = New-Object Windows.Forms.ListBox
    $list.SetBounds(18, 44, 344, $listHeight)
    $list.IntegralHeight = $false
    $list.DrawMode = [Windows.Forms.DrawMode]::OwnerDrawFixed
    $list.ItemHeight = 44
    $list.Font = New-Object Drawing.Font($form.Font.FontFamily, 11)
    $list.HorizontalScrollbar = $true
    foreach ($name in $Names) { [void]$list.Items.Add($name) }
    if ($list.Items.Count -gt 0) { $list.SelectedIndex = 0 }
    $list.Add_DrawItem({
        if ($_.Index -lt 0) { return }
        $bounds = $_.Bounds
        $bounds.Y += 3
        $bounds.Height -= 6
        $selected = ($_.State -band [Windows.Forms.DrawItemState]::Selected) -ne 0
        $background = if ($selected) { [Drawing.SystemColors]::Highlight } else { $list.BackColor }
        $foreground = if ($selected) { [Drawing.SystemColors]::HighlightText } else { $list.ForeColor }
        $brush = New-Object Drawing.SolidBrush($background)
        try { $_.Graphics.FillRectangle($brush, $bounds) } finally { $brush.Dispose() }
        $textBounds = [Drawing.Rectangle]::new($bounds.X + 9, $bounds.Y, $bounds.Width - 14, $bounds.Height)
        [Windows.Forms.TextRenderer]::DrawText(
            $_.Graphics,
            [string]$list.Items[$_.Index],
            $list.Font,
            $textBounds,
            $foreground,
            [Windows.Forms.TextFormatFlags]::Left -bor [Windows.Forms.TextFormatFlags]::VerticalCenter -bor [Windows.Forms.TextFormatFlags]::EndEllipsis
        )
        $_.DrawFocusRectangle()
    })
    $statusTop = 44 + $listHeight + 7
    $status = New-Object Windows.Forms.Label
    $status.ForeColor = [Drawing.Color]::Firebrick
    $status.SetBounds(18, $statusTop, 344, 20)
    $buttonTop = $statusTop + 24
    $form.ClientSize = [Drawing.Size]::new(380, $buttonTop + 39)
    $use = New-Object Windows.Forms.Button
    $use.Text = '使用所选'
    $buttonLeft = [int](($form.ClientSize.Width - 304) / 2)
    $use.SetBounds($buttonLeft, $buttonTop, 90, 27)
    $new = New-Object Windows.Forms.Button
    $new.Text = '新增 profile'
    $new.SetBounds(($buttonLeft + 102), $buttonTop, 100, 27)
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.SetBounds(($buttonLeft + 214), $buttonTop, 90, 27)
    $use.Add_Click({
        if ($list.SelectedIndex -lt 0) {
            $status.Text = '请先选择一个 profile，或新增 profile。'
        } else {
            $form.Tag = [pscustomobject]@{ Action = 'Use'; Name = [string]$list.SelectedItem }
            $form.DialogResult = [Windows.Forms.DialogResult]::OK
        }
    })
    $list.Add_DoubleClick({
        if ($list.SelectedIndex -ge 0) {
            $form.Tag = [pscustomobject]@{ Action = 'Use'; Name = [string]$list.SelectedItem }
            $form.DialogResult = [Windows.Forms.DialogResult]::OK
        }
    })
    $new.Add_Click({
        $form.Tag = [pscustomobject]@{ Action = 'New' }
        $form.DialogResult = [Windows.Forms.DialogResult]::OK
    })
    $cancel.Add_Click({ $form.DialogResult = [Windows.Forms.DialogResult]::Cancel })
    $form.Controls.AddRange(@($label, $list, $status, $use, $new, $cancel))
    $form.AcceptButton = $use
    $form.CancelButton = $cancel
    $form.ActiveControl = $list
    try {
        if ($form.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) { return $form.Tag }
    } finally {
        $form.Dispose()
    }
}

function Show-NewProfileDialog {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object Windows.Forms.Form
    $form.Text = '新增 profile'
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = [Drawing.Size]::new(520, 270)
    $form.FormBorderStyle = 'FixedDialog'
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.AutoScaleMode = 'Font'

    $nameLabel = New-Object Windows.Forms.Label
    $nameLabel.Text = '名称后缀（文件夹为 profile-名称）'
    $nameLabel.SetBounds(18, 14, 480, 20)
    $nameBox = New-Object Windows.Forms.TextBox
    $nameBox.SetBounds(18, 36, 480, 24)
    $urlLabel = New-Object Windows.Forms.Label
    $urlLabel.Text = 'API base URL'
    $urlLabel.SetBounds(18, 69, 480, 20)
    $urlBox = New-Object Windows.Forms.TextBox
    $urlBox.Text = 'https://api.openai.com/v1'
    $urlBox.SetBounds(18, 91, 480, 24)
    $keyLabel = New-Object Windows.Forms.Label
    $keyLabel.Text = 'API key'
    $keyLabel.SetBounds(18, 124, 480, 20)
    $keyBox = New-Object Windows.Forms.TextBox
    $keyBox.UseSystemPasswordChar = $true
    $keyBox.SetBounds(18, 146, 480, 24)
    $status = New-Object Windows.Forms.Label
    $status.ForeColor = [Drawing.Color]::Firebrick
    $status.SetBounds(18, 178, 480, 34)
    $create = New-Object Windows.Forms.Button
    $create.Text = '创建并启动'
    $create.SetBounds(280, 226, 112, 28)
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.SetBounds(402, 226, 96, 28)
    $create.Add_Click({
        $suffix = $nameBox.Text.Trim()
        $url = Get-GatewayUrl $urlBox.Text
        $invalidSuffix = [string]::IsNullOrWhiteSpace($suffix) -or $suffix.Length -gt 80 -or
            $suffix -match '[<>:"/\\|?*\x00-\x1f]' -or $suffix -in '.', '..' -or
            $suffix.EndsWith('.') -or $suffix.EndsWith(' ')
        $target = Join-Path $PSScriptRoot "profile-$suffix"
        if ($invalidSuffix) {
            $status.Text = '名称不能为空，且不能包含路径或文件名非法字符。'
        } elseif (Test-Path -LiteralPath $target) {
            $status.Text = '该 profile 名称已存在，请换一个名称。'
        } elseif (-not $url) {
            $status.Text = '请输入有效的 HTTP 或 HTTPS API base URL。'
        } elseif ([string]::IsNullOrWhiteSpace($keyBox.Text)) {
            $status.Text = '请输入 API key。'
        } else {
            $form.Tag = [pscustomobject]@{ Suffix = $suffix; Url = $url; Key = $keyBox.Text }
            $form.DialogResult = [Windows.Forms.DialogResult]::OK
        }
    })
    $cancel.Add_Click({ $form.DialogResult = [Windows.Forms.DialogResult]::Cancel })
    $form.Controls.AddRange(@($nameLabel, $nameBox, $urlLabel, $urlBox, $keyLabel, $keyBox, $status, $create, $cancel))
    $form.AcceptButton = $create
    $form.CancelButton = $cancel
    $form.ActiveControl = $nameBox
    try {
        if ($form.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) { return $form.Tag }
    } finally {
        $keyBox.Clear()
        $form.Dispose()
    }
}

function Show-GatewayDialog([string]$CurrentUrl, [bool]$HasKey) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object Windows.Forms.Form
    $form.Text = $dialogTitle
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = [Drawing.Size]::new(530, 234)
    $form.FormBorderStyle = 'FixedDialog'
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.AutoScaleMode = 'Font'
    $urlLabel = New-Object Windows.Forms.Label
    $urlLabel.Text = 'API base URL'
    $urlLabel.SetBounds(20, 17, 490, 20)
    $urlBox = New-Object Windows.Forms.TextBox
    $urlBox.Text = $CurrentUrl
    $urlBox.SetBounds(20, 39, 490, 24)
    $keyLabel = New-Object Windows.Forms.Label
    $keyLabel.Text = if ($HasKey) { 'API key（留空则保留已保存的 key）' } else { 'API key' }
    $keyLabel.SetBounds(20, 76, 490, 20)
    $keyBox = New-Object Windows.Forms.TextBox
    $keyBox.UseSystemPasswordChar = $true
    $keyBox.SetBounds(20, 98, 490, 24)
    $hint = New-Object Windows.Forms.Label
    $hint.Text = 'API key 保存在当前 profile 的 codex-home\auth.json。'
    $hint.SetBounds(20, 133, 490, 20)
    $status = New-Object Windows.Forms.Label
    $status.ForeColor = [Drawing.Color]::Firebrick
    $status.SetBounds(20, 159, 490, 24)
    $save = New-Object Windows.Forms.Button
    $save.Text = '保存并启动'
    $save.SetBounds(282, 191, 120, 28)
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.SetBounds(410, 191, 100, 28)
    $save.Add_Click({
        if (-not (Get-GatewayUrl $urlBox.Text)) {
            $status.Text = '请输入有效的 HTTP 或 HTTPS API base URL。'
            $null = $urlBox.Focus()
        } elseif (-not $HasKey -and [string]::IsNullOrWhiteSpace($keyBox.Text)) {
            $status.Text = '请输入 API key。'
            $null = $keyBox.Focus()
        } else {
            $form.Tag = [pscustomobject]@{ Url = Get-GatewayUrl $urlBox.Text; Key = $keyBox.Text }
            $form.DialogResult = [Windows.Forms.DialogResult]::OK
        }
    })
    $cancel.Add_Click({ $form.DialogResult = [Windows.Forms.DialogResult]::Cancel })
    $form.Controls.AddRange(@($urlLabel, $urlBox, $keyLabel, $keyBox, $hint, $status, $save, $cancel))
    $form.AcceptButton = $save
    $form.CancelButton = $cancel
    $form.ActiveControl = if ($CurrentUrl) { $keyBox } else { $urlBox }
    try {
        if ($form.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) { return $form.Tag }
    } finally {
        $keyBox.Clear()
        $form.Dispose()
    }
}

function Show-UpdateDialog([string]$Message) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object Windows.Forms.Form
    $form.Text = $dialogTitle
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = [Drawing.Size]::new(500, 200)
    $form.FormBorderStyle = 'FixedDialog'
    $form.ControlBox = $false
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.AutoScaleMode = 'Font'

    $label = New-Object Windows.Forms.Label
    $label.Text = $Message
    $label.SetBounds(18, 16, 464, 132)
    $label.AutoSize = $false
    $label.AutoEllipsis = $false
    $update = New-Object Windows.Forms.Button
    $update.Text = '现在更新'
    $update.SetBounds(124, 158, 112, 30)
    $ignore = New-Object Windows.Forms.Button
    $ignore.Text = '忽略这个版本'
    $ignore.SetBounds(244, 158, 132, 30)
    $update.Add_Click({
        $form.Tag = 'Update'
        $form.DialogResult = [Windows.Forms.DialogResult]::OK
    })
    $ignore.Add_Click({
        $form.Tag = 'Ignore'
        $form.DialogResult = [Windows.Forms.DialogResult]::OK
    })
    $form.Controls.AddRange(@($label, $update, $ignore))
    $form.AcceptButton = $update
    try {
        if ($form.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) { return [string]$form.Tag }
        return 'Ignore'
    } finally {
        $form.Dispose()
    }
}

try {
    Write-Log 'Launcher started.'
    if ([string]::IsNullOrWhiteSpace($Profile)) {
        Write-Log 'No profile argument supplied; profile selection will be shown after app preparation and update handling.'
    } else {
        Write-Log "A profile was requested through the command line: $Profile"
    }
    $localStorePrepared = $false
    if (-not (Test-Path -LiteralPath $appDirectory -PathType Container)) {
        Write-Log 'No portable app is installed yet; checking for a local Store app before any network version request.'
        $initialStoreApp = Get-NewestInstalledStoreApp
        if ($initialStoreApp) {
            Write-Log "Preparing the portable app from local Store version $($initialStoreApp.Version). The remote version check is skipped for this startup."
            Update-App -ExpectedVersion $initialStoreApp.Version -StoreAppDirectory $initialStoreApp.Directory
            foreach ($requiredFile in $appExe, $coreExe, $asarPath) {
                if (-not (Test-Path -LiteralPath $requiredFile -PathType Leaf)) {
                    throw "The local Store app was copied, but a required file is missing: $requiredFile"
                }
            }
            $localStorePrepared = $true
            Write-Log 'Local Store app preparation succeeded; continuing directly to profile startup without checking the remote version manifest.'
        } else {
            Write-Log 'No usable local Store app was found; the normal online version check will be used.'
        }
    }

    if (-not $localStorePrepared) {
        Write-Log 'Checking the installed and latest app versions.'
        try {
            $updateStatus = Get-UpdateStatus
        } catch {
            Write-Log "Update check failed: $($_.Exception.Message)"
            $updateStatus = $null
            Write-Log 'Continuing to profile selection without a successful update check.'
        }

        if ($updateStatus) {
            if ($updateStatus.updateAvailable) {
                Write-Log "Update available: installed=$($updateStatus.currentVersion), latest=$($updateStatus.latestVersion)."
                $ignoredVersion = ''
                if (Test-Path -LiteralPath $ignoredVersionPath -PathType Leaf) {
                    try { $ignoredVersion = [IO.File]::ReadAllText($ignoredVersionPath).Trim() } catch {
                        Write-Log "Could not read ignored version marker: $($_.Exception.Message)"
                    }
                }
                if ($ignoredVersion -ceq [string]$updateStatus.latestVersion -and
                    (Test-Path -LiteralPath $appExe -PathType Leaf)) {
                    Write-Log "Latest version $($updateStatus.latestVersion) was previously ignored; skipping the update prompt."
                } else {
                    if ($ignoredVersion) {
                        Write-Log "Latest version changed from ignored version $ignoredVersion to $($updateStatus.latestVersion); showing the update prompt again."
                        try { [IO.File]::Delete($ignoredVersionPath) } catch {
                            Write-Log "Could not clear ignored version marker: $($_.Exception.Message)"
                        }
                    }
                    $storeAppDirectory = Get-MatchingStoreAppDirectory -ExpectedVersion $updateStatus.latestVersion
                    if ($storeAppDirectory) {
                        Write-Log "A local Store app matching version $($updateStatus.latestVersion) was found; update can use a local copy."
                        $prompt = if ($updateStatus.currentVersion) {
                            "检测到新版本。`n当前版本：$($updateStatus.currentVersion)`n最新版本：$($updateStatus.latestVersion)`n`n本机已安装相同版本的 Store 版。本次更新会直接从本机复制应用文件到便携目录，无需联网下载，通常会很快。`n`n选择「现在更新」立即更新，或选择「忽略这个版本」继续启动。"
                        } else {
                            "当前版本：未安装`n最新版本：$($updateStatus.latestVersion)`n`n本机已安装相同版本的 Store 版。本次会从本机复制应用文件到便携目录，无需联网下载，通常会很快。`n`n选择「现在更新」立即安装，或选择「忽略这个版本」。"
                        }
                    } else {
                        $prompt = if ($updateStatus.currentVersion) {
                            "检测到新版本。`n当前版本：$($updateStatus.currentVersion)`n最新版本：$($updateStatus.latestVersion)`n`n【需要联网下载】本次将从官方服务器下载更新安装包，预计大小约 750 MB。`n请确认网络连接和磁盘空间充足。`n`n选择「现在更新」开始下载，或选择「忽略这个版本」继续启动。"
                        } else {
                            "当前版本：未安装`n最新版本：$($updateStatus.latestVersion)`n`n【需要联网下载】本次将从官方服务器下载应用安装包，预计大小约 750 MB。`n请确认网络连接和磁盘空间充足。`n`n选择「现在更新」开始下载，或选择「忽略这个版本」。"
                        }
                    }
                    $choice = Show-UpdateDialog $prompt
                    if ($choice -eq 'Update') {
                        Write-Log 'User accepted the available app update.'
                        Update-App -ExpectedVersion $updateStatus.latestVersion -StoreAppDirectory $storeAppDirectory
                    } else {
                        [IO.File]::WriteAllText($ignoredVersionPath, [string]$updateStatus.latestVersion + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
                        Write-Log "User ignored app version $($updateStatus.latestVersion); this version will not prompt again."
                        if (-not (Test-Path -LiteralPath $appExe -PathType Leaf)) {
                            Write-Log 'Startup stopped because no app is installed and the update was ignored.'
                            return
                        }
                    }
                }
            } else {
                Write-Log "The installed app version $($updateStatus.currentVersion) is up to date (latest: $($updateStatus.latestVersion))."
            }
        }
    }

    foreach ($requiredFile in $appExe, $coreExe) {
        if (-not (Test-Path -LiteralPath $requiredFile -PathType Leaf)) {
            throw "File missing: $requiredFile. Run Start.ps1 and accept the app update to repair it."
        }
    }

    if ([string]::IsNullOrWhiteSpace($Profile)) {
        $names = Get-ProfileNames
        Write-Log "Showing profile chooser with $($names.Count) existing profile(s)."
        $choice = Show-ProfileChooser $names
        if ($null -eq $choice) {
            Write-Log 'Startup cancelled in the profile chooser.'
            return
        }
    } else {
        $profileSuffix = $Profile.Trim()
        if ($profileSuffix.StartsWith('profile-', [StringComparison]::OrdinalIgnoreCase)) {
            $profileSuffix = $profileSuffix.Substring('profile-'.Length)
        }
        $profileName = 'profile-' + $profileSuffix
        if ([string]::IsNullOrWhiteSpace($profileSuffix) -or
            $profileSuffix -in '.', '..' -or
            $profileSuffix -match '[<>:"/\\|?*\x00-\x1f]' -or
            $profileSuffix.EndsWith('.') -or $profileSuffix.EndsWith(' ')) {
            throw "Invalid profile name: $Profile"
        }
        if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $profileName) -PathType Container)) {
            throw "Profile '$profileName' was not found in the portable app folder."
        }
        Write-Log "Resolved the requested profile to $profileName."
        $choice = [pscustomobject]@{ Action = 'Use'; Name = $profileName }
    }

    if ($choice.Action -eq 'New') {
        Write-Log 'Opening the new profile dialog.'
        $newProfile = Show-NewProfileDialog
        if ($null -eq $newProfile) {
            Write-Log 'Startup cancelled in the new profile dialog.'
            return
        }
        $profileName = 'profile-' + $newProfile.Suffix
        $profileDirectory = Join-Path $PSScriptRoot $profileName
        Set-ActiveProfile $profileName
        if (-not (Enter-ProfileLaunch $profileName)) { return }
        if (Test-Path -LiteralPath $profileDirectory) {
            throw "Profile '$profileName' already exists. Select it from the profile chooser."
        }
        Write-Log "Creating profile $profileName. The API key is written only to its auth.json file."
        [IO.Directory]::CreateDirectory($profileDirectory) | Out-Null
        [IO.Directory]::CreateDirectory($desktopData) | Out-Null
        Ensure-ProfileConfig
        Set-ProfileProviderName
        Save-ProfileGatewayUrl $newProfile.Url
        try {
            Save-ApiKey $newProfile.Key
        } finally {
            $newProfile.Key = $null
        }
    } else {
        $profileName = [string]$choice.Name
        Set-ActiveProfile $profileName
        if (-not (Enter-ProfileLaunch $profileName)) { return }
        [IO.Directory]::CreateDirectory($desktopData) | Out-Null
        Ensure-ProfileConfig
        Set-ProfileProviderName
        $config = [IO.File]::ReadAllText($profileConfig)
        $provider = [regex]::Match($config, $providerPattern)
        if (-not $provider.Success) { throw "The $providerName provider is missing from config.toml." }
        $body = $provider.Groups['body']
        $urlEntry = [regex]::Match($body.Value, $urlPattern)
        $savedUrl = if ($urlEntry.Groups['literal'].Success) { $urlEntry.Groups['literal'].Value }
            elseif ($urlEntry.Groups['basic'].Success) { $urlEntry.Groups['basic'].Value }
            else { '' }
        $gatewayUrl = Get-GatewayUrl $savedUrl
        $hasKey = Test-SavedApiKey
        if (-not $gatewayUrl -or -not $hasKey) {
            Write-Log "Profile $profileName needs API settings before launch."
            $settings = Show-GatewayDialog $gatewayUrl $hasKey
            if ($null -eq $settings) {
                Write-Log 'Startup cancelled in the API settings dialog.'
                return
            }
            if ($settings.Key) {
                try { Save-ApiKey $settings.Key } finally { $settings.Key = $null }
            }
            if ($settings.Url -cne $savedUrl) { Save-ProfileGatewayUrl $settings.Url }
        }
    }

    if (-not (Test-ActiveProfileAvailable $profileName)) { return }
    $info = New-IsolatedProcessInfo $appExe
    $info.Arguments = '--user-data-dir="' + $desktopData + '"'
    $info.EnvironmentVariables['CODEX_ELECTRON_USER_DATA_PATH'] = $desktopData
    $info.EnvironmentVariables['CODEX_CLI_PATH'] = $coreExe
    Write-Log "Starting Codex with profile $profileName. Desktop data: $desktopData"
    $process = [System.Diagnostics.Process]::Start($info)
    Write-Log "Codex process started with PID $($process.Id)."
    try {
        if ($process.WaitForExit(2500) -and $process.ExitCode -ne 0) {
            throw "The desktop app exited with code $($process.ExitCode)."
        }
        if (-not $process.HasExited) { Write-Log 'Codex is running.' }
    } finally {
        $process.Dispose()
    }
} catch {
    Write-Log "Startup failed: $($_.Exception.Message)"
    Add-Type -AssemblyName System.Windows.Forms
    $null = [Windows.Forms.MessageBox]::Show($_.Exception.Message, $dialogTitle, 'OK', 'Error')
    exit 1
} finally {
    if ($null -ne $profileLaunchMutex) {
        if ($profileLaunchMutexOwned) { $profileLaunchMutex.ReleaseMutex() }
        $profileLaunchMutex.Dispose()
    }
}
