param(
    [switch]$Once,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json')
)

$ErrorActionPreference = 'Continue'

# Ensure .NET assemblies and UTF-8 settings
Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:BaseDir = $PSScriptRoot
$script:LogDir = Join-Path $script:BaseDir 'logs'
$script:StatePath = Join-Path $script:BaseDir 'state.json'
$script:LogFile = Join-Path $script:LogDir 'agent.log'
$script:MutexName = "Local\WirelessAdbAutoConnectAgent_$env:USERNAME"

if (-not (Test-Path -LiteralPath $script:LogDir)) {
    New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
}

function Get-DefaultConfig {
    return [pscustomobject]@{
        adbPath                     = ''
        port                        = 5555
        pollIntervalSec             = 3
        devicePollWhenOkSec         = 8
        probeTimeoutMs              = 400
        hotspotSubnetPrefix         = '192.168.137.'
        hotspotGatewayIp            = '192.168.137.1'
        scanFullHotspotSubnet       = $true
        ensureHotspotOn             = $true
        hotspotRestartCooldownSec   = 60
        cleanOfflineDevices         = $true
        disconnectOtherHealthyTcp   = $false
        logMaxBytes                 = 524288
    }
}

function Read-AgentConfig {
    $cfg = Get-DefaultConfig
    if (Test-Path -LiteralPath $ConfigPath) {
        try {
            $json = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($prop in $json.PSObject.Properties) {
                if ($cfg.PSObject.Properties.Name -contains $prop.Name) {
                    $cfg.$($prop.Name) = $prop.Value
                }
            }
        } catch {
            # Keep defaults / previous values; log later via caller if needed
        }
    }

    # Validate numeric ranges
    if (-not ($cfg.port -is [int]) -and -not ($cfg.port -is [long])) {
        try { $cfg.port = [int]$cfg.port } catch { $cfg.port = 5555 }
    }
    if ($cfg.port -lt 1024 -or $cfg.port -gt 65535) { $cfg.port = 5555 }
    if ([int]$cfg.pollIntervalSec -lt 1) { $cfg.pollIntervalSec = 3 }
    if ([int]$cfg.devicePollWhenOkSec -lt 2) { $cfg.devicePollWhenOkSec = 8 }
    if ([int]$cfg.hotspotRestartCooldownSec -lt 10) { $cfg.hotspotRestartCooldownSec = 60 }
    return $cfg
}

function Write-AgentLog {
    param([string]$Level, [string]$Message)
    $cfg = $script:CurrentConfig
    $maxBytes = 524288
    if ($null -ne $cfg -and $cfg.logMaxBytes) { $maxBytes = [int]$cfg.logMaxBytes }

    try {
        if (Test-Path -LiteralPath $script:LogFile) {
            $len = (Get-Item -LiteralPath $script:LogFile).Length
            if ($len -gt $maxBytes) {
                $old = $script:LogFile + '.old'
                if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $script:LogFile -Destination $old -Force -ErrorAction SilentlyContinue
            }
        }
        $line = "{0} [{1}] {2}`r`n" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
        [System.IO.File]::AppendAllText($script:LogFile, $line, $script:Utf8NoBom)
    } catch {
        # Never crash daemon because of logging
    }
}

$script:LastStateWrite = [DateTime]::MinValue
$script:LastStateCache = $null

function Save-AgentState {
    param(
        [string]$LastKnownIp = '',
        [bool]$Connected = $false,
        [string]$ConnectedSerial = '',
        [bool]$HotspotOn = $false,
        [string]$LastError = '',
        [bool]$Force = $false
    )
    if (-not $Force -and ((Get-Date) - $script:LastStateWrite).TotalSeconds -lt 3) {
        # Merge fields from previous cache
        if ($null -ne $script:LastStateCache) {
            if ($LastKnownIp -eq '' -and $script:LastStateCache.lastKnownIp) { $LastKnownIp = $script:LastStateCache.lastKnownIp }
            $Connected = $Connected -or $script:LastStateCache.connected
            if ($ConnectedSerial -eq '' -and $script:LastStateCache.connectedSerial) { $ConnectedSerial = $script:LastStateCache.connectedSerial }
        }
    }

    try {
        $prev = $null
        if (Test-Path -LiteralPath $script:StatePath) {
            $prev = Get-Content -LiteralPath $script:StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        }
        if ($LastKnownIp -eq '' -and $null -ne $prev -and $prev.lastKnownIp) { $LastKnownIp = [string]$prev.lastKnownIp }
        $lastOk = ''
        if ($Connected) { $lastOk = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
        elseif ($null -ne $prev -and $prev.lastSuccessTime) { $lastOk = [string]$prev.lastSuccessTime }

        $obj = [pscustomobject]@{
            pid              = $PID
            lastKnownIp      = $LastKnownIp
            connected        = $Connected
            connectedSerial  = $ConnectedSerial
            lastSuccessTime  = $lastOk
            hotspotOn        = $HotspotOn
            lastError        = $LastError
            updatedAt        = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        }
        $tmp = $script:StatePath + '.tmp'
        [System.IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Depth 3), $script:Utf8NoBom)
        Move-Item -LiteralPath $tmp -Destination $script:StatePath -Force
        $script:LastStateWrite = Get-Date
        $script:LastStateCache = $obj
    } catch {
        # Ignore state file write failures
    }
}

