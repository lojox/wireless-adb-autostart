param(
    [string]$Serial = '',
    [int]$Port = 5555,
    [switch]$SkipProbe,
    [switch]$SkipAutostart
)

$ErrorActionPreference = 'Stop'

$RootDir = $PSScriptRoot
$ModuleDir = Join-Path $RootDir 'module'
$DistZip = Join-Path $RootDir 'dist\wireless_adb_autostart.zip'
$ProbeScript = Join-Path $RootDir 'deploy\probe-phone.sh'
$PcAgentDir = Join-Path $RootDir 'pc-agent'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Step([string]$msg) {
    Write-Host "`n========== $msg ==========" -ForegroundColor Cyan
}
function Write-Ok([string]$msg) {
    Write-Host "[OK] $msg" -ForegroundColor Green
}
function Write-Warn([string]$msg) {
    Write-Host "[!] $msg" -ForegroundColor Yellow
}
function Write-Err([string]$msg) {
    Write-Host "[X] $msg" -ForegroundColor Red
}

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
    } finally {
        $p.Dispose()
    }
}

$script:Adb = ''

function Invoke-AdbArgs {
    param([string[]]$AdbArgs, [int]$TimeoutSec = 30)
    # Quote args that have whitespace and no double quotes (inner single quotes preserved for remote shell)
    $quoted = foreach ($a in $AdbArgs) {
        $s = [string]$a
        if ($s -match '\s' -and $s -notmatch '"') {
            '"' + $s + '"'
        } else {
            $s
        }
    }
    $argLine = $quoted -join ' '
    return (Invoke-ExeProcess -FilePath $script:Adb -ArgumentsString $argLine -TimeoutSec $TimeoutSec)
}

function Get-AdbDevicesList {
    $r = Invoke-AdbArgs -AdbArgs @('devices') -TimeoutSec 15
    $res = New-Object System.Collections.Generic.List[object]
    foreach ($line in ($r.StdOut -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('List of devices') -or $t.StartsWith('*')) { continue }
        $parts = $t -split '\s+'
        if ($parts.Count -ge 2) {
            $res.Add([pscustomobject]@{ Serial = $parts[0]; State = $parts[1] })
        }
    }
    return $res
}

function Invoke-SuShell {
    # Base64 transport eliminates all nested quote/CRLF escaping issues.
    param([string]$DeviceSerial, [string]$ScriptText, [int]$TimeoutSec = 30)
    $clean = $ScriptText -replace "`r`n", "`n" -replace "`r", "`n"
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($clean))
    $inner = "echo $b64 | base64 -d | sh"
    $remote = "su -c '$inner'"
    return (Invoke-AdbArgs -AdbArgs @('-s', $DeviceSerial, 'shell', $remote) -TimeoutSec $TimeoutSec)
}

function ConvertTo-Base64FilePush {
    param([string]$DeviceSerial, [string]$LocalPath, [string]$RemotePath)
    $bytes = [System.IO.File]::ReadAllBytes($LocalPath)
    # Upload in chunks to avoid exceeding Windows command-line length limits on larger files
    $chunkSize = 12000
    $first = $true
    for ($off = 0; $off -lt $bytes.Length; $off += $chunkSize) {
        $len = [Math]::Min($chunkSize, $bytes.Length - $off)
        $chunk = New-Object byte[] $len
        [Array]::Copy($bytes, $off, $chunk, 0, $len)
        $b64 = [Convert]::ToBase64String($chunk)
        $op = '>'; if (-not $first) { $op = '>>' }
        $inner = "echo $b64 | base64 -d $op $RemotePath"
        $remote = "su -c '$inner'"
        $r = Invoke-AdbArgs -AdbArgs @('-s', $DeviceSerial, 'shell', $remote) -TimeoutSec 30
        if ($r.ExitCode -ne 0) {
            throw "推送文件到 $RemotePath 失败（偏移 $off）: $($r.StdErr) $($r.StdOut)"
        }
        $first = $false
    }
}

