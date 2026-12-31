$ErrorActionPreference = 'SilentlyContinue'
$running = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" | Where-Object {
    $_.CommandLine -like '*wireless-adb-agent.ps1*' -and $_.ProcessId -ne $PID
})

if ($running.Count -eq 0) {
    Write-Host "守护进程当前未在运行。" -ForegroundColor Yellow
} else {
    foreach ($p in $running) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host "已停止守护进程 (PID: $($p.ProcessId))。" -ForegroundColor Green
    }
}
