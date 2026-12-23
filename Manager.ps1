#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$rootPath = [IO.Path]::GetFullPath($PSScriptRoot)
$logPath = Join-Path $rootPath 'app.log'
$startScriptPath = Join-Path $rootPath 'Start.ps1'

if (-not ('CodexPortable.TaskbarIdentity' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace CodexPortable {
    public static class TaskbarIdentity {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
    }
}
'@
}
$taskbarIdentitySet = $false
try { $taskbarIdentitySet = ([CodexPortable.TaskbarIdentity]::SetCurrentProcessExplicitAppUserModelID('CodexPortable.Manager') -eq 0) } catch { }

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
. (Join-Path $rootPath 'Processes.ps1')

function Write-ManagerLog([string]$Message) {
    $line = "[$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss'))] [Manager] $Message"
    try { [IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false)) } catch { }
}

if ($taskbarIdentitySet) { Write-ManagerLog 'Applied the dedicated taskbar application identity.' }
else { Write-ManagerLog 'Could not apply the dedicated taskbar application identity.' }

function Get-ConfigBlock([string]$Config, [string]$Section) {
    if ([string]::IsNullOrWhiteSpace($Section)) {
        $next = [regex]::Match($Config, '(?m)^[ \t]*\[')
        $length = if ($next.Success) { $next.Index } else { $Config.Length }
        return [pscustomobject]@{ Start = 0; Length = $length; Text = $Config.Substring(0, $length) }
    }
    $header = [regex]::Match($Config, '(?m)^[ \t]*\[' + [regex]::Escape($Section) + '\][^\r\n]*(?:\r?\n|$)')
    if (-not $header.Success) { return $null }
    $next = [regex]::new('(?m)^[ \t]*\[').Match($Config, $header.Index + $header.Length)
    $end = if ($next.Success) { $next.Index } else { $Config.Length }
    return [pscustomobject]@{ Start = $header.Index; Length = $end - $header.Index; Text = $Config.Substring($header.Index, $end - $header.Index) }
}

function Get-ConfigValue([string]$Config, [string]$Section, [string]$Key) {
    $block = Get-ConfigBlock $Config $Section
    if ($null -eq $block) { return $null }
    $pattern = '(?m)^[ \t]*' + [regex]::Escape($Key) + '[ \t]*=[ \t]*(?:"(?<quoted>(?:\\.|[^"\\])*)"|''(?<single>[^'']*)''|(?<bare>[^#\r\n]*))'
    $match = [regex]::Match($block.Text, $pattern)
    if (-not $match.Success) { return $null }
    if ($match.Groups['quoted'].Success) { return $match.Groups['quoted'].Value }
    if ($match.Groups['single'].Success) { return $match.Groups['single'].Value }
    return $match.Groups['bare'].Value.Trim()
}

function Set-ConfigValue([string]$Config, [string]$Section, [string]$Key, [string]$Value) {
    $block = Get-ConfigBlock $Config $Section
    if ($null -eq $block) { throw "config.toml 缺少 [$Section] 配置段。" }
    $pattern = '(?m)^(?<indent>[ \t]*)' + [regex]::Escape($Key) + '[ \t]*=.*$'
    $entry = [regex]::Match($block.Text, $pattern)
    if ($entry.Success) {
        $newBlock = $block.Text.Remove($entry.Index, $entry.Length).Insert($entry.Index, $entry.Groups['indent'].Value + $Key + ' = ' + $Value)
    } else {
        $newline = if ($Config.Contains("`r`n")) { "`r`n" } else { "`n" }
        if ([string]::IsNullOrWhiteSpace($Section)) {
            $newBlock = $block.Text
            if ($newBlock.Length -gt 0 -and -not $newBlock.EndsWith("`n")) { $newBlock += $newline }
            $newBlock += "$Key = $Value$newline"
        } else {
            $header = [regex]::Match($block.Text, '(?m)^[ \t]*\[[^\r\n]+\].*\r?\n')
            if (-not $header.Success) { throw "无法更新 [$Section] 配置段。" }
            $newBlock = $block.Text.Insert($header.Index + $header.Length, "$Key = $Value$newline")
        }
    }
    return $Config.Remove($block.Start, $block.Length).Insert($block.Start, $newBlock)
}