function Resolve-AdbPath {
    param([string]$Configured)
    if ($Configured -and (Test-Path -LiteralPath $Configured)) { return (Resolve-Path -LiteralPath $Configured).Path }

    $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($cmd -and (Test-Path -LiteralPath $cmd.Source)) { return $cmd.Source }
    $cmd2 = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd2 -and $cmd2.Source -and (Test-Path -LiteralPath $cmd2.Source) -and ($cmd2.Source -like '*.exe')) { return $cmd2.Source }

    $candidates = @()
    if ($env:ANDROID_HOME) { $candidates += (Join-Path $env:ANDROID_HOME 'platform-tools\adb.exe') }
    if ($env:ANDROID_SDK_ROOT) { $candidates += (Join-Path $env:ANDROID_SDK_ROOT 'platform-tools\adb.exe') }
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe') }
    $candidates += (Join-Path $script:BaseDir 'platform-tools\adb.exe')

    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    return $null
}

function Invoke-Adb {
    param([string]$AdbPath, [string[]]$AdbArgs, [int]$TimeoutMs = 8000)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AdbPath
    # Build quoted argument string safely
    $argStr = ($AdbArgs | ForEach-Object {
        $s = [string]$_
        if ($s -match '[\s"]') { '"' + ($s -replace '"', '\"') + '"' } else { $s }
    }) -join ' '
    $psi.Arguments = $argStr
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
        $finished = $p.WaitForExit($TimeoutMs)
        if (-not $finished) {
            try { $p.Kill() } catch {}
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'TIMEOUT' }
        }
        $stdout = $outTask.Result
        $stderr = $errTask.Result
        return [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = $stdout; StdErr = $stderr }
    } catch {
        return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = $_.Exception.Message }
    } finally {
        $p.Dispose()
    }
}

function Get-AdbDevices {
    param([string]$AdbPath)
    $r = Invoke-Adb -AdbPath $AdbPath -AdbArgs @('devices') -TimeoutMs 8000
    $list = New-Object System.Collections.Generic.List[object]
    if ($r.ExitCode -ne 0) { return $list }

    foreach ($line in ($r.StdOut -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('List of devices')) { continue }
        if ($t.StartsWith('*')) { continue }
        $parts = $t -split '\s+'
        if ($parts.Count -ge 2) {
            $list.Add([pscustomobject]@{ Serial = $parts[0]; State = $parts[1] })
        }
    }
    return $list
}

function Invoke-DeviceListCleanup {
    param([string]$AdbPath, $Devices, $Config)

    foreach ($d in $Devices) {
        $isTcpEndpoint = ($d.Serial -match ':\d+$')
        if (-not $isTcpEndpoint) { continue }

        if ($d.State -like 'offline*' -and $Config.cleanOfflineDevices) {
            [void](Invoke-Adb -AdbPath $AdbPath -AdbArgs @('disconnect', $d.Serial) -TimeoutMs 5000)
            Write-AgentLog 'INFO' "已清理 offline 僵尸 TCP 条目: $($d.Serial)"
        }
    }
}

