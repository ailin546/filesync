#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# pair.sh — 一条命令完成两台设备的 Syncthing 配对
# 用法: ./pair.sh <对方Tailscale-IP> [同步文件夹路径]
#
# 前提：两台设备都已运行 install-mac.sh 或 install-win.ps1
# 本脚本会：
#   1. 从本机获取 Device ID 和 API Key
#   2. 从对方设备获取 Device ID（通过 Syncthing REST API）
#   3. 在双方互相添加对方设备
#   4. 创建共享文件夹
# ============================================================

[[ "$(uname)" != "Darwin" && "$(uname)" != "Linux" ]] && { echo "此脚本仅支持 macOS/Linux"; exit 1; }

SYNCTHING_PORT=22000
API_PORT=8384

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

usage() {
    echo "用法: $0 <对方Tailscale-IP> [同步文件夹路径]"
    echo ""
    echo "参数:"
    echo "  对方Tailscale-IP    对方设备的 Tailscale IP (如 100.x.x.x)"
    echo "  同步文件夹路径      本地要同步的文件夹 (默认: ~/Sync)"
    echo ""
    echo "示例:"
    echo "  $0 100.126.150.91"
    echo "  $0 100.126.150.91 ~/Documents/shared"
    exit 1
}

# ---- 跨平台 ping ----
ping_check() {
    local ip="$1"
    if [[ "$(uname)" == "Darwin" ]]; then
        ping -c 1 -t 3 "$ip" &>/dev/null
    else
        ping -c 1 -W 3 "$ip" &>/dev/null
    fi
}

