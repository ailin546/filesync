# ============================================================
# install-win.ps1 — 一键安装 Syncthing 并配置为 Tailscale-only
# 用法: .\install-win.ps1 [-TailscaleIP <ip>]
# ============================================================

param(
    [string]$TailscaleIP = ""
)

$ErrorActionPreference = "Stop"

$SyncthingVersion = "v2.0.16"
$SyncthingPort = 22000
$ApiPort = 8384
$InstallDir = "$env:LOCALAPPDATA\Syncthing"
$ConfigDir = "$env:LOCALAPPDATA\Syncthing\config"
$BinaryPath = "$InstallDir\syncthing.exe"
$ServiceName = "Syncthing"

# ---- 颜色输出 ----
function Write-Info  { Write-Host "[INFO] $args" -ForegroundColor Green }
function Write-Warn  { Write-Host "[WARN] $args" -ForegroundColor Yellow }
function Write-Err   { Write-Host "[ERROR] $args" -ForegroundColor Red }

# ---- 检查管理员权限 ----
function Test-Admin {
    $currentUser = [Security.Principal.WindowsPrincipal]([Security.Principal.WindowsIdentity]::GetCurrent())
    return $currentUser.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---- 前置检查 ----
function Test-Prerequisites {
    # 检查 Tailscale
    $tailscale = Get-Command tailscale -ErrorAction SilentlyContinue
    if (-not $tailscale) {
        Write-Err "Tailscale 未安装。请先安装: https://tailscale.com/download"
        exit 1
    }

    # 检查 Tailscale 在线
    try {
        $status = & tailscale status 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Err "Tailscale 未连接。请先启动 Tailscale 并登录。"
            exit 1
        }
    } catch {
        Write-Err "无法检查 Tailscale 状态: $_"
        exit 1
    }
}

# ---- 获取 Tailscale IP ----
function Get-TailscaleIP {
    if ($TailscaleIP) {
        return $TailscaleIP
    }

    try {
        $ip = & tailscale ip -4 2>$null
        if ($ip) {
            return $ip.Trim()
        }
    } catch {}

    Write-Err "无法获取 Tailscale IP。请手动指定: .\install-win.ps1 -TailscaleIP <ip>"
    exit 1
}

# ---- 下载安装 Syncthing ----
function Install-Syncthing {
    if (Test-Path $BinaryPath) {
        $version = & $BinaryPath --version 2>$null | Select-Object -First 1
        Write-Info "Syncthing 已安装: $version"
        return
    }

    Write-Info "下载 Syncthing $SyncthingVersion..."

    if (-not (Test-Path $InstallDir)) {
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    }

    $arch = if ([Environment]::Is64BitOperatingSystem) { "amd64" } else { "386" }
    $zipName = "syncthing-windows-${arch}-${SyncthingVersion}"
    $downloadUrl = "https://github.com/syncthing/syncthing/releases/download/${SyncthingVersion}/${zipName}.zip"
    $zipPath = "$env:TEMP\syncthing.zip"
    $extractPath = "$env:TEMP\syncthing-extract"

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $downloadUrl -OutFile $zipPath -UseBasicParsing
    } catch {
        Write-Err "下载失败: $_"
        Write-Err "URL: $downloadUrl"
        exit 1
    }

    # 解压
    if (Test-Path $extractPath) { Remove-Item $extractPath -Recurse -Force }
    Expand-Archive -Path $zipPath -DestinationPath $extractPath -Force

    # 复制二进制
    $extractedDir = Get-ChildItem $extractPath -Directory | Select-Object -First 1
    Copy-Item "$($extractedDir.FullName)\syncthing.exe" $BinaryPath -Force

    # 清理
    Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
    Remove-Item $extractPath -Recurse -Force -ErrorAction SilentlyContinue

    Write-Info "Syncthing 安装到: $BinaryPath"
}

# ---- 生成默认配置 ----
function Initialize-Config {
    if (Test-Path "$ConfigDir\config.xml") {
        Write-Info "配置文件已存在: $ConfigDir\config.xml"
        return
    }

    Write-Info "生成默认配置..."
    if (-not (Test-Path $ConfigDir)) {
        New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
    }
    & $BinaryPath generate --config="$ConfigDir"
    Write-Info "默认配置已生成"
}