function Test-MultipleTcpOpen {
    # Probe many IPs concurrently using native async sockets in a single process (no Start-Job storm).
    param([string[]]$Ips, [int]$Port, [int]$TimeoutMs)

    $openSet = @{}
    if (-not $Ips -or $Ips.Count -eq 0) { return @() }

    $pending = @{}
    foreach ($ip in ($Ips | Select-Object -Unique)) {
        try {
            $c = New-Object System.Net.Sockets.TcpClient
            $iar = $c.BeginConnect($ip, $port, $null, $null)
            $pending[$ip] = [pscustomobject]@{ Client = $c; AR = $iar }
        } catch {
            # Ignore invalid IP or immediate refusal
        }
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($pending.Count -gt 0 -and $sw.ElapsedMilliseconds -lt $TimeoutMs) {
        foreach ($k in @($pending.Keys)) {
            $item = $pending[$k]
            if ($item.AR.IsCompleted) {
                try {
                    $item.Client.EndConnect($item.AR)
                    $openSet[$k] = $true
                } catch {
                }
                $item.Client.Close()
                $pending.Remove($k)
            }
        }
        if ($pending.Count -gt 0) { Start-Sleep -Milliseconds 20 }
    }
    foreach ($k in @($pending.Keys)) {
        try { $pending[$k].Client.Close() } catch {}
        $pending.Remove($k)
    }

    $result = New-Object System.Collections.Generic.List[string]
    foreach ($ip in $Ips) {
        if ($openSet.ContainsKey($ip) -and -not ($result -contains $ip)) {
            $result.Add($ip)
        }
    }
    return $result
}

function Get-HotspotInterfaceIndexList {
    param($Config)
    $idxList = New-Object System.Collections.Generic.List[int]
    try {
        $addrs = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue
        foreach ($a in $addrs) {
            if ($a.IPAddress -eq $Config.hotspotGatewayIp -or $a.IPAddress.StartsWith([string]$Config.hotspotSubnetPrefix)) {
                if (-not $idxList.Contains([int]$a.InterfaceIndex)) {
                    $idxList.Add([int]$a.InterfaceIndex)
                }
            }
        }
    } catch {}
    return $idxList
}

function Get-NeighborCandidateIps {
    param($Config, [int[]]$IfaceIndices)
    $ips = New-Object System.Collections.Generic.List[string]
    $prefix = [string]$Config.hotspotSubnetPrefix
    $gw = [string]$Config.hotspotGatewayIp

    try {
        $neighbors = Get-NetNeighbor -AddressFamily IPv4 -ErrorAction SilentlyContinue
        foreach ($n in $neighbors) {
            if ($IfaceIndices -and ($IfaceIndices -notcontains [int]$n.InterfaceIndex)) { continue }
            $ip = [string]$n.IPAddress
            if (-not $ip.StartsWith($prefix)) { continue }
            if ($ip -eq $gw -or $ip.EndsWith('.255')) { continue }
            $st = [string]$n.State
            if ($st -eq 'Unreachable' -or $st -eq 'Incomplete') { continue }
            if (-not $ips.Contains($ip)) { $ips.Add($ip) }
        }
    } catch {
        # Fallback to arp -a
        $out = (& arp.exe -a 2>$null) -join "`n"
        foreach ($m in [regex]::Matches($out, '\b(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\b')) {
            $ip = $m.Groups[1].Value
            if ($ip.StartsWith($prefix) -and $ip -ne $gw -and -not $ip.EndsWith('.255')) {
                if (-not $ips.Contains($ip)) { $ips.Add($ip) }
            }
        }
    }
    return $ips
}

# WinRT helpers for Mobile Hotspot (Windows 10/11)
$script:WinRtReady = $false
$script:WinRtChecked = $false
$script:LastHotspotErrorLog = [DateTime]::MinValue
$script:LastHotspotAttempt = [DateTime]::MinValue
$script:LastHotspotStatus = ''

function Ensure-WinRtTypes {
    if ($script:WinRtChecked) { return $script:WinRtReady }
    $script:WinRtChecked = $true
    try {
        [void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType=WindowsRuntime]
        [void][Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType=WindowsRuntime]
        [void][Windows.Networking.NetworkOperators.TetheringOperationalState, Windows.Networking.NetworkOperators, ContentType=WindowsRuntime]
        $script:WinRtReady = $true
    } catch {
        $script:WinRtReady = $false
    }
    return $script:WinRtReady
}

function Wait-WinRtOperation {
    param($AsyncOp)
    # Support both IAsyncAction and IAsyncOperation<T> across Windows builds without hardcoding T.
    $asTaskMethods = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1
    }

    $opInterfaces = $AsyncOp.GetType().GetInterfaces()
    $iopGeneric = $opInterfaces | Where-Object {
        $_.IsGenericType -and $_.GetGenericTypeDefinition().FullName -eq 'Windows.Foundation.IAsyncOperation`1'
    } | Select-Object -First 1

    $task = $null
    if ($iopGeneric) {
        $resultType = $iopGeneric.GetGenericArguments()[0]
        $m = $asTaskMethods | Where-Object { $_.IsGenericMethod -and $_.GetGenericArguments().Count -eq 1 } | Select-Object -First 1
        $task = $m.MakeGenericMethod($resultType).Invoke($null, @($AsyncOp))
    } else {
        # IAsyncAction or non-generic IAsyncOperation
        $m = $asTaskMethods | Where-Object { -not $_.IsGenericMethod } | Select-Object -First 1
        $task = $m.Invoke($null, @($AsyncOp))
    }

    if ($null -ne $task) {
        $task.Wait(15000) | Out-Null
    }
}

