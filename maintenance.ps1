param([string]$Action = '')

$ErrorActionPreference = 'Stop'

$RootDir = $PSScriptRoot
$PcCfgPath = Join-Path $RootDir 'pc-agent\config.json'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Invoke-ExeProcess {
    param([string]$FilePath, [string]$ArgumentsString, [int]$TimeoutSec = 30)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $ArgumentsString
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    try {
        [void]$p.Start()
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            try { $p.Kill() } catch {}
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'TIMEOUT' }
        }
        return [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = $outTask.Result; StdErr = $errTask.Result }
    } finally { $p.Dispose() }
}

$script:Adb = (Get-Command adb.exe -ErrorAction SilentlyContinue).Source
if (-not $script:Adb -and (Test-Path $PcCfgPath)) {
    $c = Get-Content -LiteralPath $PcCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($c.adbPath -and (Test-Path $c.adbPath)) { $script:Adb = $c.adbPath }
}
if (-not $script:Adb) { throw "未找到 adb.exe。" }

function Invoke-AdbArgs {
    param([string[]]$AdbArgs, [int]$TimeoutSec = 30)
    $quoted = foreach ($a in $AdbArgs) {
        $s = [string]$a
        if ($s -match '\s' -and $s -notmatch '"') { '"' + $s + '"' } else { $s }
    }
    return (Invoke-ExeProcess -FilePath $script:Adb -ArgumentsString ($quoted -join ' ') -TimeoutSec $TimeoutSec)
}

function Invoke-SuShell {
    param([string]$DeviceSerial, [string]$ScriptText, [int]$TimeoutSec = 30)
    $clean = $ScriptText -replace "`r`n", "`n" -replace "`r", "`n"
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($clean))
    $inner = "echo $b64 | base64 -d | sh"
    $remote = "su -c '$inner'"
    return (Invoke-AdbArgs -AdbArgs @('-s', $DeviceSerial, 'shell', $remote) -TimeoutSec $TimeoutSec)
}

function Get-TargetDevice {
    [void](Invoke-AdbArgs -AdbArgs @('start-server') -TimeoutSec 15)
    $r = Invoke-AdbArgs -AdbArgs @('devices') -TimeoutSec 15
    $devs = New-Object System.Collections.Generic.List[object]
    foreach ($line in ($r.StdOut -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('List of') -or $t.StartsWith('*')) { continue }
        $p = $t -split '\s+'
        if ($p.Count -ge 2 -and $p[1] -eq 'device') { $devs.Add($p[0]) }
    }
    if ($devs.Count -eq 0) {
        # Try auto-connect known config port on last known IP
        $stPath = Join-Path $RootDir 'pc-agent\state.json'
        if (Test-Path $stPath) {
            $st = Get-Content -LiteralPath $stPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($st.lastKnownIp -and $st.port) {
                [void](Invoke-AdbArgs -AdbArgs @('connect', "$($st.lastKnownIp):$($st.port)") -TimeoutSec 8)
            }
        }
        $r2 = Invoke-AdbArgs -AdbArgs @('devices') -TimeoutSec 15
        foreach ($line in ($r2.StdOut -split "`r?`n")) {
            $t = $line.Trim()
            $p = $t -split '\s+'
            if ($p.Count -ge 2 -and $p[1] -eq 'device') { $devs.Add($p[0]) }
        }
    }
    if ($devs.Count -eq 0) {
        throw "当前 adb devices 中没有 device 状态的在线手机。请确认手机在线且已连接 Wi-Fi。"
    }
    if ($devs.Count -eq 1) { return [string]$devs[0] }

    Write-Host "检测到多台在线设备：" -ForegroundColor Yellow
    for ($i = 0; $i -lt $devs.Count; $i++) { Write-Host "  [$($i+1)] $($devs[$i])" }
    $sel = Read-Host "请选择要维护的手机序号"
    $idx = 0
    if (-not [int]::TryParse($sel, [ref]$idx) -or $idx -lt 1 -or $idx -gt $devs.Count) { throw "选择无效" }
    return [string]$devs[$idx - 1]
}

