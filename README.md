# Tinyproxy 动态代理池

[English](README_EN.md)

这是一个尽量小、但能直接运行的 Python 代理池：

- FastAPI 在 `8000` 提供节点心跳、注销、查询和健康接口。
- 同一进程在 `9988` 提供带 BasicAuth 的 HTTP 前向代理，并支持 HTTPS `CONNECT`。
- 每台 Ubuntu/Tinyproxy 节点运行一个 systemd 心跳代理：启动后立即注册，每 60 秒上报一次，正常关机/重启时主动注销。
- 中心服务每 5 秒对池中所有 Tinyproxy 做一次 TCP 探测；连不上立即删除。网关转发时连不上节点也会立即删除并尝试下一个。
- 节点超过 130 秒没有心跳会被删除。节点池只保存在内存中；中心重启后，节点会在下一次心跳自动恢复。

## 网络拓扑

```mermaid
flowchart LR
    Client["Python requests 客户端"]
    Internet["目标网站 / Internet"]

    subgraph Center["中心服务器"]
        Gateway["代理网关<br/>TCP 9988<br/>Gateway BasicAuth"]
        API["FastAPI 控制面<br/>TCP 8000<br/>Bearer Token"]
        Pool["内存节点池<br/>轮询选择 + 5 秒健康扫描"]
        LocalProxy["可选：同机 Tinyproxy<br/>127.0.0.1:8888"]
        LocalAgent["同机心跳代理<br/>60 秒心跳"]
        Gateway --> Pool
        API --> Pool
        Pool --> LocalProxy
        LocalAgent -->|"注册 / 心跳 / 注销"| API
    end

    subgraph Remote["远程 Tinyproxy 节点，可有多台"]
        RemoteAgent["tinyproxy-pool-agent<br/>systemd 服务"]
        RemoteProxy["Tinyproxy<br/>TCP 8888"]
        RemoteAgent -->|"本机存活检查"| RemoteProxy
    end

    Client -->|"HTTP 代理 / HTTPS CONNECT<br/>Gateway 用户名密码"| Gateway
    Pool -->|"上游 BasicAuth"| RemoteProxy
    RemoteAgent -->|"每 60 秒 Bearer Token 心跳"| API
    LocalProxy --> Internet
    RemoteProxy --> Internet
```

客户端只需要访问中心的 `9988`。中心通过节点池选择一台 Tinyproxy，再由该节点访问目标网站。节点的 `8888` 应仅允许中心服务器访问；如果 Tinyproxy 与中心同机部署，建议只监听 `127.0.0.1:8888`。

## 1. 直接部署中心服务

中心机需要开放：

- `9988/tcp`：供代理客户端访问。
- `8000/tcp`：供 Tinyproxy 节点心跳。生产环境建议限制来源 IP，或者放在 HTTPS 反向代理后面。

把完整项目上传到 Ubuntu 22.04 或更高版本的中心服务器，然后运行：

```bash
sudo GATEWAY_USERNAME='client_user' \
  GATEWAY_PASSWORD='client_password' \
  HEARTBEAT_TOKEN='long_random_token' \
  UPSTREAM_PROXY_USERNAME='upstream' \
  UPSTREAM_PROXY_PASSWORD='upstream_password' \
  ./install_server.sh
```

安装脚本会自动完成：

- 使用 apt 安装 Python、venv 和系统依赖。
- 把程序安装到 `/opt/tinyproxy-pool`。
- 创建专用的无登录权限用户 `proxy-pool`。
- 创建 `/opt/tinyproxy-pool/venv` 并安装 Python 依赖。
- 把密码和令牌写入 `/etc/tinyproxy-pool.env`，权限为 `0640`。
- 创建并启动 `tinyproxy-pool.service`，服务器重启后自动启动。

查看运行状态和日志：

```bash
sudo systemctl status tinyproxy-pool
sudo journalctl -u tinyproxy-pool -f
```

更新代码后，上传新版项目并使用相同环境变量重新执行 `install_server.sh` 即可。脚本会更新代码和依赖，然后重启服务。

如需修改端口：

```bash
sudo GATEWAY_USERNAME='client_user' \
  GATEWAY_PASSWORD='client_password' \
  HEARTBEAT_TOKEN='long_random_token' \
  UPSTREAM_PROXY_USERNAME='upstream' \
  UPSTREAM_PROXY_PASSWORD='upstream_password' \
  ./install_server.sh --api-port 8000 --gateway-port 9988
```

FastAPI 和 9988 网关运行在同一个 systemd 进程中。不要自行增加多个 Uvicorn worker；多个进程会各自维护不同的内存池，并争抢 9988 端口。

检查服务：

```bash
curl http://127.0.0.1:8000/health
curl -H 'Authorization: Bearer long_random_token' \
  http://127.0.0.1:8000/api/v1/nodes
```

## 2. 安装 Tinyproxy 节点

把整个项目目录上传到每台 Ubuntu 节点，执行：

```bash
sudo HEARTBEAT_TOKEN='long_random_token' \
  TINYPROXY_PASSWORD='upstream_password' \
  ./install_tinyproxy.sh \
  --control-url 'http://FASTAPI_IP:8000' \
  --listen 0.0.0.0 \
  --port 8888 \
  --allow 'FASTAPI_IP/32' \
  --username upstream \
  --advertise-host 'TINYPROXY_PUBLIC_IP' \
  --configure-ufw
```

关键点：

