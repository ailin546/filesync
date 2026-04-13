#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# install-mac.sh — 一键安装 Syncthing 并配置为 Tailscale-only
# 用法: ./install-mac.sh [tailscale_ip]
#   tailscale_ip: 本机的 Tailscale IP（可选，自动检测）
# ============================================================

[[ "$(uname)" != "Darwin" ]] && { echo "此脚本仅支持 macOS，Linux 请使用 install-linux.sh"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_DIR="$HOME/Library/Application Support/Syncthing"
SYNCTHING_PORT=22000
API_PORT=8384

# ---- 颜色输出 ----
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# ---- 前置检查 ----
check_prerequisites() {
    # 检查 Homebrew
    if ! command -v brew &>/dev/null; then
        error "Homebrew 未安装。请先安装: https://brew.sh"
        exit 1
    fi

    # 检查 Tailscale
    if ! command -v tailscale &>/dev/null; then
        error "Tailscale 未安装。请先安装: https://tailscale.com/download"
        exit 1
    fi

    # 检查 Tailscale 是否在线
    if ! tailscale status &>/dev/null; then
        error "Tailscale 未连接。请先运行 Tailscale 并登录。"
        exit 1
    fi
}

# ---- 获取本机 Tailscale IP ----
get_tailscale_ip() {
    local ip="${1:-}"
    if [[ -z "$ip" ]]; then
        ip=$(tailscale ip -4 2>/dev/null || true)
    fi
    if [[ -z "$ip" ]]; then
        error "无法获取 Tailscale IP。请手动指定: ./install-mac.sh <tailscale_ip>"
        exit 1
    fi
    echo "$ip"
}

# ---- 安装 Syncthing ----
install_syncthing() {
    if command -v syncthing &>/dev/null; then
        local version
        version=$(syncthing --version 2>/dev/null | head -1)
        info "Syncthing 已安装: $version"
    else
        info "通过 Homebrew 安装 Syncthing..."
        brew install syncthing
        info "Syncthing 安装完成"
    fi
}

# ---- 首次启动生成默认配置 ----
generate_default_config() {
    if [[ -f "$CONFIG_DIR/config.xml" ]]; then
        info "配置文件已存在: $CONFIG_DIR/config.xml"
        return 0
    fi

    info "首次启动 Syncthing 生成默认配置..."
    syncthing generate --home="$CONFIG_DIR"
    info "默认配置已生成"
}

# ---- 配置 Syncthing 为 Tailscale-only ----
configure_tailscale_only() {
    local ts_ip="$1"
    local config_file="$CONFIG_DIR/config.xml"

    if [[ ! -f "$config_file" ]]; then
        error "配置文件不存在: $config_file"
        exit 1
    fi

    info "配置 Syncthing 只监听 Tailscale 网络 ($ts_ip)..."

    # 备份原配置
    cp "$config_file" "${config_file}.bak.$(date +%Y%m%d%H%M%S)"

    # 用 sed 修改监听地址：只监听 Tailscale IP
    # 替换 listenAddress（默认是 default）
    sed -i '' "s|<listenAddress>default</listenAddress>|<listenAddress>tcp://${ts_ip}:${SYNCTHING_PORT}</listenAddress>|g" "$config_file"

    # 如果已经有自定义地址，替换为 Tailscale IP
    sed -i '' "s|<listenAddress>tcp://0\.0\.0\.0:[0-9]*</listenAddress>|<listenAddress>tcp://${ts_ip}:${SYNCTHING_PORT}</listenAddress>|g" "$config_file"

    # GUI 监听 Tailscale IP（仅 Tailscale 网络内可访问，用于配对）
    sed -i '' "s|<address>0\.0\.0\.0:${API_PORT}</address>|<address>${ts_ip}:${API_PORT}</address>|g" "$config_file"
    sed -i '' "s|<address>127\.0\.0\.1:${API_PORT}</address>|<address>${ts_ip}:${API_PORT}</address>|g" "$config_file"

    # 禁用全局发现和中继（走 Tailscale 不需要）
    sed -i '' 's|<globalAnnounceEnabled>true</globalAnnounceEnabled>|<globalAnnounceEnabled>false</globalAnnounceEnabled>|g' "$config_file"
    sed -i '' 's|<relaysEnabled>true</relaysEnabled>|<relaysEnabled>false</relaysEnabled>|g' "$config_file"

    # 保留本地发现（同一局域网加速）
    sed -i '' 's|<localAnnounceEnabled>false</localAnnounceEnabled>|<localAnnounceEnabled>true</localAnnounceEnabled>|g' "$config_file"

    info "配置完成。Syncthing 将只监听 ${ts_ip}:${SYNCTHING_PORT}"
}

# ---- 配置 launchd 开机自启 ----
setup_launchd() {
    local plist_dir="$HOME/Library/LaunchAgents"
    local plist_file="$plist_dir/com.syncthing.syncthing.plist"

    # 检查 Homebrew 是否已经配置了 service
    if brew services list 2>/dev/null | grep -q "syncthing.*started"; then
        info "Syncthing 已通过 brew services 启动"
        return 0
    fi

    # 先停止可能已运行的实例（避免配置被覆盖）
    brew services stop syncthing 2>/dev/null || true
    sleep 1

    info "配置 Syncthing 开机自启 (brew services)..."
    brew services start syncthing

    # 验证
    sleep 2
    if brew services list 2>/dev/null | grep -q "syncthing.*started"; then
        info "Syncthing 服务已启动"
    else
        warn "Syncthing 服务可能未正确启动，请检查: brew services list"
    fi
}

# ---- 获取设备信息 ----
print_device_info() {
    local ts_ip="$1"

    info "等待 Syncthing API 就绪..."
    local retries=10
    local api_key
    api_key=$(grep -o '<apikey>[^<]*</apikey>' "$CONFIG_DIR/config.xml" | sed 's|<[^>]*>||g')

    while [[ $retries -gt 0 ]]; do
        if curl -s -o /dev/null -w "%{http_code}" \
            -H "X-API-Key: $api_key" \
            "http://${ts_ip}:${API_PORT}/rest/system/status" | grep -q "200"; then
            break
        fi
        retries=$((retries - 1))
        sleep 2
    done

    if [[ $retries -eq 0 ]]; then
        warn "Syncthing API 尚未就绪，设备 ID 可稍后通过 syncthing -device-id 获取"
        return 0
    fi

    local device_id
    device_id=$(curl -s -H "X-API-Key: $api_key" \
        "http://${ts_ip}:${API_PORT}/rest/system/status" | \
        python3 -c "import sys,json; print(json.load(sys.stdin)['myID'])" 2>/dev/null || \
        syncthing -device-id 2>/dev/null || echo "未知")

    echo ""
    echo "=========================================="
    echo -e "${GREEN}安装完成！${NC}"
    echo "=========================================="
    echo "  Tailscale IP:  $ts_ip"
    echo "  Device ID:     $device_id"
    echo "  API Key:       ${api_key:0:8}... (完整值见配置文件)"
    echo "  Web UI:        http://${ts_ip}:${API_PORT}"
    echo "  配置文件:      $CONFIG_DIR/config.xml"
    echo ""
    echo "下一步: 在另一台设备上运行配对脚本:"
    echo "  ./pair.sh $ts_ip"
    echo "=========================================="
}

# ---- 主流程 ----
main() {
    echo ""
    info "===== Syncthing 安装脚本 (Tailscale-only) ====="
    echo ""

    check_prerequisites

    local ts_ip
    ts_ip=$(get_tailscale_ip "${1:-}")
    info "本机 Tailscale IP: $ts_ip"

    install_syncthing
    generate_default_config
    configure_tailscale_only "$ts_ip"
    setup_launchd
    print_device_info "$ts_ip"
}

main "$@"
