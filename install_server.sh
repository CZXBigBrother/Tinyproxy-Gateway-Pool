#!/usr/bin/env bash

# 在 Ubuntu 上直接安装 FastAPI 控制面和 9988 代理网关。
# 密码和令牌从环境变量读取，避免出现在命令行参数和 shell 历史中。

set -Eeuo pipefail

INSTALL_DIR="/opt/tinyproxy-pool"
ENV_FILE="/etc/tinyproxy-pool.env"
SERVICE_FILE="/etc/systemd/system/tinyproxy-pool.service"
SERVICE_USER="proxy-pool"
API_HOST="0.0.0.0"
API_PORT="8000"
GATEWAY_HOST_VALUE="${GATEWAY_HOST:-0.0.0.0}"
GATEWAY_PORT_VALUE="${GATEWAY_PORT:-9988}"
GATEWAY_USERNAME_VALUE="${GATEWAY_USERNAME:-}"
GATEWAY_PASSWORD_VALUE="${GATEWAY_PASSWORD:-}"
HEARTBEAT_TOKEN_VALUE="${HEARTBEAT_TOKEN:-}"
UPSTREAM_USERNAME_VALUE="${UPSTREAM_PROXY_USERNAME:-}"
UPSTREAM_PASSWORD_VALUE="${UPSTREAM_PROXY_PASSWORD:-}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TEMP_ENV=""
TEMP_SERVICE=""

usage() {
    cat <<'EOF'
用法：
  sudo GATEWAY_USERNAME='client_user' \
    GATEWAY_PASSWORD='client_password' \
    HEARTBEAT_TOKEN='long_random_token' \
    UPSTREAM_PROXY_USERNAME='upstream' \
    UPSTREAM_PROXY_PASSWORD='upstream_password' \
    ./install_server.sh [选项]

选项：
  --api-host ADDRESS       FastAPI 监听地址，默认 0.0.0.0
  --api-port PORT          FastAPI 端口，默认 8000
  --gateway-host ADDRESS   代理网关监听地址，默认 0.0.0.0
  --gateway-port PORT      代理网关端口，默认 9988
  -h, --help               显示帮助

必需环境变量：
  GATEWAY_USERNAME         客户端连接 9988 使用的账号
  GATEWAY_PASSWORD         客户端连接 9988 使用的密码
  HEARTBEAT_TOKEN          Tinyproxy 节点访问控制面使用的共享令牌

可选环境变量：
  UPSTREAM_PROXY_USERNAME  Tinyproxy BasicAuth 账号
  UPSTREAM_PROXY_PASSWORD  Tinyproxy BasicAuth 密码

重复运行此脚本可以更新代码、依赖和 systemd 配置。
EOF
}

fail() {
    echo "错误：$*" >&2
    exit 1
}

cleanup() {
    [[ -z "${TEMP_ENV}" || ! -f "${TEMP_ENV}" ]] || rm -f "${TEMP_ENV}"
    [[ -z "${TEMP_SERVICE}" || ! -f "${TEMP_SERVICE}" ]] || rm -f "${TEMP_SERVICE}"
}

trap cleanup EXIT

validate_port() {
    local name="$1"
    local value="$2"
    [[ "${value}" =~ ^[0-9]+$ ]] || fail "${name} 必须是整数。"
    (( value >= 1 && value <= 65535 )) || fail "${name} 必须在 1 到 65535 之间。"
}