# ---- 获取本机信息 ----
get_local_config() {
    local config_dir

    # macOS
    if [[ -f "$HOME/Library/Application Support/Syncthing/config.xml" ]]; then
        config_dir="$HOME/Library/Application Support/Syncthing"
    # Linux
    elif [[ -f "$HOME/.config/syncthing/config.xml" ]]; then
        config_dir="$HOME/.config/syncthing"
    else
        error "找不到 Syncthing 配置文件。请先运行 install-mac.sh"
        exit 1
    fi

    LOCAL_CONFIG_DIR="$config_dir"
    LOCAL_API_KEY=$(python3 -c "
import xml.etree.ElementTree as ET
tree = ET.parse('$config_dir/config.xml')
print(tree.find('.//apikey').text)
")

    if [[ -z "$LOCAL_API_KEY" ]]; then
        error "无法从配置文件获取 API Key"
        exit 1
    fi

    # 获取本机 Syncthing GUI 监听地址
    LOCAL_GUI_ADDR=$(python3 -c "
import xml.etree.ElementTree as ET
tree = ET.parse('$config_dir/config.xml')
addr = tree.find('.//gui/address')
print(addr.text if addr is not None else '127.0.0.1:$API_PORT')
")
}

# ---- API 调用封装 ----
api_call() {
    local method="$1"
    local host_port="$2"
    local path="$3"
    local api_key="$4"
    local data="${5:-}"

    local url="http://${host_port}${path}"
    local args=(-s -f -H "X-API-Key: $api_key")

    if [[ "$method" == "POST" || "$method" == "PUT" || "$method" == "PATCH" ]]; then
        args+=(-X "$method" -H "Content-Type: application/json")
        if [[ -n "$data" ]]; then
            args+=(-d "$data")
        fi
    fi

    curl "${args[@]}" "$url" 2>/dev/null
}

# ---- 安全的 JSON 处理（使用环境变量，避免注入） ----

get_device_id() {
    local host_port="$1"
    local api_key="$2"

    local status
    status=$(api_call GET "$host_port" "/rest/system/status" "$api_key")
    echo "$status" | python3 -c "import sys,json; print(json.load(sys.stdin)['myID'])"
}

device_exists() {
    local host_port="$1"
    local api_key="$2"
    local device_id="$3"

    local config
    config=$(api_call GET "$host_port" "/rest/config" "$api_key")
    DEVICE_ID="$device_id" python3 -c "
import sys, json, os
config = json.load(sys.stdin)
target = os.environ['DEVICE_ID']
ids = [d['deviceID'] for d in config.get('devices', [])]
print('true' if target in ids else 'false')
" <<< "$config"
}

add_device() {
    local host_port="$1"
    local api_key="$2"
    local device_id="$3"
    local device_name="$4"
    local address="$5"

    local payload
    payload=$(DEVICE_ID="$device_id" DEVICE_NAME="$device_name" DEVICE_ADDR="$address" \
        SPORT="$SYNCTHING_PORT" python3 -c "
import json, os
print(json.dumps({
    'deviceID': os.environ['DEVICE_ID'],
    'name': os.environ['DEVICE_NAME'],
    'addresses': ['tcp://' + os.environ['DEVICE_ADDR'] + ':' + os.environ['SPORT']],
    'autoAcceptFolders': True,
    'compression': 'metadata'
}))
")

    api_call POST "$host_port" "/rest/config/devices" "$api_key" "$payload"
}

share_folder() {
    local host_port="$1"
    local api_key="$2"
    local folder_id="$3"
    local folder_path="$4"
    local device_id="$5"

    local existing
    existing=$(api_call GET "$host_port" "/rest/config/folders" "$api_key")

    local folder_exists
    folder_exists=$(FOLDER_ID="$folder_id" python3 -c "
import sys, json, os
folders = json.load(sys.stdin)
print('true' if any(f['id'] == os.environ['FOLDER_ID'] for f in folders) else 'false')
" <<< "$existing")

    if [[ "$folder_exists" == "true" ]]; then
        info "文件夹 '$folder_id' 已存在于 $host_port，添加设备共享..."

        local folder_config
        folder_config=$(FOLDER_ID="$folder_id" DEVICE_ID="$device_id" python3 -c "
import sys, json, os
folders = json.load(sys.stdin)
fid = os.environ['FOLDER_ID']
did = os.environ['DEVICE_ID']
for f in folders:
    if f['id'] == fid:
        device_ids = [d['deviceID'] for d in f.get('devices', [])]
        if did not in device_ids:
            f['devices'].append({'deviceID': did})
        print(json.dumps(f))
        break
" <<< "$existing")
        if [[ -n "$folder_config" ]]; then
            api_call PATCH "$host_port" "/rest/config/folders/$folder_id" "$api_key" "$folder_config"
        fi
    else
        info "在 $host_port 上创建共享文件夹 '$folder_id'..."

        local payload
        payload=$(FOLDER_ID="$folder_id" FOLDER_PATH="$folder_path" DEVICE_ID="$device_id" python3 -c "
import json, os
print(json.dumps({
    'id': os.environ['FOLDER_ID'],
    'label': 'Sync',
    'path': os.environ['FOLDER_PATH'],
    'type': 'sendreceive',
    'devices': [{'deviceID': os.environ['DEVICE_ID']}],
    'fsWatcherEnabled': True,
    'fsWatcherDelayS': 1,
    'versioning': {
        'type': 'simple',
        'params': {'keep': '5'}
    }
}))
")
        api_call POST "$host_port" "/rest/config/folders" "$api_key" "$payload"
    fi
}

# ---- 主流程 ----
main() {
    if [[ $# -lt 1 ]]; then
        usage
    fi

    local remote_ip="$1"
    local sync_path="${2:-$HOME/Sync}"
    local folder_id="default-sync"

    echo ""
    info "===== Syncthing 设备配对 ====="
    echo ""

    # 获取本机配置
    get_local_config
    info "本机 API Key: ${LOCAL_API_KEY:0:8}..."

    # 获取本机 Tailscale IP
    local local_ip
    local_ip=$(tailscale ip -4 2>/dev/null | head -1 || true)
    if [[ -z "$local_ip" ]]; then
        error "无法获取本机 Tailscale IP"
        exit 1
    fi
    info "本机 Tailscale IP: $local_ip"

    # 检查远程设备是否可达
    info "检查远程设备 ($remote_ip) 是否可达..."
    if ! ping_check "$remote_ip"; then
        error "无法 ping 通 $remote_ip。请确认:"
        error "  1. 对方设备已启动"
        error "  2. Tailscale 已连接"
        error "  3. IP 地址正确"
        exit 1
    fi
    info "网络连通 ✓"

    # 获取远程 API Key
    echo ""
    echo -e "${CYAN}需要对方设备的 Syncthing API Key。${NC}"
    echo -e "${CYAN}可以在对方设备上运行以下命令获取:${NC}"
    echo ""
    echo "  Mac/Linux:"
    echo '    grep -o "<apikey>[^<]*</apikey>" ~/Library/Application\ Support/Syncthing/config.xml | sed "s|<[^>]*>||g"'
    echo ""
    echo "  Windows (PowerShell):"
    echo '    (Select-Xml -Path "$env:LOCALAPPDATA\Syncthing\config\config.xml" -XPath "//apikey").Node.InnerText'
    echo ""

    read -rp "请输入对方设备的 API Key: " REMOTE_API_KEY

    if [[ -z "$REMOTE_API_KEY" ]]; then
        error "API Key 不能为空"
        exit 1
    fi

    # 测试远程 API（远程 GUI 监听在 Tailscale IP 上）
    local remote_host_port="${remote_ip}:${API_PORT}"
    info "验证远程 API 连接 ($remote_host_port)..."
    if ! api_call GET "$remote_host_port" "/rest/system/status" "$REMOTE_API_KEY" &>/dev/null; then
        error "无法连接远程 Syncthing API ($remote_host_port)。请确认:"
        error "  1. 对方 Syncthing 已启动"
        error "  2. API Key 正确"
        error "  3. 对方已通过 install 脚本安装（GUI 监听在 Tailscale IP 上）"
        exit 1
    fi
    info "远程 API 连接成功 ✓"

    # 获取双方 Device ID
    info "获取设备 ID..."
    local local_device_id remote_device_id
    local_device_id=$(get_device_id "$LOCAL_GUI_ADDR" "$LOCAL_API_KEY")
    remote_device_id=$(get_device_id "$remote_host_port" "$REMOTE_API_KEY")

    info "本机 Device ID: ${local_device_id:0:12}..."
    info "远程 Device ID: ${remote_device_id:0:12}..."

    # 获取设备名称
    local local_name remote_name
    local_name=$(hostname -s 2>/dev/null || hostname)
    remote_name=$(api_call GET "$remote_host_port" "/rest/system/status" "$REMOTE_API_KEY" | \
        python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('tilde','remote'))" 2>/dev/null || echo "remote")

    # 互相添加设备
    info "在本机添加远程设备..."
    if [[ "$(device_exists "$LOCAL_GUI_ADDR" "$LOCAL_API_KEY" "$remote_device_id")" == "true" ]]; then
        info "远程设备已在本机列表中"
    else
        add_device "$LOCAL_GUI_ADDR" "$LOCAL_API_KEY" "$remote_device_id" "$remote_name" "$remote_ip"
        info "已添加远程设备 ✓"
    fi

    info "在远程设备添加本机..."
    if [[ "$(device_exists "$remote_host_port" "$REMOTE_API_KEY" "$local_device_id")" == "true" ]]; then
        info "本机已在远程设备列表中"
    else
        add_device "$remote_host_port" "$REMOTE_API_KEY" "$local_device_id" "$local_name" "$local_ip"
        info "已在远程添加本机 ✓"
    fi

    # 创建同步文件夹
    if [[ ! -d "$sync_path" ]]; then
        info "创建同步文件夹: $sync_path"
        mkdir -p "$sync_path"
    fi

    info "配置共享文件夹..."
    share_folder "$LOCAL_GUI_ADDR" "$LOCAL_API_KEY" "$folder_id" "$sync_path" "$remote_device_id"
    info "本机文件夹配置完成 ✓"

    info "远程设备已开启 autoAcceptFolders，文件夹将自动出现"

    echo ""
    echo "=========================================="
    echo -e "${GREEN}配对完成!${NC}"
    echo "=========================================="
    echo "  本机:      $local_name ($local_ip)"
    echo "  远程:      $remote_name ($remote_ip)"
    echo "  同步文件夹: $sync_path"
    echo "  文件夹 ID:  $folder_id"
    echo ""
    echo "  测试方法:"
    echo "    1. 在 $sync_path 中创建一个文件"
    echo "    2. 几秒后在对方设备上检查是否出现"
    echo ""
    echo "  查看同步状态: ./status.sh"
    echo "=========================================="
}

main "$@"