function Get-PhoneWlanIp {
    param([string]$DeviceSerial)
    $r = Invoke-AdbArgs -AdbArgs @('-s', $DeviceSerial, 'shell', 'ip -4 addr show') -TimeoutSec 15
    $m = [regex]::Match($r.StdOut, 'wlan\d+[^\r\n]*\r?\n\s*inet\s+(\d+\.\d+\.\d+\.\d+)')
    if ($m.Success) { return $m.Groups[1].Value }
    $m2 = [regex]::Match($r.StdOut, '\binet\s+(192\.168\.\d+\.\d+|10\.\d+\.\d+\.\d+|172\.(1[6-9]|2\d|3[01])\.\d+\.\d+)')
    if ($m2.Success) { return $m2.Groups[1].Value }
    return ''
}

function Find-WorkingSerial {
    param([string[]]$Candidates)
    $devices = @(Get-AdbDevicesList)
    foreach ($c in $Candidates) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        # Try connect if it's an IP:port candidate
        if ($c -match ':\d+$') {
            [void](Invoke-AdbArgs -AdbArgs @('connect', $c) -TimeoutSec 8)
        }
        Start-Sleep -Milliseconds 500
        $devices = @(Get-AdbDevicesList)
        $match = $devices | Where-Object { $_.Serial -eq $c -and $_.State -eq 'device' } | Select-Object -First 1
        if ($null -ne $match) {
            $chk = Invoke-AdbArgs -AdbArgs @('-s', $c, 'shell', 'echo', 'alive') -TimeoutSec 8
            if ($chk.StdOut -match 'alive') { return $c }
        }
    }
    return $null
}

# ---------------- Step 1: adb.exe and public key ----------------
Write-Step "第 1 步：检查电脑端 adb 工具与密钥"

$adbCmd = Get-Command adb.exe -ErrorAction SilentlyContinue
if (-not $adbCmd) { $adbCmd = Get-Command adb -ErrorAction SilentlyContinue }
if ($adbCmd -and $adbCmd.Source -like '*.exe') { $script:Adb = $adbCmd.Source }

if (-not $script:Adb) {
    $cands = @()
    if ($env:ANDROID_HOME) { $cands += (Join-Path $env:ANDROID_HOME 'platform-tools\adb.exe') }
    if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe') }
    $cands += (Join-Path $PcAgentDir 'platform-tools\adb.exe')
    foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { $script:Adb = (Resolve-Path $c).Path; break } }
}

if (-not $script:Adb) {
    Write-Warn "电脑上未找到 adb.exe，准备下载 Google 官方 platform-tools（约 15MB）到 pc-agent\platform-tools 下。"
    $ans = Read-Host "是否现在自动下载？(Y/n)"
    if ($ans -and $ans.Trim().ToLower() -ne 'y') {
        throw "已取消。请自行安装 platform-tools 后把 adb.exe 加入 PATH，再重新运行本脚本。"
    }
    $dlZip = Join-Path ([IO.Path]::GetTempPath()) 'platform-tools-latest-windows.zip'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri 'https://dl.google.com/android/repository/platform-tools-latest-windows.zip' -OutFile $dlZip -UseBasicParsing
    Expand-Archive -LiteralPath $dlZip -DestinationPath $PcAgentDir -Force
    Remove-Item -LiteralPath $dlZip -Force -ErrorAction SilentlyContinue
    $script:Adb = (Resolve-Path (Join-Path $PcAgentDir 'platform-tools\adb.exe')).Path
}

$verR = Invoke-AdbArgs -AdbArgs @('version') -TimeoutSec 15
Write-Host ("adb 路径: " + $script:Adb)
Write-Host ($verR.StdOut.Trim())
[void](Invoke-AdbArgs -AdbArgs @('start-server') -TimeoutSec 15)