validate_address() {
    local name="$1"
    local value="$2"
    [[ "${value}" =~ ^[A-Za-z0-9:._-]+$ ]] || fail "${name} 包含不支持的字符。"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --api-host)
                [[ $# -ge 2 ]] || fail "--api-host 缺少参数。"
                API_HOST="$2"
                shift 2
                ;;
            --api-port)
                [[ $# -ge 2 ]] || fail "--api-port 缺少参数。"
                API_PORT="$2"
                shift 2
                ;;
            --gateway-host)
                [[ $# -ge 2 ]] || fail "--gateway-host 缺少参数。"
                GATEWAY_HOST_VALUE="$2"
                shift 2
                ;;
            --gateway-port)
                [[ $# -ge 2 ]] || fail "--gateway-port 缺少参数。"
                GATEWAY_PORT_VALUE="$2"
                shift 2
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
    [[ "${EUID}" -eq 0 ]] || fail "请使用 sudo 或 root 运行此脚本。"
    [[ -r /etc/os-release ]] || fail "无法识别操作系统。"
    # shellcheck disable=SC1091
    source /etc/os-release
    [[ "${ID:-}" == "ubuntu" ]] || fail "当前仅支持 Ubuntu，检测到 ${ID:-unknown}。"

    [[ -n "${GATEWAY_USERNAME_VALUE}" ]] || fail "缺少 GATEWAY_USERNAME。"
    [[ -n "${GATEWAY_PASSWORD_VALUE}" ]] || fail "缺少 GATEWAY_PASSWORD。"
    [[ -n "${HEARTBEAT_TOKEN_VALUE}" ]] || fail "缺少 HEARTBEAT_TOKEN。"
    if [[ -n "${UPSTREAM_USERNAME_VALUE}" && -z "${UPSTREAM_PASSWORD_VALUE}" ]]; then
        fail "设置 UPSTREAM_PROXY_USERNAME 后还需要 UPSTREAM_PROXY_PASSWORD。"
    fi
    if [[ -z "${UPSTREAM_USERNAME_VALUE}" && -n "${UPSTREAM_PASSWORD_VALUE}" ]]; then
        fail "设置 UPSTREAM_PROXY_PASSWORD 后还需要 UPSTREAM_PROXY_USERNAME。"
    fi

    validate_address "--api-host" "${API_HOST}"
    validate_address "--gateway-host" "${GATEWAY_HOST_VALUE}"
    validate_port "--api-port" "${API_PORT}"
    validate_port "--gateway-port" "${GATEWAY_PORT_VALUE}"
    [[ "${API_PORT}" != "${GATEWAY_PORT_VALUE}" || "${API_HOST}" != "${GATEWAY_HOST_VALUE}" ]] \
        || fail "FastAPI 和代理网关不能监听完全相同的地址与端口。"

    [[ -f "${SCRIPT_DIR}/requirements.txt" ]] || fail "找不到 requirements.txt，请上传完整项目。"
    [[ -d "${SCRIPT_DIR}/proxy_service" ]] || fail "找不到 proxy_service，请上传完整项目。"
    command -v apt-get >/dev/null 2>&1 || fail "找不到 apt-get。"
    command -v systemctl >/dev/null 2>&1 || fail "找不到 systemctl。"
}

systemd_quote() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '"%s"' "${value}"
}

install_runtime() {
    echo "[1/6] 安装 Python 运行环境..."
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y python3 python3-venv python3-pip ca-certificates
    python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 9) else "需要 Python 3.9 或更高版本")' \
        || fail "系统默认 Python 版本过低；建议使用 Ubuntu 22.04 或更高版本。"

    if ! getent passwd "${SERVICE_USER}" >/dev/null; then
        useradd --system --home-dir "${INSTALL_DIR}" --shell /usr/sbin/nologin "${SERVICE_USER}"
    fi
}

install_application() {
    echo "[2/6] 安装应用代码到 ${INSTALL_DIR}..."
    install -d -o root -g "${SERVICE_USER}" -m 0750 "${INSTALL_DIR}"
    install -d -o root -g "${SERVICE_USER}" -m 0750 "${INSTALL_DIR}/proxy_service"
    install -o root -g "${SERVICE_USER}" -m 0640 \
        "${SCRIPT_DIR}/requirements.txt" "${INSTALL_DIR}/requirements.txt"

    local source_file
    for source_file in "${SCRIPT_DIR}"/proxy_service/*.py; do
        install -o root -g "${SERVICE_USER}" -m 0640 \
            "${source_file}" "${INSTALL_DIR}/proxy_service/$(basename "${source_file}")"
    done

    if [[ ! -x "${INSTALL_DIR}/venv/bin/python" ]]; then
        python3 -m venv "${INSTALL_DIR}/venv"
    fi

    echo "[3/6] 安装 Python 依赖..."
    "${INSTALL_DIR}/venv/bin/python" -m pip install --disable-pip-version-check \
        --no-cache-dir -r "${INSTALL_DIR}/requirements.txt"
    chown -R root:"${SERVICE_USER}" "${INSTALL_DIR}"
    chmod -R o-rwx "${INSTALL_DIR}"
}

write_environment() {
    echo "[4/6] 写入 ${ENV_FILE}..."
    TEMP_ENV="$(mktemp)"
    {
        printf 'API_HOST=%s\n' "$(systemd_quote "${API_HOST}")"
        printf 'API_PORT=%s\n' "$(systemd_quote "${API_PORT}")"
        printf 'GATEWAY_HOST=%s\n' "$(systemd_quote "${GATEWAY_HOST_VALUE}")"
        printf 'GATEWAY_PORT=%s\n' "$(systemd_quote "${GATEWAY_PORT_VALUE}")"
        printf 'GATEWAY_USERNAME=%s\n' "$(systemd_quote "${GATEWAY_USERNAME_VALUE}")"
        printf 'GATEWAY_PASSWORD=%s\n' "$(systemd_quote "${GATEWAY_PASSWORD_VALUE}")"
        printf 'HEARTBEAT_TOKEN=%s\n' "$(systemd_quote "${HEARTBEAT_TOKEN_VALUE}")"
        printf 'UPSTREAM_PROXY_USERNAME=%s\n' "$(systemd_quote "${UPSTREAM_USERNAME_VALUE}")"
        printf 'UPSTREAM_PROXY_PASSWORD=%s\n' "$(systemd_quote "${UPSTREAM_PASSWORD_VALUE}")"
        printf 'HEARTBEAT_TTL_SECONDS="130"\n'
        printf 'SCAN_INTERVAL_SECONDS="5"\n'
        printf 'HEALTH_TIMEOUT_SECONDS="3"\n'
        printf 'HEADER_TIMEOUT_SECONDS="15"\n'
    } > "${TEMP_ENV}"
    install -o root -g "${SERVICE_USER}" -m 0640 "${TEMP_ENV}" "${ENV_FILE}"
}

write_service() {
    echo "[5/6] 安装 systemd 服务..."
    TEMP_SERVICE="$(mktemp)"
    cat > "${TEMP_SERVICE}" <<EOF
[Unit]
Description=FastAPI Tinyproxy dynamic proxy pool
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=${ENV_FILE}
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=${INSTALL_DIR}/venv/bin/uvicorn proxy_service.main:app --host \${API_HOST} --port \${API_PORT}
Restart=always
RestartSec=3
TimeoutStopSec=20
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
    install -o root -g root -m 0644 "${TEMP_SERVICE}" "${SERVICE_FILE}"
}

start_service() {
    echo "[6/6] 启动 tinyproxy-pool..."
    systemctl daemon-reload
    systemctl enable tinyproxy-pool >/dev/null
    systemctl restart tinyproxy-pool
    if ! systemctl is-active --quiet tinyproxy-pool; then
        journalctl -u tinyproxy-pool --no-pager -n 50 >&2 || true
        fail "tinyproxy-pool 启动失败。"
    fi

    echo
    echo "中心服务安装完成。"
    echo "FastAPI：http://${API_HOST}:${API_PORT}"
    echo "代理网关：http://${GATEWAY_HOST_VALUE}:${GATEWAY_PORT_VALUE}"
    echo "查看状态：sudo systemctl status tinyproxy-pool"
    echo "查看日志：sudo journalctl -u tinyproxy-pool -f"
}

main() {
    parse_args "$@"
    validate_options
    install_runtime
    install_application
    write_environment
    write_service
    start_service
}

main "$@"
