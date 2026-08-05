#!/usr/bin/env bash

# 在 Ubuntu 上安装并安全配置 Tinyproxy，同时安装节点池心跳代理。
#
# 默认只监听 127.0.0.1:8888，仅允许本机访问。若需要远程访问，请同时
# 指定公网监听地址和客户端公网 IP/CIDR：
#
#   sudo HEARTBEAT_TOKEN='replace-heartbeat-token' \
#     TINYPROXY_PASSWORD='replace-upstream-password' \
#     ./install_tinyproxy.sh \
#     --listen 0.0.0.0 \
#     --port 8888 \
#     --allow 203.0.113.10/32 \
#     --username upstream \
#     --control-url https://proxy-control.example.com:8000 \
#     --advertise-host 198.51.100.20
#
# 可选 BasicAuth。密码优先从 TINYPROXY_PASSWORD 环境变量读取，避免出现在
# shell 历史和进程参数中：
#
#   sudo TINYPROXY_PASSWORD='replace-me' \
#     ./scripts/install_tinyproxy.sh --listen 0.0.0.0 \
#     --allow 203.0.113.10/32 --username proxyuser

set -Eeuo pipefail

PORT="8888"
LISTEN_ADDRESS="127.0.0.1"
USERNAME="${TINYPROXY_USERNAME:-}"
PASSWORD="${TINYPROXY_PASSWORD:-}"
CONTROL_URL="${CONTROL_URL:-}"
HEARTBEAT_TOKEN="${HEARTBEAT_TOKEN:-}"
ADVERTISE_HOST="${ADVERTISE_HOST:-}"
NODE_ID="${NODE_ID:-}"
HEARTBEAT_INTERVAL_SECONDS="${HEARTBEAT_INTERVAL_SECONDS:-60}"
CONFIGURE_UFW=0
ALLOWED_CLIENTS=("127.0.0.1" "::1")
TEMP_CONFIG=""
BACKUP_CONFIG=""
TEMP_ENV=""
TEMP_SERVICE=""
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat <<'EOF'
用法：
  sudo install_tinyproxy.sh [选项]

选项：
  --port PORT             监听端口，默认 8888
  --listen ADDRESS        监听地址，默认 127.0.0.1
  --allow IP/CIDR         允许访问的客户端，可重复指定
  --username USER         启用 BasicAuth 的用户名
  --password PASSWORD     BasicAuth 密码（建议改用 TINYPROXY_PASSWORD）
  --control-url URL       FastAPI 控制面地址，例如 https://proxy.example.com:8000
  --advertise-host HOST   控制面连接本节点时使用的公网 IP/DNS；省略则取请求来源 IP
  --node-id ID            稳定节点 ID；默认读取 /etc/machine-id
  --heartbeat-interval N  心跳秒数，默认 60，最小 5
  --configure-ufw         当 UFW 已启用时添加仅限 --allow 来源的规则
  -h, --help              显示帮助

示例：
  # 中心和节点通过私网通信
  sudo HEARTBEAT_TOKEN='replace-me' ./install_tinyproxy.sh \
    --control-url http://10.0.0.5:8000 \
    --listen 10.0.0.20 --allow 10.0.0.5/32

  # 允许一个固定公网 IP 直接连接
  sudo HEARTBEAT_TOKEN='replace-me' ./install_tinyproxy.sh \
    --control-url https://proxy.example.com:8000 \
    --listen 0.0.0.0 --port 8888 --allow 203.0.113.10/32 --configure-ufw

  # IP 白名单加 BasicAuth
  sudo HEARTBEAT_TOKEN='replace-heartbeat-token' \
    TINYPROXY_PASSWORD='replace-upstream-password' ./install_tinyproxy.sh \
    --control-url https://proxy.example.com:8000 \
    --listen 0.0.0.0 --port 8888 --allow 203.0.113.10/32 \
    --username upstream --configure-ufw

说明：
  脚本始终允许 127.0.0.1 和 ::1，额外的 --allow 不会移除本机权限。
  不允许在没有认证的情况下配置 0.0.0.0/0 或 ::/0，以免形成开放代理。
  HEARTBEAT_TOKEN 必须和 FastAPI 服务端配置完全相同。
  --allow 应填写 FastAPI/9988 网关服务器访问本节点时使用的出口 IP。
EOF
}

fail() {
    echo "错误：$*" >&2
    exit 1
}

cleanup() {
    if [[ -n "${TEMP_CONFIG}" && -f "${TEMP_CONFIG}" ]]; then
        rm -f "${TEMP_CONFIG}"
    fi
    if [[ -n "${TEMP_ENV}" && -f "${TEMP_ENV}" ]]; then
        rm -f "${TEMP_ENV}"
    fi
    if [[ -n "${TEMP_SERVICE}" && -f "${TEMP_SERVICE}" ]]; then
        rm -f "${TEMP_SERVICE}"
    fi
}

