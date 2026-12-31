$ErrorActionPreference = 'SilentlyContinue'
$TaskName = 'WirelessAdbAutoConnect'

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "已移除任务计划自启项: $TaskName" -ForegroundColor Green
} else {
    Write-Host "未找到任务计划自启项（无需移除）。" -ForegroundColor Yellow
}

$startup = [Environment]::GetFolderPath('Startup')
$lnkPath = Join-Path $startup 'WirelessAdbAutoConnect.lnk'
if (Test-Path -LiteralPath $lnkPath) {
    Remove-Item -LiteralPath $lnkPath -Force
    Write-Host "已移除启动文件夹快捷方式: $lnkPath" -ForegroundColor Green
}

& (Join-Path $PSScriptRoot 'stop-agent.ps1')
Write-Host "开机自启已取消，当前后台守护也已停止。" -ForegroundColor Cyan