# ---- 配置 Tailscale-only ----
function Set-TailscaleOnly {
    param([string]$IP)

    $configFile = "$ConfigDir\config.xml"
    if (-not (Test-Path $configFile)) {
        Write-Err "配置文件不存在: $configFile"
        exit 1
    }

    Write-Info "配置 Syncthing 只监听 Tailscale ($IP)..."

    # 备份
    $backupName = "config.xml.bak.$(Get-Date -Format 'yyyyMMddHHmmss')"
    Copy-Item $configFile "$ConfigDir\$backupName"

    $content = Get-Content $configFile -Raw

    # 替换监听地址
    $content = $content -replace '<listenAddress>default</listenAddress>', "<listenAddress>tcp://${IP}:${SyncthingPort}</listenAddress>"
    $content = $content -replace '<listenAddress>tcp://0\.0\.0\.0:\d+</listenAddress>', "<listenAddress>tcp://${IP}:${SyncthingPort}</listenAddress>"

    # GUI 监听 Tailscale IP（仅 Tailscale 网络内可访问，用于配对）
    $content = $content -replace '<address>0\.0\.0\.0:\d+</address>', "<address>${IP}:${ApiPort}</address>"
    $content = $content -replace '<address>127\.0\.0\.1:\d+</address>', "<address>${IP}:${ApiPort}</address>"

    # 禁用全局发现和中继
    $content = $content -replace '<globalAnnounceEnabled>true</globalAnnounceEnabled>', '<globalAnnounceEnabled>false</globalAnnounceEnabled>'
    $content = $content -replace '<relaysEnabled>true</relaysEnabled>', '<relaysEnabled>false</relaysEnabled>'

    # 保留本地发现
    $content = $content -replace '<localAnnounceEnabled>false</localAnnounceEnabled>', '<localAnnounceEnabled>true</localAnnounceEnabled>'

    Set-Content $configFile $content -Encoding UTF8

    Write-Info "配置完成。Syncthing 将只监听 ${IP}:${SyncthingPort}"
}

# ---- 注册 Windows 任务计划（开机自启） ----
function Register-StartupTask {
    # 检查是否已有任务
    $existingTask = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    if ($existingTask) {
        Write-Info "开机自启任务已存在"
        # 确保任务正在运行
        if ($existingTask.State -ne "Running") {
            Start-ScheduledTask -TaskName $ServiceName
        }
        return
    }

    Write-Info "配置开机自启 (Task Scheduler)..."

    $action = New-ScheduledTaskAction `
        -Execute $BinaryPath `
        -Argument "serve --no-browser --config=`"$ConfigDir`""

    $trigger = New-ScheduledTaskTrigger -AtLogOn
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit (New-TimeSpan -Days 365)

    Register-ScheduledTask `
        -TaskName $ServiceName `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description "Syncthing file synchronization (Tailscale-only)" | Out-Null

    # 立即启动
    Start-ScheduledTask -TaskName $ServiceName

    Write-Info "开机自启已配置并启动"
}

# ---- 启动 Syncthing（非管理员模式） ----
function Start-SyncthingProcess {
    $running = Get-Process syncthing -ErrorAction SilentlyContinue
    if ($running) {
        Write-Info "Syncthing 已在运行 (PID: $($running.Id))"
        return
    }

    Write-Info "启动 Syncthing..."
    Start-Process -FilePath $BinaryPath `
        -ArgumentList "serve", "--no-browser", "--config=`"$ConfigDir`"" `
        -WindowStyle Hidden

    Start-Sleep -Seconds 2
    $running = Get-Process syncthing -ErrorAction SilentlyContinue
    if ($running) {
        Write-Info "Syncthing 已启动 (PID: $($running.Id))"
    } else {
        Write-Warn "Syncthing 可能未正确启动"
    }
}

# ---- 输出设备信息 ----
function Show-DeviceInfo {
    param([string]$IP)

    Write-Info "等待 Syncthing API 就绪..."

    $configFile = "$ConfigDir\config.xml"
    $configContent = Get-Content $configFile -Raw
    $apiKey = if ($configContent -match '<apikey>([^<]+)</apikey>') { $Matches[1] } else { "未知" }

    $retries = 10
    $deviceId = "未知"

    while ($retries -gt 0) {
        try {
            $headers = @{ "X-API-Key" = $apiKey }
            $response = Invoke-RestMethod -Uri "http://${IP}:${ApiPort}/rest/system/status" `
                -Headers $headers -TimeoutSec 5
            $deviceId = $response.myID
            break
        } catch {
            $retries--
            Start-Sleep -Seconds 2
        }
    }

    Write-Host ""
    Write-Host "==========================================" -ForegroundColor Cyan
    Write-Host "  安装完成！" -ForegroundColor Green
    Write-Host "==========================================" -ForegroundColor Cyan
    Write-Host "  Tailscale IP:  $IP"
    Write-Host "  Device ID:     $deviceId"
    Write-Host "  API Key:       $($apiKey.Substring(0,8))... (full key in config file)"
    Write-Host "  Web UI:        http://${IP}:${ApiPort}"
    Write-Host "  配置文件:      $ConfigDir\config.xml"
    Write-Host ""
    Write-Host "  下一步: 在另一台设备上运行配对脚本:"
    Write-Host "    ./pair.sh $IP" -ForegroundColor Yellow
    Write-Host "==========================================" -ForegroundColor Cyan
}

# ---- 主流程 ----
function Main {
    Write-Host ""
    Write-Info "===== Syncthing 安装脚本 (Tailscale-only) ====="
    Write-Host ""

    Test-Prerequisites

    $ip = Get-TailscaleIP
    Write-Info "本机 Tailscale IP: $ip"

    Install-Syncthing
    Initialize-Config
    Set-TailscaleOnly -IP $ip

    # 管理员模式用任务计划，否则直接启动进程
    if (Test-Admin) {
        Register-StartupTask
    } else {
        Write-Warn "非管理员模式，Syncthing 将以进程方式启动（非开机自启）"
        Write-Warn "如需开机自启，请以管理员身份重新运行此脚本"
        Start-SyncthingProcess
    }

    Show-DeviceInfo -IP $ip
}

Main