function Read-ProfileSettings([string]$Name) {
    $folder = Join-Path $rootPath $Name
    $configPath = Join-Path $folder 'codex-home\config.toml'
    $authPath = Join-Path $folder 'codex-home\auth.json'
    $config = if (Test-Path -LiteralPath $configPath -PathType Leaf) { [IO.File]::ReadAllText($configPath) } else { '' }
    $provider = Get-ConfigValue $config '' 'model_provider'
    if (-not $provider) { $provider = 'portable_gateway' }
    $apiKey = ''
    if (Test-Path -LiteralPath $authPath -PathType Leaf) {
        try { $auth = [IO.File]::ReadAllText($authPath) | ConvertFrom-Json; if ($auth.auth_mode -eq 'apikey') { $apiKey = [string]$auth.OPENAI_API_KEY } } catch { }
    }
    [pscustomobject]@{
        Name = $Name; Suffix = $Name.Substring('profile-'.Length); Config = $config
        ConfigPath = $configPath; AuthPath = $authPath; Provider = $provider; Section = "model_providers.$provider"
        Url = Get-ConfigValue $config "model_providers.$provider" 'base_url'
        Model = Get-ConfigValue $config '' 'model'; Context = Get-ConfigValue $config '' 'model_context_window'
        Effort = Get-ConfigValue $config '' 'model_reasoning_effort'; HasKey = -not [string]::IsNullOrWhiteSpace($apiKey)
    }
}