- `HEARTBEAT_TOKEN` 必须等于中心的 `HEARTBEAT_TOKEN`。
- Tinyproxy 的 `--username/--password` 必须等于中心的 `UPSTREAM_PROXY_USERNAME/UPSTREAM_PROXY_PASSWORD`。
- `--allow` 是中心服务器连接该 Tinyproxy 时显示的来源 IP/CIDR，不是普通客户端 IP。客户端不会直接访问 Tinyproxy。
- `--advertise-host` 是中心服务器能够连接到的本节点地址。若不填，FastAPI 使用心跳请求的来源 IP；经过 NAT、CDN或反向代理时应明确填写。
- 如节点和中心在内网，优先使用内网 IP，不要把 Tinyproxy 暴露到公网。

查看状态：

```bash
sudo systemctl status tinyproxy tinyproxy-pool-agent
sudo journalctl -u tinyproxy-pool-agent -f
```

心跳代理的配置保存在 `/etc/tinyproxy-pool-agent.env`，权限为 `0600`。修改后执行：

```bash
sudo systemctl restart tinyproxy-pool-agent
```

正常执行 `reboot`/`shutdown` 时，systemd 会向心跳代理发送终止信号，代理会尽力调用注销接口。断电、内核崩溃等情况无法主动通知，中心的 5 秒扫描会负责剔除。

## 3. 重启、关闭与恢复

### 中心服务

重启中心服务：

```bash
sudo systemctl restart tinyproxy-pool
```

中心节点池保存在内存中，因此重启后池会暂时为空。等待节点下一次心跳（最长约 60 秒），或者在各节点执行 `sudo systemctl restart tinyproxy-pool-agent` 立即重新注册。

临时关闭和重新启动中心：

```bash
sudo systemctl stop tinyproxy-pool
sudo systemctl start tinyproxy-pool
```

禁止或恢复中心开机启动：

```bash
sudo systemctl disable --now tinyproxy-pool
sudo systemctl enable --now tinyproxy-pool
```

### Tinyproxy 节点

重启节点服务并立即重新注册：

```bash
sudo systemctl restart tinyproxy
sudo systemctl restart tinyproxy-pool-agent
```

临时关闭节点时，应先停止心跳代理，让它主动从中心注销，再停止 Tinyproxy：

```bash
sudo systemctl stop tinyproxy-pool-agent
sudo systemctl stop tinyproxy
```

恢复节点：

```bash
sudo systemctl start tinyproxy
sudo systemctl start tinyproxy-pool-agent
```

永久禁用或重新启用节点开机启动：

```bash
sudo systemctl disable --now tinyproxy-pool-agent
sudo systemctl disable --now tinyproxy

sudo systemctl enable --now tinyproxy
sudo systemctl enable --now tinyproxy-pool-agent
```

中心和节点部署在同一台服务器时，只关闭 `tinyproxy` 和 `tinyproxy-pool-agent` 即可；不要停止 `tinyproxy-pool`，否则客户端的 `9988` 入口也会关闭。

### 手动重启或关闭操作系统

```bash
sudo reboot
sudo shutdown -h now
```

项目没有配置 cron 或 systemd timer，不会自动或定时重启服务器。以上命令只会在管理员手动执行时生效。

### 验证服务状态

```bash
sudo systemctl status tinyproxy-pool
sudo systemctl status tinyproxy tinyproxy-pool-agent

curl -H 'Authorization: Bearer long_random_token' \
  http://127.0.0.1:8000/api/v1/nodes
```

## 4. 客户端调用

先用 curl 检查代理出口：

```bash
curl -v \
  -x 'http://client_user:client_password@FASTAPI_IP:9988' \
  'https://api.ipify.org?format=json'
```

```python
import requests

proxies = {
    "http": "http://client_user:client_password@FASTAPI_IP:9988",
    "https": "http://client_user:client_password@FASTAPI_IP:9988",
}

response = requests.get("https://api.ipify.org?format=json", proxies=proxies, timeout=30)
response.raise_for_status()
print(response.json())
```

这里 `https` 对应的代理 URL 仍然是 `http://...:9988`，这是标准 HTTP 代理用 `CONNECT` 隧道承载 HTTPS 的写法。账号或密码含特殊字符时，需要先做 URL 编码。

## 5. API

除 `/health` 外，以下接口都需要 `Authorization: Bearer <HEARTBEAT_TOKEN>`：

- `POST /api/v1/nodes/heartbeat`：注册或刷新节点。
- `DELETE /api/v1/nodes/{node_id}`：注销节点。
- `GET /api/v1/nodes`：查看当前池。

手工注册示例：

```bash
curl -X POST http://127.0.0.1:8000/api/v1/nodes/heartbeat \
  -H 'Authorization: Bearer long_random_token' \
  -H 'Content-Type: application/json' \
  -d '{"node_id":"node-1","host":"198.51.100.20","port":8888}'
```

## 6. 验证

```bash
pip install -r requirements-dev.txt
pytest -q
bash -n install_tinyproxy.sh
bash -n install_server.sh
python3 -m compileall -q proxy_service agent
```

## 当前边界

- 节点池是单进程内存状态，适合最简单的单实例部署。若要运行多个中心实例，应把节点状态和选择逻辑迁移到 Redis，并让每个实例使用独立的 9988 监听地址或负载均衡入口。
- 中心的 5 秒探测确认 Tinyproxy TCP 端口可连接；真实出口质量由客户端请求体现。可以后续增加目标 URL 探测、失败次数阈值和延迟权重。
- 心跳令牌通过 HTTP 发送时是明文可见的，跨公网必须使用 HTTPS 或 VPN/私网。