$keyDir = Join-Path $env:USERPROFILE '.android'
$keyPubPath = Join-Path $keyDir 'adbkey.pub'
$keyPrivPath = Join-Path $keyDir 'adbkey'
if (-not (Test-Path -LiteralPath $keyPubPath)) {
    New-Item -ItemType Directory -Path $keyDir -Force | Out-Null
    Write-Host "本机还没有 adbkey.pub，正在自动生成电脑 ADB 密钥对..."
    [void](Invoke-AdbArgs -AdbArgs @('keygen', $keyPrivPath) -TimeoutSec 20)
}
if (-not (Test-Path -LiteralPath $keyPubPath)) {
    throw "未能生成电脑 ADB 公钥: $keyPubPath"
}
Write-Ok "电脑 ADB 公钥已就绪: $keyPubPath"

# ---------------- Step 2: connect to phone via current wireless debugging ----------------
Write-Step "第 2 步：连接手机当前的无线 ADB（部署全程无需 USB）"

$targetSerial = $Serial
if (-not $targetSerial) {
    $devs = @(Get-AdbDevicesList | Where-Object { $_.State -eq 'device' })
    $tcpDevs = @($devs | Where-Object { $_.Serial -match ':\d+$' -and $_.Serial -notlike 'emulator-*' })
    if ($tcpDevs.Count -eq 1) {
        $targetSerial = $tcpDevs[0].Serial
        Write-Host "自动选中当前已连接设备: $targetSerial"
    } elseif ($devs.Count -eq 1) {
        $targetSerial = $devs[0].Serial
        Write-Host "自动选中当前已连接设备: $targetSerial"
    }
}

while (-not $targetSerial) {
    Write-Host ""
    Write-Host "请先在手机上打开：设置 -> 开发者选项 -> 无线调试（最后一次手动开，装完以后就不用开了）" -ForegroundColor Yellow
    Write-Host "如果电脑从未通过无线调试连过这台手机，需要先在“无线调试 -> 使用配对码配对设备”里做一次性配对。"
    $pairAns = Read-Host "是否需要先执行 adb pair 配对？(y/N)"
    if ($pairAns -and $pairAns.Trim().ToLower() -eq 'y') {
        $pairEp = Read-Host "请输入配对页面显示的 IP:配对端口（例如 192.168.1.5:42000）"
        $code = Read-Host "请输入 6 位 WLAN 配对码"
        $pr = Invoke-AdbArgs -AdbArgs @('pair', $pairEp, $code) -TimeoutSec 30
        Write-Host $pr.StdOut $pr.StdErr
    }
    $ep = Read-Host "请输入无线调试首页的 IP:端口（形如 192.168.x.x:端口号）"
    if ([string]::IsNullOrWhiteSpace($ep)) { continue }
    [void](Invoke-AdbArgs -AdbArgs @('connect', $ep.Trim()) -TimeoutSec 15)
    Start-Sleep -Seconds 1
    $devsAfter = @(Get-AdbDevicesList)
    $m = $devsAfter | Where-Object { $_.Serial -eq $ep.Trim() } | Select-Object -First 1
    if ($m -and $m.State -eq 'device') {
        $targetSerial = $ep.Trim()
    } elseif ($m -and $m.State -eq 'unauthorized') {
        Write-Warn "设备处于 unauthorized 状态，请在手机弹窗点允许后重试。"
    } else {
        Write-Warn "未能连上 $ep，请检查电脑和手机是否在同一局域网/热点下。"
    }
}

$workSerial = Find-WorkingSerial -Candidates @($targetSerial)
if (-not $workSerial) { throw "无法与设备 $targetSerial 建立有效 ADB 会话。" }
$targetSerial = $workSerial
Write-Ok "ADB 会话正常: $targetSerial"