function Get-MobileHotspotInfo {
    $info = [pscustomobject]@{ Supported = $false; IsOn = $false; State = 'Unknown'; Error = '' }
    if (-not (Ensure-WinRtTypes)) {
        $info.Error = 'WinRT Hotspot API 不可用'
        return $info
    }
    try {
        $profile = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
        if ($null -eq $profile) {
            $info.Error = '当前没有 Internet 连接配置文件'
            return $info
        }
        $mgr = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($profile)
        $state = [string]$mgr.TetheringOperationalState
        $info.Supported = $true
        $info.State = $state
        $info.IsOn = ($state -eq 'On')
    } catch {
        $info.Error = $_.Exception.Message
    }
    return $info
}

function Invoke-HotspotWatchdog {
    param($Config)
    if (-not $Config.ensureHotspotOn) { return $false }

    $info = Get-MobileHotspotInfo
    $script:LastHotspotStatus = $info.State

    if ($info.IsOn) {
        return $true
    }

    # Throttle error logging
    $now = Get-Date
    if (-not $info.Supported) {
        if (($now - $script:LastHotspotErrorLog).TotalMinutes -ge 10) {
            Write-AgentLog 'WARN' ("无法检测移动热点状态: {0}（不影响对已在线热点下的手机做 ADB 连接）" -f $info.Error)
            $script:LastHotspotErrorLog = $now
        }
        return $false
    }

    if ($info.State -eq 'InTransition') {
        return $false
    }

    if (($now - $script:LastHotspotAttempt).TotalSeconds -lt [double]$Config.hotspotRestartCooldownSec) {
        return $false
    }

    $script:LastHotspotAttempt = $now
    try {
        $profile = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
        $mgr = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($profile)
        Write-AgentLog 'INFO' ("检测到移动热点处于 [{0}]，正在尝试自动拉起移动热点..." -f $info.State)
        $op = $mgr.StartTetheringAsync()
        Wait-WinRtOperation $op
        Start-Sleep -Milliseconds 800

        $after = Get-MobileHotspotInfo
        $script:LastHotspotStatus = $after.State
        if ($after.IsOn) {
            Write-AgentLog 'INFO' "移动热点已成功拉起 (On)"
            return $true
        } else {
            Write-AgentLog 'WARN' ("移动热点拉起后状态仍为 {0}。提示：可尝试在 Windows 设置-移动热点 中关闭节电开关。" -f $after.State)
            return $false
        }
    } catch {
        # StartTetheringAsync may actually have turned hotspot on even if awaiting result threw.
        $check = Get-MobileHotspotInfo
        if ($check.IsOn) {
            Write-AgentLog 'INFO' "移动热点已处于开启状态"
            return $true
        }
        if (($now - $script:LastHotspotErrorLog).TotalMinutes -ge 2) {
            Write-AgentLog 'WARN' ("自动拉起移动热点失败: {0}" -f $_.Exception.Message)
            $script:LastHotspotErrorLog = $now
        }
        return $false
    }
}