function Invoke-MaintenanceAction {
    param([string]$Act)
    $serial = Get-TargetDevice
    Write-Host "目标设备: $serial" -ForegroundColor Cyan

    switch ($Act) {
        'status' {
            $r = Invoke-SuShell -DeviceSerial $serial -ScriptText 'sh /data/adb/modules/wireless_adb_autostart/action.sh status' -TimeoutSec 40
            Write-Host $r.StdOut
        }
        'pause' {
            $r = Invoke-SuShell -DeviceSerial $serial -ScriptText 'sh /data/adb/modules/wireless_adb_autostart/action.sh pause' -TimeoutSec 40
            Write-Host $r.StdOut
        }
        'resume' {
            $r = Invoke-SuShell -DeviceSerial $serial -ScriptText 'sh /data/adb/modules/wireless_adb_autostart/action.sh resume' -TimeoutSec 40
            Write-Host $r.StdOut
        }
        'reload' {
            $r = Invoke-SuShell -DeviceSerial $serial -ScriptText 'sh /data/adb/modules/wireless_adb_autostart/action.sh reload' -TimeoutSec 40
            Write-Host $r.StdOut
        }
        'synckey' {
            $keyPub = Join-Path $env:USERPROFILE '.android\adbkey.pub'
            if (-not (Test-Path $keyPub)) { throw "未找到本机公钥 $keyPub" }
            $keyB64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($keyPub))
            $script = @"
mkdir -p /data/adb/wireless-adb
echo $keyB64 | base64 -d > /data/adb/wireless-adb/adbkey.pub
chmod 0600 /data/adb/wireless-adb/adbkey.pub
sh /data/adb/modules/wireless_adb_autostart/action.sh resume
"@ -replace "`r`n", "`n"
            $r = Invoke-SuShell -DeviceSerial $serial -ScriptText $script -TimeoutSec 40
            Write-Host $r.StdOut
            Write-Host "已把当前这台电脑的 adbkey.pub 同步到手机并恢复连接。" -ForegroundColor Green
        }
        'disable_module' {
            $script = @'
ACT=/data/adb/modules/wireless_adb_autostart/action.sh
if [ -f "$ACT" ]; then sh "$ACT" pause; fi
touch /data/adb/modules/wireless_adb_autostart/disable 2>/dev/null
touch /data/adb/modules/wireless_adb_autostart/remove 2>/dev/null
echo "已写入 disable 和 remove 标记，并关闭了 TCP 端口。重启手机后框架会自动移除该模块。"
'@
            $r = Invoke-SuShell -DeviceSerial $serial -ScriptText $script -TimeoutSec 30
            Write-Host $r.StdOut -ForegroundColor Green
        }
        default { throw "未知操作: $Act" }
    }
}

if ($Action) {
    Invoke-MaintenanceAction -Act $Action
    exit 0
}

while ($true) {
    Write-Host ""
    Write-Host "================ 手机无线 ADB 应急与维护菜单 ================" -ForegroundColor Cyan
    Write-Host "  [1] 查看手机端模块状态、监听端口与最近日志"
    Write-Host "  [2] 立即暂停手机无线 ADB（关闭 TCP 端口）"
    Write-Host "  [3] 立即恢复手机无线 ADB"
    Write-Host "  [4] 强制重载一次 adbd 并拉起配置端口"
    Write-Host "  [5] 同步这台电脑的公钥到手机（换电脑/重装系统后用）"
    Write-Host "  [6] 应急停用模块：关端口 + 标记下次重启自动卸载"
    Write-Host "  [0] 退出"
    $choice = Read-Host "请输入序号"
    switch ($choice) {
        '1' { try { Invoke-MaintenanceAction 'status' } catch { Write-Host $_.Exception.Message -ForegroundColor Red } }
        '2' { try { Invoke-MaintenanceAction 'pause' } catch { Write-Host $_.Exception.Message -ForegroundColor Red } }
        '3' { try { Invoke-MaintenanceAction 'resume' } catch { Write-Host $_.Exception.Message -ForegroundColor Red } }
        '4' { try { Invoke-MaintenanceAction 'reload' } catch { Write-Host $_.Exception.Message -ForegroundColor Red } }
        '5' { try { Invoke-MaintenanceAction 'synckey' } catch { Write-Host $_.Exception.Message -ForegroundColor Red } }
        '6' {
            $yes = Read-Host "确认停用并标记下次重启卸载？输入 YES 确认"
            if ($yes -eq 'YES') { try { Invoke-MaintenanceAction 'disable_module' } catch { Write-Host $_.Exception.Message -ForegroundColor Red } }
        }
        '0' { exit 0 }
        default { Write-Host "无效输入" }
    }
}