$phoneIp = ''
if ($targetSerial -match '^([\d.]+):\d+$') { $phoneIp = $Matches[1] }
if (-not $phoneIp) { $phoneIp = Get-PhoneWlanIp -DeviceSerial $targetSerial }
Write-Host "手机当前 Wi-Fi IPv4: $(if ($phoneIp) { $phoneIp } else { '(暂未识别，稍后自动获取)' })"

# ---------------- Step 3: root permission non-interactive check ----------------
Write-Step "第 3 步：检查 root（su）免交互权限"

$rootOk = $false
for ($attempt = 1; $attempt -le 3; $attempt++) {
    $idR = Invoke-AdbArgs -AdbArgs @('-s', $targetSerial, 'shell', "su -c 'id'") -TimeoutSec 15
    if ($idR.StdOut -match 'uid=0') {
        $rootOk = $true
        Write-Ok "Root 权限免交互验证通过: $($idR.StdOut.Trim())"
        break
    }
    Write-Warn "su 未直接返回 uid=0。请在手机上打开 [SukiSU / 杂鱼面具] -> [超级用户] -> 找到 [Shell] (com.android.shell, UID 2000)，设置为【允许】（不要设为“每次询问”）。"
    if ($idR.StdOut.Trim() -or $idR.StdErr.Trim()) {
        Write-Host "su 返回信息: $($idR.StdOut.Trim()) $($idR.StdErr.Trim())"
    }
    if ($attempt -lt 3) {
        Read-Host "设置好后按回车重试（若手机弹出了 Root 授权框，请先点允许并勾选记住）"
        $targetSerial = Find-WorkingSerial -Candidates @($targetSerial)
        if (-not $targetSerial) {
            $targetSerial = $Serial
            if (-not $targetSerial) { $targetSerial = Read-Host "请输入当前可用的 IP:端口" }
            $targetSerial = Find-WorkingSerial -Candidates @($targetSerial)
            if (-not $targetSerial) { throw "ADB 连接丢失，请重新运行部署脚本。" }
        }
    }
}
if (-not $rootOk) {
    throw "未能获取 Shell 的永久 Root 授权。请在杂鱼面具里给 Shell (UID 2000) 设为永久允许后再运行本脚本。"
}

# Ensure shell su uses global mount namespace by default not required for our scripts; verify /data/adb writable.
$extCheck = Invoke-SuShell -DeviceSerial $targetSerial -ScriptText 'ls -d /data/adb >/dev/null 2>&1 && echo DATA_ADB_OK'
if ($extCheck.StdOut -notmatch 'DATA_ADB_OK') {
    throw "Root 可执行，但无法访问 /data/adb 目录。"
}

# ---------------- Step 4: real-device probe ----------------
$propMode = 'runtime'
if (-not $SkipProbe) {
    Write-Step "第 4 步：运行实机探针（实测固定端口 $Port 在当前 ROM 上的拉起与抗回写表现）"
    Write-Host "探针期间会重启一次 adbd，当前这条无线调试连接可能会短暂掉线，属于正常现象，脚本会自动处理。" -ForegroundColor Yellow

    $probeB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(([IO.File]::ReadAllText($ProbeScript, [Text.Encoding]::UTF8) -replace "`r`n", "`n")))

    # Clean old result and write probe script first (no adbd restart yet)
    $prep = Invoke-SuShell -DeviceSerial $targetSerial -ScriptText @"