function Connect-Phone {
    param([string]$AdbPath, $Config)

    $port = [int]$Config.port
    $devices = @(Get-AdbDevices -AdbPath $AdbPath)
    $script:LastUnauthorizedSeen = [bool](@($devices | Where-Object { $_.State -eq 'unauthorized' }).Count -gt 0)

    # 1. Clean stale offline TCP endpoints
    Invoke-DeviceListCleanup -AdbPath $AdbPath -Devices $devices -Config $Config
    if ($Config.cleanOfflineDevices) {
        $devices = @(Get-AdbDevices -AdbPath $AdbPath)
    }

    # Previous known IP
    $lastKnown = ''
    if (Test-Path -LiteralPath $script:StatePath) {
        try {
            $st = Get-Content -LiteralPath $script:StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($st.lastKnownIp) { $lastKnown = [string]$st.lastKnownIp }
        } catch {}
    }

    # Check if our expected port is already connected in device state (any IP with matching port or lastKnown IP)
    $already = @($devices | Where-Object { $_.State -eq 'device' -and $_.Serial -match ":$port$" })
    if ($already.Count -gt 0 -and -not $Config.disconnectOtherHealthyTcp) {
        $serial = $already[0].Serial
        $ip = $serial.Split(':')[0]
        # Verify transport responds
        $chk = Invoke-Adb -AdbPath $AdbPath -AdbArgs @('-s', $serial, 'shell', 'echo', 'wadb_ok') -TimeoutMs 5000
        if ($chk.ExitCode -eq 0 -and $chk.StdOut -match 'wadb_ok') {
            $script:LastHotspotStatus = $script:LastHotspotStatus
            $hsOn = ($script:LastHotspotStatus -eq 'On')
            Save-AgentState -LastKnownIp $ip -Connected $true -ConnectedSerial $serial -HotspotOn $hsOn -LastError ''
            return [pscustomobject]@{ Connected = $true; Ip = $ip; Serial = $serial }
        }
    }

    # Build candidate IP list (priority order)
    $candidateIps = New-Object System.Collections.Generic.List[string]
    if ($lastKnown -ne '') { $candidateIps.Add($lastKnown) }

    $ifaceIdx = @(Get-HotspotInterfaceIndexList -Config $Config)
    $neighbors = @(Get-NeighborCandidateIps -Config $Config -IfaceIndices $ifaceIdx)
    foreach ($n in $neighbors) { if (-not $candidateIps.Contains($n)) { $candidateIps.Add($n) } }

    $timeoutMs = [int]$Config.probeTimeoutMs
    if ($timeoutMs -lt 150) { $timeoutMs = 400 }

    # Fast parallel probe of priority candidates (lastKnown + ARP neighbors)
    $openPriority = @(Test-MultipleTcpOpen -Ips $candidateIps.ToArray() -Port $port -TimeoutMs $timeoutMs)

    $openAll = New-Object System.Collections.Generic.List[string]
    foreach ($ip in $openPriority) { $openAll.Add($ip) }

    # Full subnet fallback scan ONLY inside hotspot private subnet
    if ($openAll.Count -eq 0 -and $Config.scanFullHotspotSubnet) {
        $prefix = [string]$Config.hotspotSubnetPrefix
        $gw = [string]$Config.hotspotGatewayIp
        $scanList = New-Object System.Collections.Generic.List[string]
        for ($i = 2; $i -le 254; $i++) {
            $ip = $prefix + $i.ToString()
            if ($ip -ne $gw -and -not $candidateIps.Contains($ip)) { $scanList.Add($ip) }
        }
        # Also probe known candidates once more in case device just came up (separate batch already handled above)
        $foundScan = @(Test-MultipleTcpOpen -Ips $scanList.ToArray() -Port $port -TimeoutMs $timeoutMs)
        foreach ($ip in $foundScan) { $openAll.Add($ip) }
    }

    foreach ($ip in $openAll) {
        $serial = "${ip}:$port"

        # If explicitly configured, disconnect other healthy TCP connections for single-device determinism
        if ($Config.disconnectOtherHealthyTcp) {
            $cur = @(Get-AdbDevices -AdbPath $AdbPath)
            foreach ($d in $cur) {
                if ($d.Serial -ne $serial -and $d.State -eq 'device' -and $d.Serial -match ':\d+$') {
                    [void](Invoke-Adb -AdbPath $AdbPath -AdbArgs @('disconnect', $d.Serial) -TimeoutMs 5000)
                }
            }
        }

        $res = Invoke-Adb -AdbPath $AdbPath -AdbArgs @('connect', $serial) -TimeoutMs 8000
        Start-Sleep -Milliseconds 500

        # Verify via adb devices and a real lightweight shell echo
        for ($t = 0; $t -lt 4; $t++) {
            $devs = @(Get-AdbDevices -AdbPath $AdbPath)
            $me = $devs | Where-Object { $_.Serial -eq $serial } | Select-Object -First 1
            if ($null -ne $me -and $me.State -eq 'device') {
                $chk = Invoke-Adb -AdbPath $AdbPath -AdbArgs @('-s', $serial, 'shell', 'echo', 'wadb_ok') -TimeoutMs 5000
                if ($chk.ExitCode -eq 0 -and $chk.StdOut -match 'wadb_ok') {
                    Invoke-DeviceListCleanup -AdbPath $AdbPath -Devices $devs -Config $Config
                    $hsOn = ($script:LastHotspotStatus -eq 'On')
                    Save-AgentState -LastKnownIp $ip -Connected $true -ConnectedSerial $serial -HotspotOn $hsOn -LastError ''
                    Write-AgentLog 'INFO' ("已成功连接手机 ADB: {0} (adb connect 输出: {1})" -f $serial, ($res.StdOut.Trim()))
                    return [pscustomobject]@{ Connected = $true; Ip = $ip; Serial = $serial }
                }
            }
            if ($null -ne $me -and $me.State -eq 'unauthorized') {
                break
            }
            Start-Sleep -Milliseconds 600
        }

        # Diagnose unauthorized vs offline to give clear hints (without spamming)
        $devsNow = @(Get-AdbDevices -AdbPath $AdbPath)
        $meNow = $devsNow | Where-Object { $_.Serial -eq $serial } | Select-Object -First 1
        if ($null -ne $meNow -and $meNow.State -eq 'unauthorized') {
            $script:LastUnauthorizedSeen = $true
            Save-AgentState -LastKnownIp $ip -Connected $false -ConnectedSerial $serial -HotspotOn ($script:LastHotspotStatus -eq 'On') -LastError "unauthorized: 公钥未授权"
        } else {
            # Remove stale offline entry we just created so list stays clean for AI agents
            if ($meNow -and $meNow.State -like 'offline*') {
                [void](Invoke-Adb -AdbPath $AdbPath -AdbArgs @('disconnect', $serial) -TimeoutMs 5000)
            }
        }
    }

    $hsOnFinal = ($script:LastHotspotStatus -eq 'On')
    if ($script:LastUnauthorizedSeen) {
        Save-AgentState -LastKnownIp $lastKnown -Connected $false -ConnectedSerial '' -HotspotOn $hsOnFinal -LastError 'unauthorized' -Force:$false
    } else {
        Save-AgentState -LastKnownIp $lastKnown -Connected $false -ConnectedSerial '' -HotspotOn $hsOnFinal -LastError '未在热点网段发现已开放的 ADB 端口'
    }

    return [pscustomobject]@{ Connected = $false; Ip = ''; Serial = '' }
}

