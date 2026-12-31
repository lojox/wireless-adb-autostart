$ErrorActionPreference = 'Stop'
$TaskName = 'WirelessAdbAutoConnect'
$agentPath = Join-Path $PSScriptRoot 'wireless-adb-agent.ps1'
$workDir = $PSScriptRoot

$psArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$agentPath`""
$method = ''

try {
    # Task Scheduler method: runs at current user logon, unlimited execution time (not killed after 3 days),
    # restarts only at logon (no auto-restart storm when manually stopped), no admin required for Limited Interactive task.
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $psArgs -WorkingDirectory $workDir
    $userId = (whoami).Trim()
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -MultipleInstances IgnoreNew `
        -StartWhenAvailable
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description '开机登录后自动连接无线 ADB（供编程智能体使用）' -Force -ErrorAction Stop | Out-Null
    $method = 'TaskScheduler'
    Write-Host "已通过 [任务计划程序] 注册当前用户登录自启（任务名: $TaskName，无运行时限，不会 3 天后被系统杀掉）。" -ForegroundColor Green
} catch {
    # Fallback: Startup folder .lnk shortcut (works without any special privileges)
    $startup = [Environment]::GetFolderPath('Startup')
    $lnkPath = Join-Path $startup 'WirelessAdbAutoConnect.lnk'
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($lnkPath)
    $sc.TargetPath = 'powershell.exe'
    $sc.Arguments = $psArgs
    $sc.WorkingDirectory = $workDir
    $sc.WindowStyle = 7
    $sc.Description = 'Wireless ADB AutoConnect Agent'
    $sc.Save()
    $method = 'StartupFolder'
    Write-Host "任务计划注册受限，已改用 [启动文件夹] 自启快捷方式（对当前用户同样开机登录自启）。" -ForegroundColor Green
    Write-Host "自启快捷方式位置: $lnkPath"
}

# Start agent immediately in background (runs in current Bypass policy scope)
& (Join-Path $PSScriptRoot 'start-agent.ps1')
