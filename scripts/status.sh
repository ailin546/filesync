#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# status.sh — 检查 Syncthing 同步状态
# ============================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# 获取 API Key 和 GUI 地址
get_config() {
    local config_file
    if [[ -f "$HOME/Library/Application Support/Syncthing/config.xml" ]]; then
        config_file="$HOME/Library/Application Support/Syncthing/config.xml"
    elif [[ -f "$HOME/.config/syncthing/config.xml" ]]; then
        config_file="$HOME/.config/syncthing/config.xml"
    else
        echo "找不到 Syncthing 配置文件" >&2
        exit 1
    fi

    API_KEY=$(python3 -c "
import xml.etree.ElementTree as ET
tree = ET.parse('$config_file')
print(tree.find('.//apikey').text)
")

    GUI_ADDR=$(python3 -c "
import xml.etree.ElementTree as ET
tree = ET.parse('$config_file')
addr = tree.find('.//gui/address')
print(addr.text if addr is not None else '127.0.0.1:8384')
")
}

api() {
    local path="$1"
    curl -s -H "X-API-Key: $API_KEY" "http://${GUI_ADDR}${path}"
}

main() {
    get_config

    echo -e "${CYAN}===== Syncthing 状态 =====${NC}"

    local status
    status=$(api "/rest/system/status" 2>/dev/null) || {
        echo -e "${RED}Syncthing 未运行或 API 不可达 (${GUI_ADDR})${NC}"
        exit 1
    }

    local my_id uptime
    my_id=$(echo "$status" | python3 -c "import sys,json; print(json.load(sys.stdin)['myID'][:12])")
    uptime=$(echo "$status" | python3 -c "import sys,json; print(json.load(sys.stdin).get('uptime',0))")
    echo "  Device ID:  ${my_id}..."
    echo "  Uptime:     $((uptime / 3600))h $((uptime % 3600 / 60))m"
    echo "  GUI:        http://${GUI_ADDR}"

    # 连接状态
    echo ""
    echo -e "${CYAN}===== 已连接设备 =====${NC}"

    local connections
    connections=$(api "/rest/system/connections")

    echo "$connections" | python3 -c "
import sys, json
data = json.load(sys.stdin)
conns = data.get('connections', {})
for device_id, info in conns.items():
    if info.get('connected', False):
        addr = info.get('address', 'unknown')
        in_bytes = info.get('inBytesTotal', 0)
        out_bytes = info.get('outBytesTotal', 0)
        print(f'  [OK] {device_id[:12]}... | {addr} | down:{in_bytes/1024/1024:.1f}MB up:{out_bytes/1024/1024:.1f}MB')
    else:
        print(f'  [--] {device_id[:12]}... | disconnected')
if not conns:
    print('  (no configured devices)')
"

    # 文件夹状态
    echo ""
    echo -e "${CYAN}===== 同步文件夹 =====${NC}"

    local folders
    folders=$(api "/rest/config/folders")

    local folder_ids
    folder_ids=$(echo "$folders" | python3 -c "
import sys, json
for f in json.load(sys.stdin):
    print(f['id'])
")

    while IFS= read -r fid; do
        [[ -z "$fid" ]] && continue

        local label path
        label=$(echo "$folders" | python3 -c "
import sys, json
for f in json.load(sys.stdin):
    if f['id'] == '$fid':
        print(f.get('label', f['id']))
        break
")
        path=$(echo "$folders" | python3 -c "
import sys, json
for f in json.load(sys.stdin):
    if f['id'] == '$fid':
        print(f.get('path', '?'))
        break
")
        echo "  [$fid] $label"
        echo "    Path: $path"

        local db_status
        db_status=$(api "/rest/db/status?folder=$fid" 2>/dev/null) || continue

        echo "$db_status" | python3 -c "
import sys, json
s = json.load(sys.stdin)
state = s.get('state', 'unknown')
need_files = s.get('needFiles', 0)
need_bytes = s.get('needBytes', 0)
global_files = s.get('globalFiles', 0)
global_bytes = s.get('globalBytes', 0)

state_map = {'idle': 'synced', 'scanning': 'scanning', 'syncing': 'syncing'}
print(f'    State: {state_map.get(state, state)}')
print(f'    Files: {global_files} ({global_bytes/1024/1024:.1f}MB)')
if need_files > 0:
    print(f'    Pending: {need_files} files ({need_bytes/1024/1024:.1f}MB)')
"
    done <<< "$folder_ids"

    echo ""
}

main "$@"