rm -f /data/local/tmp/wadb_probe_result.txt
echo $probeB64 | base64 -d > /data/local/tmp/wadb_probe.sh
chmod 0755 /data/local/tmp/wadb_probe.sh
echo PREP_DONE
"@ -TimeoutSec 20
    if ($prep.StdOut -notmatch 'PREP_DONE') {
        Write-Warn "探针脚本预置异常，跳过探针，采用默认 runtime 模式安装。"
        $SkipProbe = $true
    } else {
        # Launch probe detached on phone (all fds redirected so local adb shell returns immediately)
        $innerDet = "sh /data/local/tmp/wadb_probe.sh $Port /data/local/tmp/wadb_probe_result.txt >/data/local/tmp/wadb_probe_stdout.log 2>&1 </dev/null &"
        $remoteDet = "su -c '$innerDet'"
        [void](Invoke-AdbArgs -AdbArgs @('-s', $targetSerial, 'shell', $remoteDet) -TimeoutSec 8)

        $probeDone = $false
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $probeContent = ''
        while ($sw.Elapsed.TotalSeconds -lt 100) {
            Start-Sleep -Seconds 5
            Write-Host ("  ...探针运行中 ({0:N0}s)" -f $sw.Elapsed.TotalSeconds)

            # Try original serial first, then fixed port 5555 if probe already opened it
            $cands = @($targetSerial)
            if ($phoneIp) { $cands += ("{0}:{1}" -f $phoneIp, $Port) }
            $active = Find-WorkingSerial -Candidates $cands
            if ($active) {
                $targetSerial = $active
                $catR = Invoke-SuShell -DeviceSerial $active -ScriptText 'cat /data/local/tmp/wadb_probe_result.txt 2>/dev/null' -TimeoutSec 12
                $txt = $catR.StdOut -replace "`r", ""
                if ($txt -match 'probe_ok=[01]') {
                    $probeContent = $txt
                    $probeDone = $true
                    break
                }
            } else {
                Write-Warn "  （adbd 重启导致 ADB 暂时断开，正在自动尝试重连...）"
            }
        }

        if ($probeDone) {
            Write-Host "---------------- 探针结果 ----------------"
            Write-Host $probeContent
            Write-Host "------------------------------------------"
            $mMode = [regex]::Match($probeContent, '(?m)^prop_mode=(.+)$')
            $mOk = [regex]::Match($probeContent, '(?m)^probe_ok=1')
            if ($mMode.Success) { $propMode = $mMode.Groups[1].Value.Trim() }
            if ($mOk.Success) {
                Write-Ok "实机探针通过！推荐属性模式 PROP_MODE=$propMode"
            } else {
                Write-Warn "实机探针未能自动开启 TCP 监听！仍会继续安装模块（带守护循环），但可能需要你之后调整配置。"
            }
        } else {
            Write-Warn "探针等待超时未拿到结果文件（可能网络限制未通），使用默认 PROP_MODE=runtime 继续安装。"
            $propMode = 'runtime'
        }

        # Clean temp probe scripts (keep result log on phone tmp harmless; clean anyway)
        $cleanupSerial = Find-WorkingSerial -Candidates @($targetSerial, $(if ($phoneIp) { "${phoneIp}:$Port" } else { '' }))
        if ($cleanupSerial) {
            $targetSerial = $cleanupSerial
            [void](Invoke-SuShell -DeviceSerial $targetSerial -ScriptText 'rm -f /data/local/tmp/wadb_probe.sh /data/local/tmp/wadb_probe_result.txt /data/local/tmp/wadb_probe_stdout.log' -TimeoutSec 15)
        }
    }
} else {
    Write-Step "已跳过实机探针 (SkipProbe)，使用默认 PROP_MODE=$propMode"
}

# Re-establish working transport after probe
Write-Step "第 5 步：安装前重新确认手机连接"
if (-not $phoneIp) { $phoneIp = Get-PhoneWlanIp -DeviceSerial $targetSerial }
$reCandidates = @($targetSerial)
if ($phoneIp) { $reCandidates = @("${phoneIp}:$Port") + $reCandidates }

