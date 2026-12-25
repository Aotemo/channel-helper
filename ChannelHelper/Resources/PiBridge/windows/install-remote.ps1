$ErrorActionPreference = 'Stop'

$keyHex = $env:CH_PI_KEY_HEX
$hostLabel = $env:CH_PI_HOST
$autoStart = $env:CH_PI_AUTOSTART -eq '1'
if ($keyHex -notmatch '^[0-9a-fA-F]{64}$') { throw 'Invalid pairing key.' }
if ([string]::IsNullOrWhiteSpace($hostLabel)) { throw 'Missing host label.' }

$root = Join-Path $env:LOCALAPPDATA 'PiClipboard'
$exe = Join-Path $root 'PiClipboard.exe'
$peer = Join-Path $root 'peer.bin'
$label = Join-Path $root 'host.txt'
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
if (!(Test-Path $compiler)) { throw 'Install .NET Framework 4.8.' }

Get-Process PiClipboard -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 250
$probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 18944)
$probe.ExclusiveAddressUse = $true
try { $probe.Start() } finally { $probe.Stop() }

New-Item -ItemType Directory -Force -Path $root | Out-Null
$work = New-Item -ItemType Directory -Path (Join-Path $root ([guid]::NewGuid().ToString()))
try {
    $binary = Join-Path $work.FullName 'PiClipboard.exe'
    & $compiler /nologo /target:winexe /codepage:65001 /optimize+ /reference:System.Security.dll /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "/out:$binary" (Join-Path $PSScriptRoot 'Clipboard.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Compilation failed.' }

    Add-Type -AssemblyName System.Security
    $key = New-Object byte[] 32
    for ($i = 0; $i -lt 32; $i++) {
        $key[$i] = [Convert]::ToByte($keyHex.Substring($i * 2, 2), 16)
    }
    $sealedKey = [Security.Cryptography.ProtectedData]::Protect(
        $key,
        [Text.Encoding]::UTF8.GetBytes($hostLabel),
        [Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    [IO.File]::WriteAllBytes((Join-Path $work.FullName 'peer.bin'), $sealedKey)
    [IO.File]::WriteAllText((Join-Path $work.FullName 'host.txt'), $hostLabel, (New-Object Text.UTF8Encoding -ArgumentList $false))
    Move-Item -Force (Join-Path $work.FullName 'peer.bin') $peer
    Move-Item -Force (Join-Path $work.FullName 'host.txt') $label
    Move-Item -Force $binary $exe

    $run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if ($autoStart) {
        New-ItemProperty -Path $run -Name PiClipboard -PropertyType String -Value ('"' + $exe + '"') -Force | Out-Null
    } else {
        Remove-ItemProperty -Path $run -Name PiClipboard -ErrorAction SilentlyContinue
    }
    Start-Process -FilePath $exe
    Write-Output 'Pi Clipboard Windows service ready'
} finally {
    Remove-Item -LiteralPath $work.FullName -Recurse -Force -ErrorAction SilentlyContinue
}