# ---------------- Main execution ----------------

$script:CurrentConfig = Read-AgentConfig

# Single-instance mutex (unless -Once and user explicitly runs status probe; still prevent concurrent writes)
$mutex = New-Object System.Threading.Mutex($false, $script:MutexName)
$hasMutex = $false
try {
    $hasMutex = $mutex.WaitOne(0, $false)
} catch {
    $hasMutex = $true
}
if (-not $hasMutex) {
    if ($Once) {
        Write-Host "电脑端守护进程正在后台运行中，正在读取当前连接状态..." -ForegroundColor Cyan
        # Delegate to normal flow only for read-only display? Run a single lightweight check via separate adb query without touching hotspot.
        $cfg = Read-AgentConfig
        $adb = Resolve-AdbPath -Configured $cfg.adbPath
        if ($adb) {
            $devs = @(Get-AdbDevices -AdbPath $adb)
            $online = @($devs | Where-Object { $_.State -eq 'device' })
            if ($online.Count -gt 0) {
                Write-Host ("当前已连接设备: " + (($online | ForEach-Object { $_.Serial }) -join ', ')) -ForegroundColor Green
                exit 0
            } else {
                Write-Host "守护进程运行中，但暂未检测到处于 device 状态的设备（手机可能正在重启或未连上热点）。" -ForegroundColor Yellow
                exit 1
            }
        }
    } else {
        Write-AgentLog 'WARN' "检测到已有守护实例在运行，本次重复启动自动退出。"
        exit 0
    }
}

