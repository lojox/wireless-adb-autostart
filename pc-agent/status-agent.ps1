$ErrorActionPreference = 'SilentlyContinue'
$running = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" | Where-Object {
    $_.CommandLine -like '*wireless-adb-agent.ps1*' -and $_.ProcessId -ne $PID
})

Write-Host "==================== 无线 ADB 电脑端守护状态 ====================" -ForegroundColor Cyan
if ($running.Count -gt 0) {
    Write-Host ("后台守护进程: 运行中 (PID: " + (($running | ForEach-Object { $_.ProcessId }) -join ', ') + ")") -ForegroundColor Green
} else {
    Write-Host "后台守护进程: 未运行（可双击 start-agent.bat 启动，或 install-autostart.bat 设置开机自启）" -ForegroundColor Yellow
}

$statePath = Join-Path $PSScriptRoot 'state.json'
if (Test-Path -LiteralPath $statePath) {
    $st = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
    Write-Host ("上次记录手机 IP : " + $st.lastKnownIp)
    Write-Host ("ADB 连接状态    : " + $(if ($st.connected) { "已连接 ($($st.connectedSerial))" } else { "未连接 ($($st.lastError))" }))
    Write-Host ("最近成功时间    : " + $st.lastSuccessTime)
    Write-Host ("移动热点状态    : " + $st.hotspotOn + " (状态刷新于 $($st.updatedAt))")
}

Write-Host "------------------------- adb devices --------------------------" -ForegroundColor Cyan
$cfg = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$adb = $cfg.adbPath
if (-not $adb) { $adb = (Get-Command adb.exe -ErrorAction SilentlyContinue).Source }
if ($adb -and (Test-Path -LiteralPath $adb)) {
    & $adb devices
} else {
    Write-Host "未找到 adb.exe（可执行 install-adb-platform-tools 或在 config.json 里指定 adbPath）" -ForegroundColor Yellow
}

$logFile = Join-Path $PSScriptRoot 'logs\agent.log'
if (Test-Path -LiteralPath $logFile) {
    Write-Host "----------------------- 最近 20 行日志 -------------------------" -ForegroundColor Cyan
    Get-Content -LiteralPath $logFile -Tail 20 -Encoding UTF8
}
Write-Host "=================================================================" -ForegroundColor Cyan
