$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'wireless-adb-agent.ps1'
$workingDir = $PSScriptRoot

$running = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue | Where-Object {
    $_.CommandLine -like '*wireless-adb-agent.ps1*' -and $_.ProcessId -ne $PID
})

if ($running.Count -gt 0) {
    $pids = ($running | ForEach-Object { $_.ProcessId }) -join ', '
    Write-Host "守护进程已在后台运行中 (PID: $pids)，无需重复启动。" -ForegroundColor Cyan
    exit 0
}

Start-Process -FilePath 'powershell.exe' -ArgumentList @(
    '-NoProfile',
    '-ExecutionPolicy', 'Bypass',
    '-WindowStyle', 'Hidden',
    '-File', ('"{0}"' -f $scriptPath)
) -WorkingDirectory $workingDir -WindowStyle Hidden

Start-Sleep -Seconds 2
$check = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue | Where-Object {
    $_.CommandLine -like '*wireless-adb-agent.ps1*' -and $_.ProcessId -ne $PID
})
if ($check.Count -gt 0) {
    Write-Host "已在后台启动无线 ADB 自动连接守护 (PID: $($check[0].ProcessId))。" -ForegroundColor Green
} else {
    Write-Host "启动未确认成功，请查看 logs\agent.log 或运行 status-agent.bat。" -ForegroundColor Yellow
}