try {
    $adbPath = Resolve-AdbPath -Configured $script:CurrentConfig.adbPath
    if (-not $adbPath) {
        $msg = "未找到 adb.exe！请安装 Android SDK Platform-Tools 或把 adb.exe 放到 pc-agent\platform-tools\ 目录下，或在 config.json 中配置 adbPath。"
        Write-AgentLog 'ERROR' $msg
        if ($Once) { Write-Host $msg -ForegroundColor Red }
        if (-not $Once) {
            # Keep daemon alive and retry every 30s in case user drops platform-tools later
            while ($true) {
                Start-Sleep -Seconds 30
                $adbPath = Resolve-AdbPath -Configured (Read-AgentConfig).adbPath
                if ($adbPath) { break }
            }
        } else {
            exit 2
        }
    }

    if ($Once) {
        [void](Invoke-Adb -AdbPath $adbPath -AdbArgs @('start-server') -TimeoutMs 10000)
        [void](Invoke-HotspotWatchdog -Config $script:CurrentConfig)
        $r = Connect-Phone -AdbPath $adbPath -Config $script:CurrentConfig
        if ($r.Connected) {
            Write-Host ("ADB 已就绪: " + $r.Serial) -ForegroundColor Green
            exit 0
        } else {
            Write-Host "本次未连接到手机 ADB，详情见 logs\agent.log" -ForegroundColor Yellow
            exit 1
        }
    }

    Write-AgentLog 'INFO' ("===== 无线 ADB 自动连接守护启动 (PID {0}) =====" -f $PID)
    Write-AgentLog 'INFO' ("使用 adb.exe: {0}" -f $adbPath)
    [void](Invoke-Adb -AdbPath $adbPath -AdbArgs @('start-server') -TimeoutMs 10000)

    $wasConnected = $false
    $lastFailLog = [DateTime]::MinValue
    $lastHotspotCheck = [DateTime]::MinValue
    $loopCount = 0

    while ($true) {
        try {
            $script:CurrentConfig = Read-AgentConfig
            $cfg = $script:CurrentConfig

            # Refresh adbPath periodically (in case config changed)
            if ($loopCount % 20 -eq 0) {
                $newAdb = Resolve-AdbPath -Configured $cfg.adbPath
                if ($newAdb) { $adbPath = $newAdb }
            }
            $loopCount++

            # Hotspot check every ~10 seconds
            if (((Get-Date) - $lastHotspotCheck).TotalSeconds -ge 10) {
                [void](Invoke-HotspotWatchdog -Config $cfg)
                $lastHotspotCheck = Get-Date
            }

            $r = Connect-Phone -AdbPath $adbPath -Config $cfg

            if ($r.Connected) {
                if (-not $wasConnected) {
                    # If unauthorized flag was set earlier, clear on success
                    $script:LastUnauthorizedSeen = $false
                }
                $wasConnected = $true
                $sleepSec = [int]$cfg.devicePollWhenOkSec
            } else {
                if ($script:LastUnauthorizedSeen) {
                    if (((Get-Date) - $lastFailLog).TotalSeconds -ge 60) {
                        Write-AgentLog 'WARN' ("发现端口开放但状态为 unauthorized（密钥未通过认证）！请确认部署脚本已把手机信任的 adbkey.pub 写入手机，或在 config 中检查 AUTO_RESTORE_KEYS。")
                        $lastFailLog = Get-Date
                    }
                } else {
                    if (((Get-Date) - $lastFailLog).TotalSeconds -ge 30) {
                        $hotspotMsg = if ($cfg.ensureHotspotOn) { "移动热点状态=$script:LastHotspotStatus" } else { "移动热点保活未启用" }
                        Write-AgentLog 'INFO' ("暂未发现可连接的手机 ADB（{0}，扫描网段 {1}x/24 端口 {2}）。持续后台等待中..." -f $hotspotMsg, $cfg.hotspotSubnetPrefix, $cfg.port)
                        $lastFailLog = Get-Date
                    }
                }
                $wasConnected = $false
                $sleepSec = [int]$cfg.pollIntervalSec
            }

            # Interruptible-style short sleep chunks (keeps daemon responsive to stop)
            $steps = [Math]::Max(1, [int]$sleepSec)
            for ($s = 0; $s -lt $steps; $s++) { Start-Sleep -Seconds 1 }
        } catch {
            Write-AgentLog 'ERROR' ("守护循环捕获异常（已自动恢复继续运行）: " + $_.Exception.Message)
            Start-Sleep -Seconds 5
        }
    }
} finally {
    if ($hasMutex) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    $mutex.Dispose()
}
