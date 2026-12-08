param(
    [Parameter(Mandatory = $true)][string]$PreviousZip,
    [Parameter(Mandatory = $true)][string]$CurrentZip,
    [string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$previousPath = (Resolve-Path -LiteralPath $PreviousZip).ProviderPath
$currentPath = (Resolve-Path -LiteralPath $CurrentZip).ProviderPath
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Split-Path -Parent $currentPath
}

function Get-PackageVersion([string]$Path) {
    $match = [regex]::Match(
        [IO.Path]::GetFileName($Path),
        '^mengren-kuaichuan-windows-x64-v(\d+\.\d+\.\d+)\.zip$'
    )
    if (-not $match.Success) { throw "Invalid full package filename: $Path" }
    return $match.Groups[1].Value
}

function Get-FileEntries([IO.Compression.ZipArchive]$Zip) {
    $entries = @{}
    foreach ($entry in $Zip.Entries) {
        $name = $entry.FullName.Replace('\', '/')
        if ($name.EndsWith('/')) { continue }
        if (($name.Split('/') | Where-Object { $_ -eq '' -or $_ -match '[\:*?"<>|\x00-\x1f]|[. ]$' }) -or
            $entries.ContainsKey($name) -or $name -ieq 'windows-delta.json') {
            throw "Invalid ZIP entry: $name"
        }
        $entries[$name] = $entry
    }
    return $entries
}

function Get-EntryHash([IO.Compression.ZipArchiveEntry]$Entry) {
    $stream = $Entry.Open()
    try {
        return [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-', '').ToLowerInvariant()
    } finally {
        $stream.Dispose()
    }
}

$fromVersion = Get-PackageVersion $previousPath
$toVersion = Get-PackageVersion $currentPath
if ([version]$fromVersion -ge [version]$toVersion) { throw 'The base version must be older.' }
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$output = Join-Path (Resolve-Path -LiteralPath $OutputDirectory).ProviderPath "mengren-kuaichuan-windows-x64-v$toVersion-from-v$fromVersion.mrcupdate"
$partial = "$output.part"
if ((Test-Path -LiteralPath $output) -or (Test-Path -LiteralPath $partial)) {
    throw "The slim package already exists: $output"
}
$hasher = [Security.Cryptography.SHA256]::Create()
$oldArchive = $null
$newArchive = $null
$deltaArchive = $null
try {
    $oldArchive = [IO.Compression.ZipFile]::OpenRead($previousPath)
    $newArchive = [IO.Compression.ZipFile]::OpenRead($currentPath)
    $previousFiles = Get-FileEntries $oldArchive
    $currentFiles = Get-FileEntries $newArchive
    $exeName = [string][char]0x731B + [char]0x4EBA + [char]0x5FEB + [char]0x4F20 + '.exe'
    $alwaysInclude = @($exeName, 'data/app.so')
    foreach ($name in $alwaysInclude + @('flutter_windows.dll', 'data/icudtl.dat')) {
        if (-not $currentFiles.ContainsKey($name)) { throw "Missing file in the full package: $name" }
    }
    $deltaArchive = [IO.Compression.ZipFile]::Open($partial, [IO.Compression.ZipArchiveMode]::Create)
    $reused = [ordered]@{}
    foreach ($name in ($currentFiles.Keys | Sort-Object)) {
        $entry = $currentFiles[$name]
        if ($name -notin $alwaysInclude -and $previousFiles.ContainsKey($name) -and
            $entry.Length -eq $previousFiles[$name].Length) {
            $digest = Get-EntryHash $entry
            if ($digest -eq (Get-EntryHash $previousFiles[$name])) {
                $reused[$name] = $digest
                continue
            }
        }
        $source = $entry.Open()
        try {
            $destination = $deltaArchive.CreateEntry($name, [IO.Compression.CompressionLevel]::Optimal).Open()
            try { $source.CopyTo($destination) } finally { $destination.Dispose() }
        } finally { $source.Dispose() }
    }
    $manifest = @{
        format = 1
        fromVersion = $fromVersion
        toVersion = $toVersion
        reused = $reused
    } | ConvertTo-Json -Depth 3 -Compress
    $manifestStream = $deltaArchive.CreateEntry('windows-delta.json').Open()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($manifest)
        $manifestStream.Write($bytes, 0, $bytes.Length)
    } finally {
        $manifestStream.Dispose()
    }
    $deltaArchive.Dispose()
    $deltaArchive = $null
    if ((Get-Item -LiteralPath $partial).Length -lt (Get-Item -LiteralPath $currentPath).Length) {
        Move-Item -LiteralPath $partial -Destination $output
        Get-FileHash -Algorithm SHA256 -LiteralPath $output
    } else {
        Write-Output 'The slim package does not save data. Publish only the full package.'
    }
} finally {
    if ($deltaArchive) { $deltaArchive.Dispose() }
    if ($newArchive) { $newArchive.Dispose() }
    if ($oldArchive) { $oldArchive.Dispose() }
    $hasher.Dispose()
    if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial }
}