trap cleanup EXIT

validate_ip_or_cidr() {
    local value="$1"
    if ! [[ "${value}" =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]]; then
        fail "--allow 仅接受 IP 或 CIDR，当前值为 '${value}'。"
    fi
}

validate_listen_address() {
    if ! [[ "${LISTEN_ADDRESS}" =~ ^[0-9A-Fa-f:.]+$ ]]; then
        fail "--listen 仅接受 IPv4 或 IPv6 地址，当前值为 '${LISTEN_ADDRESS}'。"
    fi
}

validate_credentials() {
    if [[ -n "${USERNAME}" && -z "${PASSWORD}" ]]; then
        fail "指定 --username 后还需要通过 TINYPROXY_PASSWORD 或 --password 提供密码。"
    fi
    if [[ -z "${USERNAME}" && -n "${PASSWORD}" ]]; then
        fail "提供密码后还需要指定 --username。"
    fi
    if [[ "${USERNAME}" =~ [[:space:]#] || "${PASSWORD}" =~ [[:space:]#] ]]; then
        fail "BasicAuth 用户名和密码不能包含空白字符或 #。"
    fi
}

append_allow_if_missing() {
    local candidate="$1"
    local existing
    for existing in "${ALLOWED_CLIENTS[@]}"; do
        if [[ "${existing}" == "${candidate}" ]]; then
            return
        fi
    done
    ALLOWED_CLIENTS+=("${candidate}")
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --port)
                [[ $# -ge 2 ]] || fail "--port 缺少参数。"
                PORT="$2"
                shift 2
                ;;
            --listen)
                [[ $# -ge 2 ]] || fail "--listen 缺少参数。"
                LISTEN_ADDRESS="$2"
                shift 2
                ;;
            --allow)
                [[ $# -ge 2 ]] || fail "--allow 缺少参数。"
                validate_ip_or_cidr "$2"
                append_allow_if_missing "$2"
                shift 2
                ;;
            --username)
                [[ $# -ge 2 ]] || fail "--username 缺少参数。"
                USERNAME="$2"
                shift 2
                ;;
            --password)
                [[ $# -ge 2 ]] || fail "--password 缺少参数。"
                PASSWORD="$2"
                shift 2
                ;;
            --control-url)
                [[ $# -ge 2 ]] || fail "--control-url 缺少参数。"
                CONTROL_URL="${2%/}"
                shift 2
                ;;
            --advertise-host)
                [[ $# -ge 2 ]] || fail "--advertise-host 缺少参数。"
                ADVERTISE_HOST="$2"
                shift 2
                ;;
            --node-id)
                [[ $# -ge 2 ]] || fail "--node-id 缺少参数。"
                NODE_ID="$2"
                shift 2
                ;;
            --heartbeat-interval)
                [[ $# -ge 2 ]] || fail "--heartbeat-interval 缺少参数。"
                HEARTBEAT_INTERVAL_SECONDS="$2"
                shift 2
                ;;
            --configure-ufw)
                CONFIGURE_UFW=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                fail "未知参数：$1。使用 --help 查看说明。"
                ;;
        esac
    done
}

validate_options() {
    [[ "${PORT}" =~ ^[0-9]+$ ]] || fail "--port 必须是整数。"
    (( PORT >= 1 && PORT <= 65535 )) || fail "--port 必须在 1 到 65535 之间。"
    validate_listen_address
    validate_credentials
    [[ -n "${CONTROL_URL}" ]] || fail "必须通过 --control-url 或 CONTROL_URL 提供 FastAPI 控制面地址。"
    [[ "${CONTROL_URL}" =~ ^https?://[^[:space:]]+$ ]] || fail "--control-url 必须是 http:// 或 https:// URL。"
    [[ -n "${HEARTBEAT_TOKEN}" ]] || fail "必须通过 HEARTBEAT_TOKEN 环境变量提供心跳令牌。"
    [[ "${HEARTBEAT_INTERVAL_SECONDS}" =~ ^[0-9]+$ ]] || fail "--heartbeat-interval 必须是整数。"
    (( HEARTBEAT_INTERVAL_SECONDS >= 5 )) || fail "--heartbeat-interval 不能小于 5 秒。"
    if [[ -n "${NODE_ID}" && ! "${NODE_ID}" =~ ^[A-Za-z0-9._:-]+$ ]]; then
        fail "--node-id 只能包含字母、数字、点、下划线、冒号和短横线。"
    fi

    local client
    if [[ -z "${USERNAME}" ]]; then
        for client in "${ALLOWED_CLIENTS[@]}"; do
            case "${client}" in
                0.0.0.0/0|::/0)
                    fail "拒绝创建无认证的公网开放代理；请限制 --allow 或配置 --username。"
                    ;;
            esac
        done
    fi
}

require_ubuntu_root() {
    [[ "${EUID}" -eq 0 ]] || fail "请使用 sudo 或 root 运行此脚本。"
    [[ -r /etc/os-release ]] || fail "无法识别操作系统：缺少 /etc/os-release。"

    # shellcheck disable=SC1091
    source /etc/os-release
    [[ "${ID:-}" == "ubuntu" ]] || fail "此脚本仅支持 Ubuntu，当前系统为 ${ID:-unknown}。"
    command -v apt-get >/dev/null 2>&1 || fail "找不到 apt-get。"
    command -v systemctl >/dev/null 2>&1 || fail "找不到 systemctl。"
}

install_package() {
    echo "[1/7] 更新软件索引并安装 Tinyproxy..."
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y tinyproxy curl python3
}

write_config() {
    local config_file="/etc/tinyproxy/tinyproxy.conf"
    local service_group="tinyproxy"
    local client

    [[ -d /etc/tinyproxy ]] || install -d -m 0755 /etc/tinyproxy
    getent passwd tinyproxy >/dev/null || fail "安装完成后仍找不到 tinyproxy 系统用户。"
    getent group tinyproxy >/dev/null || service_group="$(id -gn tinyproxy)"

    if [[ -f "${config_file}" ]]; then
        BACKUP_CONFIG="${config_file}.backup.$(date +%Y%m%d%H%M%S)"
        cp -a "${config_file}" "${BACKUP_CONFIG}"
        echo "[2/7] 原配置已备份到 ${BACKUP_CONFIG}"
    else
        echo "[2/7] 未发现旧配置，将创建新配置。"
    fi

    TEMP_CONFIG="$(mktemp)"
    {
        echo '# Generated by scripts/install_tinyproxy.sh'
        echo 'User tinyproxy'
        echo "Group ${service_group}"
        echo "Port ${PORT}"
        echo "Listen ${LISTEN_ADDRESS}"
        echo 'Timeout 600'
        echo 'MaxClients 100'
        echo 'LogLevel Info'
        echo 'Syslog On'
        echo 'PidFile "/run/tinyproxy/tinyproxy.pid"'
        echo 'ViaProxyName "tinyproxy"'
        echo 'ConnectPort 443'
        echo 'ConnectPort 563'
        echo
        for client in "${ALLOWED_CLIENTS[@]}"; do
            echo "Allow ${client}"
        done
        if [[ -n "${USERNAME}" ]]; then
            echo
            echo "BasicAuth ${USERNAME} ${PASSWORD}"
        fi
    } > "${TEMP_CONFIG}"

    install -o root -g "${service_group}" -m 0640 "${TEMP_CONFIG}" "${config_file}"
    echo "[3/7] 已写入 ${config_file}"
}

restart_service() {
    local config_file="/etc/tinyproxy/tinyproxy.conf"

    echo "[4/7] 启用并重启 Tinyproxy..."
    systemctl enable tinyproxy >/dev/null
    if systemctl restart tinyproxy && systemctl is-active --quiet tinyproxy; then
        return
    fi

    echo "Tinyproxy 启动失败，正在恢复原配置..." >&2
    if [[ -n "${BACKUP_CONFIG}" && -f "${BACKUP_CONFIG}" ]]; then
        cp -a "${BACKUP_CONFIG}" "${config_file}"
        systemctl restart tinyproxy || true
    else
        rm -f "${config_file}"
        systemctl stop tinyproxy || true
    fi
    journalctl -u tinyproxy --no-pager -n 30 >&2 || true
    fail "Tinyproxy 启动失败；已尝试恢复安装前配置。"
}

configure_ufw() {
    local client
    if (( CONFIGURE_UFW == 0 )); then
        return
    fi
    command -v ufw >/dev/null 2>&1 || fail "指定了 --configure-ufw，但系统未安装 ufw。"

    if ! ufw status | head -n 1 | grep -q 'Status: active'; then
        echo "提示：UFW 当前未启用，未添加规则。"
        return
    fi

    for client in "${ALLOWED_CLIENTS[@]}"; do
        case "${client}" in
            127.0.0.1|::1)
                continue
                ;;
        esac
        ufw allow from "${client}" to any port "${PORT}" proto tcp
    done
}

systemd_quote() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '"%s"' "${value}"
}

install_heartbeat_agent() {
    local source_agent="${SCRIPT_DIR}/agent/tinyproxy_pool_agent.py"
    local install_dir="/usr/local/lib/tinyproxy-pool-agent"
    local env_file="/etc/tinyproxy-pool-agent.env"
    local service_file="/etc/systemd/system/tinyproxy-pool-agent.service"

    [[ -f "${source_agent}" ]] || fail "找不到心跳脚本 ${source_agent}；请上传完整项目目录后再运行安装脚本。"

    if [[ -z "${NODE_ID}" ]]; then
        if [[ -s /etc/machine-id ]]; then
            NODE_ID="$(tr -d '[:space:]' < /etc/machine-id)"
        else
            NODE_ID="$(hostname)"
        fi
    fi
    [[ "${NODE_ID}" =~ ^[A-Za-z0-9._:-]+$ ]] || fail "自动生成的节点 ID 不合法，请显式传入 --node-id。"

    echo "[5/7] 安装节点池心跳代理..."
    install -d -o root -g root -m 0755 "${install_dir}"
    install -o root -g root -m 0755 "${source_agent}" "${install_dir}/agent.py"

    TEMP_ENV="$(mktemp)"
    {
        printf 'CONTROL_URL=%s\n' "$(systemd_quote "${CONTROL_URL}")"
        printf 'HEARTBEAT_TOKEN=%s\n' "$(systemd_quote "${HEARTBEAT_TOKEN}")"
        printf 'NODE_ID=%s\n' "$(systemd_quote "${NODE_ID}")"
        printf 'ADVERTISE_HOST=%s\n' "$(systemd_quote "${ADVERTISE_HOST}")"
        printf 'TINYPROXY_PORT=%s\n' "$(systemd_quote "${PORT}")"
        printf 'HEARTBEAT_INTERVAL_SECONDS=%s\n' "$(systemd_quote "${HEARTBEAT_INTERVAL_SECONDS}")"
    } > "${TEMP_ENV}"
    install -o root -g root -m 0600 "${TEMP_ENV}" "${env_file}"

    TEMP_SERVICE="$(mktemp)"
    cat > "${TEMP_SERVICE}" <<'EOF'
[Unit]
Description=Tinyproxy pool heartbeat agent
Wants=network-online.target
After=network-online.target tinyproxy.service
PartOf=tinyproxy.service

[Service]
Type=simple
EnvironmentFile=/etc/tinyproxy-pool-agent.env
ExecStart=/usr/bin/python3 /usr/local/lib/tinyproxy-pool-agent/agent.py
Restart=always
RestartSec=5
TimeoutStopSec=25

[Install]
WantedBy=multi-user.target
EOF
    install -o root -g root -m 0644 "${TEMP_SERVICE}" "${service_file}"

    echo "[6/7] 启用并启动节点池心跳代理..."
    systemctl daemon-reload
    systemctl enable --now tinyproxy-pool-agent >/dev/null
    if ! systemctl is-active --quiet tinyproxy-pool-agent; then
        journalctl -u tinyproxy-pool-agent --no-pager -n 30 >&2 || true
        fail "心跳代理启动失败。"
    fi
}

verify_proxy() {
    local proxy_host="${LISTEN_ADDRESS}"
    local curl_args=()

    case "${proxy_host}" in
        0.0.0.0) proxy_host="127.0.0.1" ;;
        ::) proxy_host="[::1]" ;;
        *:*) proxy_host="[${proxy_host}]" ;;
    esac

    if [[ -n "${USERNAME}" ]]; then
        curl_args+=(--proxy-user "${USERNAME}:${PASSWORD}")
    fi

    echo "[7/7] 测试 HTTPS CONNECT..."
    if curl --silent --show-error --fail \
        --connect-timeout 10 --max-time 20 \
        --proxy "http://${proxy_host}:${PORT}" \
        "${curl_args[@]}" \
        --output /dev/null https://example.com/; then
        echo "Tinyproxy 安装完成，HTTPS 代理测试通过。"
    else
        echo "警告：服务已启动，但外网测试失败；请检查服务器出口网络和日志。" >&2
    fi

    echo
    echo "监听地址：${LISTEN_ADDRESS}:${PORT}"
    echo "允许来源：${ALLOWED_CLIENTS[*]}"
    if [[ -n "${USERNAME}" ]]; then
        echo "代理地址：http://${USERNAME}:<PASSWORD>@<SERVER_IP>:${PORT}"
    else
        echo "代理地址：http://<SERVER_IP>:${PORT}"
    fi
    echo "查看日志：sudo journalctl -u tinyproxy -f"
    echo "心跳日志：sudo journalctl -u tinyproxy-pool-agent -f"
    echo "节点 ID：${NODE_ID}"
    echo "控制面：${CONTROL_URL}"
    [[ -z "${BACKUP_CONFIG}" ]] || echo "旧配置备份：${BACKUP_CONFIG}"
}

main() {
    parse_args "$@"
    validate_options
    require_ubuntu_root
    install_package
    write_config
    restart_service
    configure_ufw
    install_heartbeat_agent
    verify_proxy
}

main "$@"