$readySerial = $null
for ($i = 0; $i -lt 15 -and -not $readySerial; $i++) {
    $readySerial = Find-WorkingSerial -Candidates $reCandidates
    if (-not $readySerial) { Start-Sleep -Seconds 3 }
}
if (-not $readySerial) {
    throw "探针后未能恢复 ADB 连接。请查看手机当前 IP 和无线调试端口，手动执行 adb connect 后加 -Serial <IP:端口> 重新运行本脚本（可加 -SkipProbe）。"
}
$targetSerial = $readySerial
if (-not $phoneIp) { $phoneIp = Get-PhoneWlanIp -DeviceSerial $targetSerial }
if ($phoneIp -eq '') {
    throw "未能获取手机当前 Wi-Fi IPv4 地址。请确认手机已连上 Wi-Fi（例如你电脑开的热点）。"
}
Write-Ok "当前可用部署通道: $targetSerial | 手机 Wi-Fi IP: $phoneIp"

# ---------------- Step 6: push config, pubkey, zip and install module ----------------
Write-Step "第 6 步：推送配置与电脑公钥并刷入模块"

$configLines = @(
    'ENABLED=1',
    "PORT=$Port",
    "IFACE_REGEX='^wlan[0-9]+\$'",
    "SCOPE_MODE='any_wifi'",
    "SSID_WHITELIST=''",
    "ALLOW_CIDR=''",
    "PROP_MODE=$propMode",
    'CHECK_INTERVAL=10',
    'BOOT_SETTLE_SEC=15',
    'AUTO_RESTORE_KEYS=1',
    'CLOSE_ON_WIFI_OFF=1',
    "EXTRA_SETPROP=''",
    'LOG_MAX_BYTES=524288'
)
# Set regex line cleanly without dollar interpolation issues:
$configLines[2] = 'IFACE_REGEX=' + [char]39 + '^wlan[0-9]+$' + [char]39
$configText = ($configLines -join "`n") + "`n"

$tmpCfg = Join-Path ([IO.Path]::GetTempPath()) 'wadb_initial_config.conf'
[IO.File]::WriteAllText($tmpCfg, $configText, $Utf8NoBom)
ConvertTo-Base64FilePush -DeviceSerial $targetSerial -LocalPath $tmpCfg -RemotePath '/data/local/tmp/wadb_config.conf'
Remove-Item -LiteralPath $tmpCfg -Force -ErrorAction SilentlyContinue

ConvertTo-Base64FilePush -DeviceSerial $targetSerial -LocalPath $keyPubPath -RemotePath '/data/local/tmp/wadb_adbkey.pub'

# Rebuild clean module zip to include latest module sources
Write-Host "正在本地打包最新模块 ZIP..."
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $RootDir 'build-module.ps1') -ModuleDir $ModuleDir -OutZip $DistZip | Out-Null
if (-not (Test-Path -LiteralPath $DistZip)) { throw "模块打包失败: $DistZip" }

Invoke-AdbArgs -AdbArgs @('-s', $targetSerial, 'push', $DistZip, '/data/local/tmp/wireless_adb_autostart.zip') -TimeoutSec 60 | Out-Null

$installScript = @'
export PATH=/system/bin:/system/xbin:/sbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH
mkdir -p /data/adb/wireless-adb/state /data/adb/wireless-adb/run
chmod 0700 /data/adb/wireless-adb
cp -f /data/local/tmp/wadb_adbkey.pub /data/adb/wireless-adb/adbkey.pub
cp -f /data/local/tmp/wadb_config.conf /data/adb/wireless-adb/config.conf
chmod 0600 /data/adb/wireless-adb/adbkey.pub /data/adb/wireless-adb/config.conf
chown root:root /data/adb/wireless-adb/adbkey.pub /data/adb/wireless-adb/config.conf

ZIP=/data/local/tmp/wireless_adb_autostart.zip
OUT=""
if command -v ksud >/dev/null 2>&1; then
    echo "Using ksud module install..."
    OUT=$(ksud module install "$ZIP" 2>&1)
    echo "$OUT"
    if [ -f /data/adb/modules/wireless_adb_autostart/module.prop ] || [ -d /data/adb/modules_update/wireless_adb_autostart ]; then
        echo "INSTALL_OK"
        exit 0
    fi
fi

