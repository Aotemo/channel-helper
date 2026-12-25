[CmdletBinding(DefaultParameterSetName='Pair')]
param(
    [Parameter(Mandatory, Position=0, ParameterSetName='Pair')]
    [ValidatePattern('^[a-zA-Z0-9_][a-zA-Z0-9_@.-]{0,127}$')]
    [string] $Server,
    [Parameter(Mandatory, ParameterSetName='Update')]
    [switch] $Update,
    [switch] $AutoStart
)
$ErrorActionPreference = 'Stop'
$root = Join-Path $env:LOCALAPPDATA 'PiClipboard'
$exe = Join-Path $root 'PiClipboard.exe'
$peer = Join-Path $root 'peer.bin'
$label = Join-Path $root 'host.txt'
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
if (!(Test-Path $compiler)) { throw 'Install .NET Framework 4.8.' }
if ($Update -and (!(Test-Path $peer) -or !(Test-Path $label))) { throw 'Pair first: install.ps1 SSH_HOST' }
if (Get-Process PiClipboard -ErrorAction SilentlyContinue) { throw 'Exit Pi Clipboard from the tray first.' }
$probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 18944)
$probe.ExclusiveAddressUse = $true
try { $probe.Start() } finally { $probe.Stop() }
New-Item -ItemType Directory -Force -Path $root | Out-Null
$work = New-Item -ItemType Directory -Path (Join-Path $root ([guid]::NewGuid().ToString()))
try {
    $binary = Join-Path $work.FullName 'PiClipboard.exe'
    & $compiler /nologo /target:winexe /codepage:65001 /optimize+ /reference:System.Security.dll /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "/out:$binary" (Join-Path $PSScriptRoot 'Clipboard.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Compilation failed.' }
    if (!$Update) {
        Write-Host "Pairing replaces the token on $Server for the selected device (default if LC_PI_BRIDGE is unset)."
        if ((Read-Host 'Type YES to continue') -cne 'YES') { throw 'Cancelled.' }
        Add-Type -AssemblyName System.Security
        $key = [byte[]]::new(32)
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($key) } finally { $rng.Dispose() }
        $sealedKey = [Security.Cryptography.ProtectedData]::Protect($key, [Text.Encoding]::UTF8.GetBytes($Server), [Security.Cryptography.DataProtectionScope]::CurrentUser)
        $newPeer = Join-Path $work.FullName 'peer.bin'
        $newLabel = Join-Path $work.FullName 'host.txt'
        [IO.File]::WriteAllBytes($newPeer, $sealedKey)
        [IO.File]::WriteAllText($newLabel, $Server)
        # The server selects the device slot from the authenticated SSH session.
        $remote = '~/.local/bin/pi_bridge.py --pair'
        [BitConverter]::ToString($key).Replace('-', '') | ssh.exe -T -o ClearAllForwardings=yes $Server $remote
        if ($LASTEXITCODE -ne 0) { throw 'SSH pairing failed. Check the SSH alias and Linux installation.' }
        Move-Item -Force $newPeer $peer
        Move-Item -Force $newLabel $label
    }
    Move-Item -Force $binary $exe
    if ($AutoStart) {
        $run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        New-ItemProperty -Path $run -Name PiClipboard -PropertyType String -Value ('"' + $exe + '"') -Force | Out-Null
    }
    Start-Process -FilePath $exe
    Write-Host "Check the Pi Clipboard tray icon. To restart: $exe"
} finally {
    Remove-Item -LiteralPath $work.FullName -Recurse -Force
}