function Write-Atomic([string]$Path, [string]$Text) {
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)) | Out-Null
    $temp = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temp, $Text, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Save-ProfileSettings($Profile, [string]$Url, [string]$Key, [string]$Model, [string]$Context, [string]$Effort) {
    $uri = $null
    if (-not [Uri]::TryCreate($Url.Trim(), [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -notin 'http','https' -or -not $uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) { throw '请输入有效的 HTTP 或 HTTPS API base URL。' }
    $urlValue = $uri.AbsoluteUri.TrimEnd('/')
    if ($uri.AbsolutePath.TrimEnd('/').EndsWith('/responses', [StringComparison]::Ordinal)) { $urlValue = $urlValue.Substring(0, $urlValue.Length - 10) }
    $contextNumber = 0
    if (-not [int]::TryParse($Context.Trim(), [ref]$contextNumber) -or $contextNumber -lt 1) { throw '上下文窗口必须是大于 0 的整数。' }
    if ([string]::IsNullOrWhiteSpace($Model)) { throw '模型名称不能为空。' }
    $config = [string]$Profile.Config
    if ([string]::IsNullOrWhiteSpace($config)) {
        $config = "cli_auth_credentials_store = `"file`"`r`nmodel = `"gpt-6.1-sol`"`r`nmodel_context_window = 272000`r`nmodel_reasoning_effort = `"high`"`r`nmodel_provider = `"portable_gateway`"`r`n`r`n[model_providers.portable_gateway]`r`nname = `"$($Profile.Suffix)`"`r`nbase_url = `"https://api.openai.com/v1`"`r`nwire_api = `"responses`"`r`nrequires_openai_auth = true`r`n"
        $Profile.Provider = 'portable_gateway'
        $Profile.Section = 'model_providers.portable_gateway'
    }
    $config = Set-ConfigValue $config '' 'model_provider' (ConvertTo-Json $Profile.Provider -Compress)
    $config = Set-ConfigValue $config '' 'model' (ConvertTo-Json $Model.Trim() -Compress)
    $config = Set-ConfigValue $config '' 'model_context_window' ([string]$contextNumber)
    $config = Set-ConfigValue $config '' 'model_reasoning_effort' (ConvertTo-Json $Effort -Compress)
    $config = Set-ConfigValue $config $Profile.Section 'name' (ConvertTo-Json $Profile.Suffix -Compress)
    $config = Set-ConfigValue $config $Profile.Section 'base_url' (ConvertTo-Json $urlValue -Compress)
    if ([string]::IsNullOrWhiteSpace($Key)) { if (-not $Profile.HasKey) { throw '请输入 API key。' } }
    else { Write-Atomic $Profile.AuthPath ((ConvertTo-Json ([ordered]@{ auth_mode='apikey'; OPENAI_API_KEY=$Key })) + [Environment]::NewLine) }
    Write-Atomic $Profile.ConfigPath $config
    Write-ManagerLog "Saved configuration for $($Profile.Name)."
}

function Load-XamlWindow([xml]$Xml) {
    $reader = [Xml.XmlNodeReader]::new($Xml)
    try { return [Windows.Markup.XamlReader]::Load($reader) } finally { $reader.Close() }
}

function Set-ManagerWindowIcon($Window) {
    $iconPath = Join-Path $rootPath 'manager.ico'
    if (-not (Test-Path -LiteralPath $iconPath -PathType Leaf)) { return }
    $decoder = [Windows.Media.Imaging.IconBitmapDecoder]::new(
        [Uri]$iconPath,
        [Windows.Media.Imaging.BitmapCreateOptions]::PreservePixelFormat,
        [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    )
    $icon = $decoder.Frames | Sort-Object PixelWidth -Descending | Select-Object -First 1
    $icon.Freeze()
    $Window.Icon = $icon
}

function Show-SettingsWindow($Owner, $Selected) {
    $creating = ($null -eq $Selected)
    $settings = if ($creating) {
        [pscustomobject]@{ Name=''; Suffix=''; Url='https://api.openai.com/v1'; Model='gpt-6.1-sol'; Context='272000'; Effort='high'; HasKey=$false; Config=''; Provider='portable_gateway'; Section='model_providers.portable_gateway' }
    } else { Read-ProfileSettings $Selected.Name }
    [xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="Profile 配置" Width="540" Height="640" WindowStartupLocation="CenterOwner" ResizeMode="NoResize" Background="#F3F5F9" FontFamily="Segoe UI">
 <Grid Margin="24"><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <StackPanel Margin="0,0,0,16"><TextBlock x:Name="Heading" Text="Profile 配置" FontSize="23" FontWeight="SemiBold" Foreground="#17243A"/><TextBlock Text="设置独立保存在该 profile 中。" FontSize="12" Foreground="#778397" Margin="0,5,0,0"/></StackPanel>
  <Border Grid.Row="1" Background="White" CornerRadius="16" Padding="20"><StackPanel>
   <TextBlock Text="PROFILE 名称" FontSize="11" FontWeight="SemiBold" Foreground="#718096"/><TextBox x:Name="NameBox" Height="38" Margin="0,6,0,14" Padding="10,7" FontSize="14"/>
   <TextBlock Text="API BASE URL" FontSize="11" FontWeight="SemiBold" Foreground="#718096"/><TextBox x:Name="UrlBox" Height="38" Margin="0,6,0,14" Padding="10,7" FontSize="14"/>
   <TextBlock Text="API KEY" FontSize="11" FontWeight="SemiBold" Foreground="#718096"/><PasswordBox x:Name="KeyBox" Height="38" Margin="0,6,0,2" Padding="10,7" FontSize="14"/><TextBlock x:Name="KeyHint" Text="留空则保留已有 key。" FontSize="11" Foreground="#8792A5" Margin="0,0,0,14"/>
   <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="12"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
    <StackPanel><TextBlock Text="模型" FontSize="11" FontWeight="SemiBold" Foreground="#718096"/><TextBox x:Name="ModelBox" Height="38" Margin="0,6,0,14" Padding="10,7" FontSize="14"/></StackPanel>
    <StackPanel Grid.Column="2"><TextBlock Text="上下文窗口" FontSize="11" FontWeight="SemiBold" Foreground="#718096"/><TextBox x:Name="ContextBox" Height="38" Margin="0,6,0,14" Padding="10,7" FontSize="14"/></StackPanel>
   </Grid>
   <TextBlock Text="推理强度" FontSize="11" FontWeight="SemiBold" Foreground="#718096"/><ComboBox x:Name="EffortBox" Height="38" Margin="0,6,0,3" Padding="10,7" FontSize="14"><ComboBoxItem Content="low"/><ComboBoxItem Content="medium"/><ComboBoxItem Content="high"/><ComboBoxItem Content="xhigh"/></ComboBox>
   <TextBlock x:Name="ErrorText" Foreground="#C43E4D" FontSize="12" TextWrapping="Wrap" Margin="0,9,0,0"/>
  </StackPanel></Border>
  <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0"><Button x:Name="CancelButton" Content="取消" Width="88" Height="38" Margin="0,0,10,0" Background="#E9EDF4" Foreground="#344054" BorderThickness="0"/><Button x:Name="SaveButton" Content="保存配置" Width="112" Height="38" Background="#5B5FEF" Foreground="White" BorderThickness="0" FontWeight="SemiBold"/></StackPanel>
 </Grid>
</Window>
'@
    $dialog = Load-XamlWindow $xaml
    Set-ManagerWindowIcon $dialog
    $dialog.Owner = $Owner
    $nameBox = $dialog.FindName('NameBox')
    $nameBox.Text = $settings.Suffix
    $nameBox.IsReadOnly = -not $creating
    $dialog.FindName('UrlBox').Text = if ($settings.Url) { $settings.Url } else { 'https://api.openai.com/v1' }
    $dialog.FindName('ModelBox').Text = if ($settings.Model) { $settings.Model } else { 'gpt-6.1-sol' }
    $dialog.FindName('ContextBox').Text = if ($settings.Context) { $settings.Context } else { '272000' }
    $effortBox = $dialog.FindName('EffortBox')
    foreach ($item in $effortBox.Items) { if ([string]$item.Content -eq [string]$settings.Effort) { $effortBox.SelectedItem = $item } }
    if ($null -eq $effortBox.SelectedItem) { $effortBox.SelectedIndex = 2 }
    $dialog.FindName('KeyHint').Text = if ($settings.HasKey) { '已保存 API key；留空可保留当前 key。' } else { '新 profile 必须填写 API key。' }
    if (-not $creating) { $dialog.Title = "编辑 $($settings.Name)"; $dialog.FindName('Heading').Text = "编辑 $($settings.Name)" }
    $dialog.FindName('CancelButton').Add_Click({ $dialog.DialogResult = $false })
    $dialog.FindName('SaveButton').Add_Click({
        $suffix = $nameBox.Text.Trim()
        if ($creating -and ([string]::IsNullOrWhiteSpace($suffix) -or $suffix.Length -gt 80 -or $suffix -match '[<>:"/\\|?*\x00-\x1f]' -or $suffix -in '.', '..' -or $suffix.EndsWith('.') -or $suffix.EndsWith(' '))) {
            $dialog.FindName('ErrorText').Text = '名称不能为空，且不能包含路径或文件名非法字符。'; return
        }
        if ($creating -and (Test-Path -LiteralPath (Join-Path $rootPath "profile-$suffix"))) { $dialog.FindName('ErrorText').Text = '这个 profile 名称已存在。'; return }
        try {
            if ($creating) {
                $name = "profile-$suffix"
                $profile = [pscustomobject]@{ Name=$name; Suffix=$suffix; Config=''; ConfigPath=Join-Path $rootPath "$name\codex-home\config.toml"; AuthPath=Join-Path $rootPath "$name\codex-home\auth.json"; Provider='portable_gateway'; Section='model_providers.portable_gateway'; HasKey=$false }
            } else { $name = $settings.Name; $profile = $settings }
            Save-ProfileSettings $profile $dialog.FindName('UrlBox').Text $dialog.FindName('KeyBox').Password $dialog.FindName('ModelBox').Text $dialog.FindName('ContextBox').Text ([string]$effortBox.SelectedItem.Content)
            $dialog.Tag = $name
            $dialog.DialogResult = $true
        } catch { $dialog.FindName('ErrorText').Text = $_.Exception.Message }
    })
    try {
        $accepted = $dialog.ShowDialog()
        if ($accepted -eq $true) { return [pscustomobject]@{ Tag = [string]$dialog.Tag } }
    } finally { $dialog.FindName('KeyBox').Clear(); $dialog.Close() }
}

function Get-ProfileItems {
    $running = @(Get-PortableProcesses)
    $counts = @{}
    foreach ($processInfo in $running) { if ($processInfo.ProfileName) { if (-not $counts.ContainsKey($processInfo.ProfileName)) { $counts[$processInfo.ProfileName] = 0 }; $counts[$processInfo.ProfileName]++ } }
    @(
        Get-ChildItem -LiteralPath $rootPath -Directory | Where-Object Name -Match '^profile-.+' | Sort-Object Name | ForEach-Object {
            $count = 0; if ($counts.ContainsKey($_.Name)) { $count = $counts[$_.Name] }
            [pscustomobject]@{ Name=$_.Name; Suffix=$_.Name.Substring(8); IsRunning=($count -gt 0); StatusText=if ($count) { "运行中 · $count 个进程" } else { '未运行' }; StatusColor=if ($count) { '#16856A' } else { '#788498' } }
        }
    )
}

function Request-ProfileClose([string]$Name) {
    $processes = @(Get-PortableProcesses -ProfileName $Name)
    $count = 0
    foreach ($item in $processes) {
        $process = $null
        try { $process = Get-Process -Id $item.ProcessId -ErrorAction Stop; if ($process.MainWindowHandle -ne [IntPtr]::Zero -and $process.CloseMainWindow()) { $count++ } }
        catch { } finally { if ($null -ne $process) { $process.Dispose() } }
    }
    Write-ManagerLog "Close requested for $Name; visible windows notified: $count."
    return [pscustomobject]@{ ProcessCount=$processes.Count; WindowCount=$count }
}

function Force-StopProfile([string]$Name) {
    foreach ($item in @(Get-PortableProcesses -ProfileName $Name)) {
        $process = $null
        try {
            $process = Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue
            if ($null -eq $process -or $process.HasExited) { continue }
            $null = $process.Handle
            if (-not $item.CreationDate -or -not $process.Path -or -not ([IO.Path]::GetFullPath($process.Path)).Equals($item.ExecutablePath, [StringComparison]::OrdinalIgnoreCase) -or ($process.StartTime.ToUniversalTime() - $item.CreationDate.ToUniversalTime()).Duration().TotalMilliseconds -gt 1) { continue }
            $process.Kill()
            Write-ManagerLog "Force-stopped $Name PID $($item.ProcessId)."
        } catch { Write-ManagerLog "Could not stop PID $($item.ProcessId): $($_.Exception.Message)" }
        finally { if ($null -ne $process) { $process.Dispose() } }
    }
}

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="Codex Profile Manager" Width="1000" Height="700" MinWidth="900" MinHeight="600" WindowStartupLocation="CenterScreen" Background="#F3F5F9" FontFamily="Segoe UI">
 <Window.Resources>
  <Style x:Key="ActionButton" TargetType="Button"><Setter Property="Padding" Value="16,10"/><Setter Property="FontSize" Value="13"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Cursor" Value="Hand"/><Setter Property="BorderThickness" Value="0"/><Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button"><Border x:Name="Bg" Background="{TemplateBinding Background}" CornerRadius="10" Padding="{TemplateBinding Padding}"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bg" Property="Opacity" Value="0.86"/></Trigger><Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bg" Property="Opacity" Value="0.4"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style>
  <Style TargetType="ListBoxItem"><Setter Property="Padding" Value="11,10"/><Setter Property="Margin" Value="0,0,0,8"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem"><Border x:Name="Tile" Background="Transparent" CornerRadius="12" Padding="{TemplateBinding Padding}"><ContentPresenter/></Border><ControlTemplate.Triggers><Trigger Property="IsSelected" Value="True"><Setter TargetName="Tile" Property="Background" Value="#EEF0FF"/></Trigger><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Tile" Property="Background" Value="#F5F6FB"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style>
 </Window.Resources>
 <Grid Margin="26"><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <Grid Grid.Row="0" Margin="0,0,0,20"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions><StackPanel Orientation="Horizontal"><Border Width="44" Height="44" CornerRadius="14" Background="#5B5FEF" Margin="0,0,13,0"><TextBlock Text="C" Foreground="White" FontSize="25" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border><StackPanel VerticalAlignment="Center"><TextBlock Text="Codex Profile Manager" FontSize="21" FontWeight="SemiBold" Foreground="#17243A"/><TextBlock Text="管理 profiles、启动状态与 API 配置" FontSize="12" Foreground="#7A879A" Margin="0,2,0,0"/></StackPanel></StackPanel><Button x:Name="RefreshButton" Grid.Column="1" Content="刷新状态" Background="#E9EDF4" Foreground="#344054" Style="{StaticResource ActionButton}"/></Grid>
  <Grid Grid.Row="1"><Grid.ColumnDefinitions><ColumnDefinition Width="280"/><ColumnDefinition Width="18"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
   <Border Grid.Column="0" Background="White" CornerRadius="18" Padding="17"><Grid><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions><Grid Margin="2,0,2,13"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions><StackPanel><TextBlock Text="Profiles" FontSize="15" FontWeight="SemiBold" Foreground="#17243A"/><TextBlock x:Name="CountText" Text="0 个配置" FontSize="11" Foreground="#8792A5" Margin="0,3,0,0"/></StackPanel><Button x:Name="AddButton" Grid.Column="1" Content="＋ 新建" Background="#E9EDF4" Foreground="#344054" Style="{StaticResource ActionButton}" Padding="11,7" HorizontalAlignment="Right"/></Grid><ListBox x:Name="ProfilesList" Grid.Row="1" BorderThickness="0" Background="Transparent"><ListBox.ItemTemplate><DataTemplate><StackPanel><TextBlock Text="{Binding Name}" FontSize="14" FontWeight="SemiBold" Foreground="#26354C"/><TextBlock Text="{Binding StatusText}" FontSize="11" Foreground="{Binding StatusColor}" Margin="0,4,0,0"/></StackPanel></DataTemplate></ListBox.ItemTemplate></ListBox><Border Grid.Row="2" Background="#F5F6FA" CornerRadius="10" Padding="10,9" Margin="0,8,0,0"><TextBlock Text="每份配置、API key 和桌面数据相互独立。" TextWrapping="Wrap" FontSize="11" Foreground="#7B879A"/></Border></Grid></Border>
   <Grid Grid.Column="2"><Grid.RowDefinitions><RowDefinition Height="142"/><RowDefinition Height="13"/><RowDefinition Height="145"/><RowDefinition Height="13"/><RowDefinition Height="Auto"/><RowDefinition Height="13"/><RowDefinition Height="*"/></Grid.RowDefinitions>
    <Border Grid.Row="0" Background="#202B47" CornerRadius="18" Padding="21"><Grid><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions><StackPanel VerticalAlignment="Center"><TextBlock x:Name="SelectedName" Text="选择一个 profile" FontSize="23" FontWeight="SemiBold" Foreground="White"/><TextBlock x:Name="SelectedPath" Text="从左侧选择配置，查看状态并操作。" FontSize="12" Foreground="#B7C1D5" Margin="0,6,0,0"/></StackPanel><Border x:Name="Pill" Grid.Column="1" VerticalAlignment="Top" CornerRadius="12" Background="#536178" Padding="11,7"><TextBlock x:Name="SelectedStatus" Text="未选择" Foreground="White" FontSize="11" FontWeight="SemiBold"/></Border></Grid></Border>
    <Border Grid.Row="2" Background="White" CornerRadius="18" Padding="18"><Grid><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions><TextBlock Text="配置概览" FontSize="14" FontWeight="SemiBold" Foreground="#26354C"/><Grid Grid.Row="1" Margin="0,12,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="18"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions><StackPanel><TextBlock Text="API 地址" FontSize="11" Foreground="#8792A5"/><TextBlock x:Name="ApiUrl" Text="—" FontSize="12" Foreground="#344054" Margin="0,3,0,10" TextTrimming="CharacterEllipsis"/><TextBlock Text="模型" FontSize="11" Foreground="#8792A5"/><TextBlock x:Name="ModelValue" Text="—" FontSize="12" Foreground="#344054" Margin="0,3,0,0"/></StackPanel><StackPanel Grid.Column="2"><TextBlock Text="API key" FontSize="11" Foreground="#8792A5"/><TextBlock x:Name="KeyValue" Text="—" FontSize="12" Foreground="#344054" Margin="0,3,0,10"/><TextBlock Text="上下文 · 推理" FontSize="11" Foreground="#8792A5"/><TextBlock x:Name="ReasonValue" Text="—" FontSize="12" Foreground="#344054" Margin="0,3,0,0"/></StackPanel></Grid></Grid></Border>
    <Border Grid.Row="4" Background="White" CornerRadius="16" Padding="13"><StackPanel Orientation="Horizontal" HorizontalAlignment="Center"><Button x:Name="LaunchButton" Content="启动 profile" Background="#5B5FEF" Foreground="White" Style="{StaticResource ActionButton}" MinWidth="132" Margin="0,0,9,0"/><Button x:Name="CloseButton" Content="请求关闭" Background="#E9EDF4" Foreground="#344054" Style="{StaticResource ActionButton}" MinWidth="105" Margin="0,0,9,0"/><Button x:Name="KillButton" Content="强制停止" Background="#FCEBED" Foreground="#B42335" Style="{StaticResource ActionButton}" MinWidth="105" Margin="0,0,9,0"/><Button x:Name="EditButton" Content="编辑配置" Background="#E9EDF4" Foreground="#344054" Style="{StaticResource ActionButton}" MinWidth="105"/></StackPanel></Border>
    <Border Grid.Row="6" Background="White" CornerRadius="16" Padding="16"><Grid><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions><TextBlock Text="操作记录" FontSize="13" FontWeight="SemiBold" Foreground="#26354C"/><ListBox x:Name="Activity" Grid.Row="1" Margin="0,7,0,0" BorderThickness="0" Background="Transparent" FontSize="11" Foreground="#69768B"/></Grid></Border>
   </Grid>
  </Grid>
  <TextBlock Grid.Row="2" Text="本机管理 · 记录追加到 app.log" FontSize="10" Foreground="#98A2B3" HorizontalAlignment="Right" Margin="0,11,2,0"/>
 </Grid>
</Window>
'@

try {
    $window = Load-XamlWindow $xaml
    Set-ManagerWindowIcon $window
    $list = $window.FindName('ProfilesList')
    $activity = $window.FindName('Activity')
    function Add-Activity([string]$Text) {
        [void]$activity.Items.Insert(0, "$(Get-Date -Format 'HH:mm:ss')  $Text")
        while ($activity.Items.Count -gt 35) { $activity.Items.RemoveAt($activity.Items.Count - 1) }
        Write-ManagerLog $Text
    }
    function Update-Selection {
        $selected = $list.SelectedItem
        foreach ($name in 'LaunchButton','CloseButton','KillButton','EditButton') { $window.FindName($name).IsEnabled = ($null -ne $selected) }
        if ($null -eq $selected) {
            $window.FindName('SelectedName').Text='选择一个 profile'; $window.FindName('SelectedPath').Text='从左侧选择配置，查看状态并操作。'; $window.FindName('SelectedStatus').Text='未选择'; $window.FindName('ApiUrl').Text='—'; $window.FindName('ModelValue').Text='—'; $window.FindName('KeyValue').Text='—'; $window.FindName('ReasonValue').Text='—'; return
        }
        $window.FindName('SelectedName').Text=$selected.Name; $window.FindName('SelectedPath').Text=Join-Path $rootPath $selected.Name; $window.FindName('SelectedStatus').Text=$selected.StatusText
        $window.FindName('Pill').Background=[Windows.Media.BrushConverter]::new().ConvertFromString($(if ($selected.IsRunning) { '#16856A' } else { '#536178' }))
        $window.FindName('CloseButton').IsEnabled=$selected.IsRunning; $window.FindName('KillButton').IsEnabled=$selected.IsRunning
        try {
            $settings=Read-ProfileSettings $selected.Name
            $window.FindName('ApiUrl').Text=if ($settings.Url) { $settings.Url } else { '未配置' }
            $window.FindName('ModelValue').Text=if ($settings.Model) { $settings.Model } else { '未配置' }
            $window.FindName('KeyValue').Text=if ($settings.HasKey) { '已保存 · ••••••••' } else { '未配置' }
            $window.FindName('ReasonValue').Text="$(if ($settings.Context) { $settings.Context } else { '默认' }) · $(if ($settings.Effort) { $settings.Effort } else { '默认' })"
        } catch { $window.FindName('ApiUrl').Text='配置读取失败'; $window.FindName('ModelValue').Text=$_.Exception.Message }
    }
    function Refresh-Profiles([string]$KeepName) {
        $name=if ($KeepName) { $KeepName } elseif ($list.SelectedItem) { $list.SelectedItem.Name } else { $null }
        try {
            $profiles=@(Get-ProfileItems); $list.ItemsSource=$null; $list.ItemsSource=$profiles
            $runningCount=@($profiles | Where-Object IsRunning).Count
            $window.FindName('CountText').Text="$($profiles.Count) 个配置 · $runningCount 个运行中"
            if ($name) { foreach ($item in $profiles) { if ($item.Name -eq $name) { $list.SelectedItem=$item; break } } }
            if ($null -eq $list.SelectedItem -and $list.Items.Count -gt 0) { $list.SelectedIndex=0 }
            Update-Selection
        } catch { Add-Activity "刷新失败：$($_.Exception.Message)" }
    }
    $list.Add_SelectionChanged({ Update-Selection })
    $window.FindName('RefreshButton').Add_Click({ Refresh-Profiles $null })
    $window.FindName('AddButton').Add_Click({
        $dialog=Show-SettingsWindow $window $null
        if ($dialog -and $dialog.Tag) { Add-Activity "已创建 $($dialog.Tag)"; Refresh-Profiles ([string]$dialog.Tag) }
    })
    $window.FindName('EditButton').Add_Click({
        if (-not $list.SelectedItem) { return }; $name=$list.SelectedItem.Name
        $dialog=Show-SettingsWindow $window $list.SelectedItem
        if ($dialog -and $dialog.Tag) { Add-Activity "已保存 $name 的配置"; Refresh-Profiles $name }
    })
    $window.FindName('LaunchButton').Add_Click({
        if (-not $list.SelectedItem) { return }; $selected=$list.SelectedItem
        $exe=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $args='-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "'+$startScriptPath+'" -Profile "'+$selected.Suffix+'" -ManagerLaunch'
        try { Start-Process -FilePath $exe -ArgumentList $args -WorkingDirectory $rootPath -WindowStyle Normal | Out-Null; Add-Activity "正在启动 $($selected.Name)，先准备本地应用并检查更新。"; Refresh-Profiles $selected.Name } catch { Add-Activity "启动失败：$($_.Exception.Message)" }
    })
    $window.FindName('CloseButton').Add_Click({
        if (-not $list.SelectedItem) { return }; $selected=$list.SelectedItem; $result=Request-ProfileClose $selected.Name
        if ($result.ProcessCount -eq 0) { Add-Activity "$($selected.Name) 已经没有运行中的进程。" }
        elseif ($result.WindowCount -eq 0) { Add-Activity "$($selected.Name) 没有可见窗口，仍在后台运行；可用强制停止。"; [void][Windows.MessageBox]::Show($window,'没有可见窗口可关闭。如需退出后台进程，请选择“强制停止”。','Codex Profile Manager','OK','Information') }
        else { Add-Activity "已向 $($selected.Name) 发送窗口关闭请求。" }
        Refresh-Profiles $selected.Name
    })
    $window.FindName('KillButton').Add_Click({
        if (-not $list.SelectedItem) { return }; $selected=$list.SelectedItem
        $answer=[Windows.MessageBox]::Show($window,"强制停止 $($selected.Name) 会立即结束该 profile 的进程，可能丢失未保存内容。`n`n是否继续？",'确认强制停止','YesNo','Warning')
        if ($answer -ne [Windows.MessageBoxResult]::Yes) { return }
        Force-StopProfile $selected.Name; Add-Activity "已执行 $($selected.Name) 的强制停止。"; Refresh-Profiles $selected.Name
    })
    $timer=[Windows.Threading.DispatcherTimer]::new(); $timer.Interval=[TimeSpan]::FromSeconds(3); $timer.Add_Tick({ Refresh-Profiles $null }); $window.Add_Closed({ $timer.Stop() })
    Refresh-Profiles $null; $timer.Start(); Write-ManagerLog 'Manager window opened.'; $null=$window.ShowDialog()
} catch {
    [void][Windows.MessageBox]::Show("管理器启动失败：$($_.Exception.Message)",'Codex Profile Manager','OK','Error')
    exit 1
}