if command -v magisk >/dev/null 2>&1; then
    echo "Using magisk --install-module..."
    OUT=$(magisk --install-module "$ZIP" 2>&1)
    echo "$OUT"
    if [ -f /data/adb/modules/wireless_adb_autostart/module.prop ] || [ -d /data/adb/modules_update/wireless_adb_autostart ]; then
        echo "INSTALL_OK"
        exit 0
    fi
fi

echo "INSTALL_FAILED"
exit 1
'@

$instR = Invoke-SuShell -DeviceSerial $targetSerial -ScriptText $installScript -TimeoutSec 90
Write-Host $instR.StdOut

if ($instR.StdOut -notmatch 'INSTALL_OK') {
    # KSU installs staged to /data/adb/modules_update when module already exists or framework prefers staged mode; treat non-error exit with staged dir as ok
    $chk = Invoke-SuShell -DeviceSerial $targetSerial -ScriptText 'if [ -f /data/adb/modules/wireless_adb_autostart/module.prop ] || [ -f /data/adb/modules_update/wireless_adb_autostart/module.prop ]; then echo MODULE_PRESENT; else echo MODULE_MISSING; fi' -TimeoutSec 20
    if ($chk.StdOut -match 'MODULE_PRESENT' -and $instR.StdOut -notmatch 'Error installing|INSTALL_FAILED') {
        Write-Warn "模块目录已就位，但安装器返回非预期输出，建议留意下方日志。"
    } else {
        Write-Err "自动刷入模块未确认成功。你可以手动把模块 ZIP 放进杂鱼面具里刷入："
        Write-Err "模块 ZIP 路径: $DistZip"
        Write-Host "请把它传到手机（例如用当前 ADB push 到 /sdcard/Download），然后在杂鱼面具 -> 模块 -> 从本地安装 中选择它。"
        throw "自动安装失败，请按上方手动方式刷入后再运行 pc-agent\install-autostart.bat 完成电脑端配置。"
    }
}
Write-Ok "模块安装命令已执行完成（目录已校验存在）。"

# Copy module_update fallback check: if staged in modules_update, also activate current daemon from module files for immediate test
$activateScript = @'
export PATH=/system/bin:/system/xbin:/sbin:/data/adb/ksu/bin:$PATH
ACT=""
if [ -f /data/adb/modules/wireless_adb_autostart/action.sh ]; then
    ACT=/data/adb/modules/wireless_adb_autostart/action.sh
