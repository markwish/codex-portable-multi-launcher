#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Version = '1.0.0'
)

$ErrorActionPreference = 'Stop'
$null = Add-Type -AssemblyName System.IO.Compression.FileSystem
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$sourcePath = Join-Path $PSScriptRoot 'PortableBootstrap.cs'
$iconPath = Join-Path $repoRoot 'manager.ico'
$distPath = Join-Path $repoRoot 'dist'
$workPath = Join-Path $env:TEMP ('codex-portable-release-' + [Guid]::NewGuid().ToString('N'))
$payloadPath = Join-Path $workPath 'payload'
$payloadZip = Join-Path $workPath 'payload.zip'
$outputPath = Join-Path $distPath ("Codex-Profile-Manager-v{0}.exe" -f $Version)

$runtimeFiles = @(
    'Manager.cmd',
    'Manager.ps1',
    'Processes.ps1',
    'Start.cmd',
    'Start.ps1',
    'Stop.cmd',
    'Stop.ps1',
    'Update.ps1',
    'README.md',
    'LICENSE',
    'manager.ico'
)

$compilerCandidates = @(
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
)
$compiler = $compilerCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $compiler) { throw 'Could not find the .NET Framework C# compiler (csc.exe).' }
if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) { throw "Missing bootstrap source: $sourcePath" }
if (-not (Test-Path -LiteralPath $iconPath -PathType Leaf)) { throw "Missing manager icon: $iconPath" }

New-Item -ItemType Directory -Path $payloadPath -Force | Out-Null
New-Item -ItemType Directory -Path $distPath -Force | Out-Null
foreach ($relativePath in $runtimeFiles) {
    $source = Join-Path $repoRoot $relativePath
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing release file: $source" }
    Copy-Item -LiteralPath $source -Destination (Join-Path $payloadPath $relativePath)
}

try {
    if (Test-Path -LiteralPath $payloadZip) { Remove-Item -LiteralPath $payloadZip -Force }
    [IO.Compression.ZipFile]::CreateFromDirectory($payloadPath, $payloadZip, [IO.Compression.CompressionLevel]::Optimal, $false)
    if (Test-Path -LiteralPath $outputPath) { Remove-Item -LiteralPath $outputPath -Force }

    $arguments = @(
        '/nologo',
        '/target:winexe',
        '/optimize+',
        '/r:System.Windows.Forms.dll',
        '/r:System.Drawing.dll',
        '/r:System.IO.Compression.dll',
        '/r:System.IO.Compression.FileSystem.dll',
        ("/win32icon:{0}" -f $iconPath),
        ("/resource:{0},CodexPortable.Payload.zip" -f $payloadZip),
        ("/out:{0}" -f $outputPath),
        $sourcePath
    )
    & $compiler @arguments
    if ($LASTEXITCODE -ne 0) { throw "C# compiler exited with code $LASTEXITCODE." }
    if (-not (Test-Path -LiteralPath $outputPath -PathType Leaf)) { throw 'The portable launcher EXE was not created.' }

    $file = Get-Item -LiteralPath $outputPath
    $hash = (Get-FileHash -LiteralPath $outputPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Set-Content -LiteralPath ($outputPath + '.sha256') -Value ("{0}  {1}" -f $hash, $file.Name) -Encoding ASCII
    Write-Output ("Created: {0}" -f $outputPath)
    Write-Output ("Size: {0:N1} MB" -f ($file.Length / 1MB))
    Write-Output ("SHA-256: {0}" -f $hash)
}
finally {
    if (Test-Path -LiteralPath $workPath) { Remove-Item -LiteralPath $workPath -Recurse -Force }
}
