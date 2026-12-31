param(
    [string]$ModuleDir = (Join-Path $PSScriptRoot 'module'),
    [string]$OutZip = (Join-Path $PSScriptRoot 'dist\wireless_adb_autostart.zip'),
    [string]$AdbKeyPub = '',
    [string]$ConfigFile = '',
    [string]$Version = ''
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

if (-not (Test-Path -LiteralPath $ModuleDir)) {
    throw "ModuleDir 不存在: $ModuleDir"
}

$stage = Join-Path ([System.IO.Path]::GetTempPath()) ("wadb_build_" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null

try {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    # Copy all module files with normalized LF and UTF-8 (no BOM)
    $files = Get-ChildItem -LiteralPath $ModuleDir -Recurse -File
    foreach ($f in $files) {
        $rel = $f.FullName.Substring((Resolve-Path $ModuleDir).Path.Length).TrimStart('\', '/')
        $dest = Join-Path $stage $rel
        $destDir = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }

        $raw = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
        $raw = $raw.TrimStart([char]0xFEFF)
        $raw = $raw -replace "`r`n", "`n"
        $raw = $raw -replace "`r", "`n"
        if (-not $raw.EndsWith("`n")) { $raw += "`n" }

        if ($Version -ne '' -and $rel -eq 'module.prop') {
            $lines = $raw -split "`n"
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -like 'version=*') {
                    $lines[$i] = "version=$Version"
                }
                elseif ($lines[$i] -like 'versionCode=*' -and $Version -match '^v?(\d+)\.(\d+)\.(\d+)') {
                    $code = [int]$Matches[1] * 10000 + [int]$Matches[2] * 100 + [int]$Matches[3]
                    $lines[$i] = "versionCode=$code"
                }
            }
            $raw = ($lines -join "`n")
        }

        [System.IO.File]::WriteAllText($dest, $raw, $utf8NoBom)
    }

    # Optionally embed adbkey.pub and config.conf (customize.sh moves them out to /data/adb/wireless-adb/)
    if ($AdbKeyPub -ne '' -and (Test-Path -LiteralPath $AdbKeyPub)) {
        $keyText = ([System.IO.File]::ReadAllText($AdbKeyPub, [System.Text.Encoding]::UTF8)).Trim() -replace "`r", ""
        [System.IO.File]::WriteAllText((Join-Path $stage 'adbkey.pub'), ($keyText + "`n"), $utf8NoBom)
    }
    if ($ConfigFile -ne '' -and (Test-Path -LiteralPath $ConfigFile)) {
        $cfgText = [System.IO.File]::ReadAllText($ConfigFile, [System.Text.Encoding]::UTF8)
        $cfgText = $cfgText -replace "`r`n", "`n" -replace "`r", "`n"
        [System.IO.File]::WriteAllText((Join-Path $stage 'config.conf'), $cfgText, $utf8NoBom)
    }

    $outDir = Split-Path -Parent $OutZip
    if (-not (Test-Path -LiteralPath $outDir)) {
        New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    }
    if (Test-Path -LiteralPath $OutZip) {
        Remove-Item -LiteralPath $OutZip -Force
    }

    $zipStream = [System.IO.File]::Open($OutZip, [System.IO.FileMode]::CreateNew)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($zipStream, [System.IO.Compression.ZipArchiveMode]::Create, $false)
        try {
            $stagedFiles = Get-ChildItem -LiteralPath $stage -Recurse -File | Sort-Object FullName
            foreach ($sf in $stagedFiles) {
                $rel = $sf.FullName.Substring($stage.Length).TrimStart('\', '/') -replace '\\', '/'
                $entry = $zip.CreateEntry($rel, [System.IO.Compression.CompressionLevel]::Optimal)
                $es = $entry.Open()
                try {
                    $fs = [System.IO.File]::OpenRead($sf.FullName)
                    try { $fs.CopyTo($es) } finally { $fs.Dispose() }
                } finally {
                    $es.Dispose()
                }
            }
        } finally {
            $zip.Dispose()
        }
    } finally {
        $zipStream.Dispose()
    }

    $hash = (Get-FileHash -LiteralPath $OutZip -Algorithm SHA256).Hash
    Write-Host "打包成功: $OutZip"
    Write-Host "SHA256 : $hash"

    # Verify entries
    $z = [System.IO.Compression.ZipFile]::OpenRead($OutZip)
    try {
        foreach ($e in $z.Entries) {
            Write-Host ("  " + $e.Length.ToString().PadLeft(8) + "  " + $e.FullName)
            if ($e.FullName -like '*\*') { throw "ZIP 内包含反斜杠路径: $($e.FullName)" }
        }
    } finally {
        $z.Dispose()
    }
}
finally {
    if (Test-Path -LiteralPath $stage) {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}