elif [ -f /data/adb/modules_update/wireless_adb_autostart/action.sh ]; then
    ACT=/data/adb/modules_update/wireless_adb_autostart/action.sh
    chmod 0755 /data/adb/modules_update/wireless_adb_autostart/*.sh /data/adb/modules_update/wireless_adb_autostart/lib/*.sh 2>/dev/null
fi
if [ -n "$ACT" ]; then
    sh "$ACT" restart 2>&1 | head -n 25
    echo "HOTSTART_DONE"
else
    echo "ACTION_NOT_FOUND"
fi
'@
$actR = Invoke-SuShell -DeviceSerial $targetSerial -ScriptText $activateScript -TimeoutSec 40
Write-Host $actR.StdOut

if ($actR.StdOut -match 'ACTION_NOT_FOUND') {
    Write-Warn "模块被放置到了 modules_update（重启后生效）。你可以先重启手机，或稍后手动安装一次触发热更新。"
}

# Clean staging zip on phone tmp
[void](Invoke-SuShell -DeviceSerial $targetSerial -ScriptText 'rm -f /data/local/tmp/wadb_config.conf /data/local/tmp/wadb_adbkey.pub /data/local/tmp/wireless_adb_autostart.zip' -TimeoutSec 15)

# ---------------- Step 7: end-to-end verify on fixed port ----------------
Write-Step "第 7 步：验证固定端口 ${Port} 是否可被电脑直连（状态必须为 device）"

$fixedSerial = "${phoneIp}:$Port"
$fixedOk = $false
for ($i = 1; $i -le 15; $i++) {
    [void](Invoke-AdbArgs -AdbArgs @('connect', $fixedSerial) -TimeoutSec 8)
    Start-Sleep -Seconds 2
    $devs = @(Get-AdbDevicesList)
    $m = $devs | Where-Object { $_.Serial -eq $fixedSerial -and $_.State -eq 'device' } | Select-Object -First 1
    if ($m) {
        $echoR = Invoke-AdbArgs -AdbArgs @('-s', $fixedSerial, 'shell', 'echo', 'wadb_fixed_ok') -TimeoutSec 8
        if ($echoR.StdOut -match 'wadb_fixed_ok') {
            $fixedOk = $true
            break
        }
    }
    Write-Host "  等待固定端口上线... ($i/15)"
}

# ---------------- Step 8: configure & start Windows PC agent ----------------
Write-Step "第 8 步：配置 Windows 电脑端自动连接守护"

$pcCfgPath = Join-Path $PcAgentDir 'config.json'
$pcCfg = Get-Content -LiteralPath $pcCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$pcCfg.port = $Port
$pcCfg.adbPath = $script:Adb
[IO.File]::WriteAllText($pcCfgPath, ($pcCfg | ConvertTo-Json -Depth 5), $Utf8NoBom)
Write-Ok "已更新 pc-agent\config.json（port=$Port, adbPath=$($script:Adb)）"

if (-not $SkipAutostart) {
    & (Join-Path $PcAgentDir 'install-autostart.ps1')
} else {
    & (Join-Path $PcAgentDir 'start-agent.ps1')
}

if ($fixedOk) {
    Write-Ok "固定端口验证通过！$fixedSerial 当前已处于 device 状态。"

    # Remove duplicate old random-port TCP connection from adb server list (avoid 'more than one device')
    if ($targetSerial -match ':\d+$' -and $targetSerial -ne $fixedSerial) {
        Write-Host "清理电脑端旧的随机端口连接条目 ($targetSerial)，让 adb devices 只保留固定端口设备..."
        [void](Invoke-AdbArgs -AdbArgs @('disconnect', $targetSerial) -TimeoutSec 8)
    }

    Write-Host "`n===============================================================" -ForegroundColor Green
    Write-Host " 全部部署完成！" -ForegroundColor Green
    Write-Host "===============================================================" -ForegroundColor Green
    Write-Host "1. 现在起你可以直接对 WorkBuddy / DeepSeek 说“用 adb 看我手机”，它敲 adb 就能连上。"
    Write-Host "2. 以后重启手机，不用再开无线调试，也不用插 USB："
    Write-Host "   - 手机连上任意 Wi-Fi（含你电脑开的热点）就会自动监听 $Port 端口；"
    Write-Host "   - 电脑端后台守护会自动发现手机并保持 adb 连接。"
    Write-Host "3. 建议立刻重启一次手机做最终验收（电脑端守护已开机自启并在后台运行）。"
    Write-Host "4. 如果电脑用的是移动热点：建议在 Windows 设置 -> 移动热点 中把节电开关关掉（双保险）。"
    Write-Host "5. 如果 AI 要在手机上跑 su 命令，确认杂鱼面具里 Shell (UID 2000) 已设为永久允许 Root。"
    Write-Host "6. 日常查看状态：双击 pc-agent\status-agent.bat；应急开关：根目录 手机应急开关.bat。"
} else {
    Write-Warn "固定端口 $Port 暂未通过端到端连接验证，但模块与电脑端守护均已安装并启动。"
    Write-Warn "模块守护会继续在后台尝试拉起；请重启手机一次后再运行 pc-agent\status-agent.bat 查看状态。"
    Write-Host "查看手机端日志: 通过当前 adb 执行  su -c 'cat /data/adb/wireless-adb/wireless-adb.log'"
}
