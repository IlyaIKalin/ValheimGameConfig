@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "VH_ROOT=E:\Valheim"
set "VH_CMD=%~f0"
set "VH_MODE=backup"
if /i "%~1"=="install" set "VH_MODE=install"
if not "%~1"=="" if /i not "%~1"=="install" (
    echo Usage: Backup-Valheim.cmd [install]
    exit /b 2
)
rem Use Windows' built-in ZIP and hashing APIs. No separate PS1 file is needed.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -Command "$ErrorActionPreference='Stop'; $code=[IO.File]::ReadAllText($env:VH_CMD); & ([scriptblock]::Create(($code -split '(?m)^:BackupCode\r?$',2)[1]))"
exit /b %errorlevel%

:BackupCode
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression
$Root = (Get-Item -LiteralPath $env:VH_ROOT).FullName
$Destination = Join-Path $Root 'ARCH'
$Destination = [IO.Path]::GetFullPath($Destination)
$separator = [IO.Path]::DirectorySeparatorChar
$folders = @('Saves','Valheim dedicated server/BepInEx/config/RunicCharacterVault')
foreach ($folder in $folders) {
    $source = [IO.Path]::GetFullPath((Join-Path $Root $folder))
    if (($Destination + $separator).StartsWith($source + $separator, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Backup destination must be outside the save folders.'
    }
    if (!(Test-Path -LiteralPath $source -PathType Container)) { throw "Missing save folder: $source" }
}
[void][IO.Directory]::CreateDirectory($Destination)
function Get-SaveInventory {
    $files = @{}
    $worldFound = $false
    foreach ($folder in $folders) {
        $base = Join-Path $Root $folder
        foreach ($file in (Get-ChildItem -LiteralPath $base -File -Recurse -Force)) {
            $name = $folder + '/' + $file.FullName.Substring($base.Length + 1).Replace('\','/')
            if ($name -like 'Saves/worlds_local/fg765hak5/*.fwl2' -and $file.Length -gt 0) { $worldFound = $true }
            $files.Add($name, $file)
        }
    }
    if (!$worldFound) { throw 'No fg765hak5 world metadata found in Saves/worlds_local.' }
    return $files
}
function Open-SaveFile($file) {
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    return [IO.File]::Open($file.FullName, 'Open', 'Read', $share)
}
function New-VerifiedZip($path) {
    $files = Get-SaveInventory
    $stream = [IO.File]::Open($path, 'CreateNew', 'ReadWrite', 'None')
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream, 'Create', $true)
        try {
            foreach ($name in $files.Keys) {
                $entry = $zip.CreateEntry($name, [IO.Compression.CompressionLevel]::Fastest)
                $entry.LastWriteTime = $files[$name].LastWriteTime
                $src = Open-SaveFile $files[$name]
                try {
                    $dst = $entry.Open()
                    try { $src.CopyTo($dst) } finally { $dst.Dispose() }
                } finally { $src.Dispose() }
            }
        } finally { $zip.Dispose() }
        $stream.Flush($true)
        $stream.Position = 0
        $zip = [IO.Compression.ZipArchive]::new($stream, 'Read', $true)
        $hash = [Security.Cryptography.SHA256]::Create()
        try {
            if ($zip.Entries.Count -ne $files.Count) { throw 'Incomplete archive.' }
            foreach ($entry in $zip.Entries) {
                $src = Open-SaveFile $files[$entry.FullName]
                try { $expected = [Convert]::ToBase64String($hash.ComputeHash($src)) } finally { $src.Dispose() }
                $dst = $entry.Open()
                try { $actual = [Convert]::ToBase64String($hash.ComputeHash($dst)) } finally { $dst.Dispose() }
                if ($expected -cne $actual) { throw "Content changed: $($entry.FullName)" }
            }
        } finally { $hash.Dispose(); $zip.Dispose() }
        $after = Get-SaveInventory
        if ($after.Count -ne $files.Count) { throw 'Save file list changed.' }
        foreach ($name in $files.Keys) {
            if (!$after.ContainsKey($name) -or $files[$name].Length -ne $after[$name].Length -or
                $files[$name].LastWriteTimeUtc -ne $after[$name].LastWriteTimeUtc) {
                throw "Save changed: $name"
            }
        }
    } finally { $stream.Dispose() }
}
$lock = [IO.File]::Open((Join-Path $Destination 'backup.lock'), 'OpenOrCreate', 'Write', 'None')
try {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff')
        $archive = Join-Path $Destination "TopLounge-$stamp.zip"
        $temp = "$archive.partial"
        try {
            New-VerifiedZip $temp
            [IO.File]::Move($temp, $archive)
            Write-Output "Verified: $archive"
            break
        } catch {
            if ($attempt -eq 3) { throw }
            Write-Warning $_.Exception.Message
            Start-Sleep -Seconds 10
        } finally {
            if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
        }
    }
    # Prune only our completed backups after a verified replacement exists.
    $cutoff = [DateTime]::UtcNow.AddDays(-10)
    Get-ChildItem -LiteralPath $Destination -File -Filter 'TopLounge-*.zip' |
        Where-Object {
            $_.Name -match '^TopLounge-\d{8}-\d{6}-\d{3}\.zip$' -and
            $_.LastWriteTimeUtc -lt $cutoff -and $_.FullName -ne $archive
        } | ForEach-Object { Remove-Item -LiteralPath $_.FullName }
} finally { $lock.Dispose() }

if ($env:VH_MODE -eq 'install') {
    $arguments = '/d /s /c ""{0}""' -f $env:VH_CMD
    $action = New-ScheduledTaskAction -Execute $env:ComSpec -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddHours(1) -RepetitionInterval (New-TimeSpan -Hours 1)
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType S4U -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName 'TopLounge-HourlyBackup' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force
}
