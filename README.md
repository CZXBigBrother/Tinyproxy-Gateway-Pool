# Tinyproxy Dynamic Gateway Pool

[中文](README.md)

A small, directly deployable Python proxy pool:

- FastAPI exposes node heartbeat, unregister, listing, and health endpoints on port `8000`.
- The same process runs an authenticated HTTP forward proxy on port `9988`, including HTTPS `CONNECT` tunneling.
- Every Ubuntu/Tinyproxy node runs a systemd heartbeat agent. It registers immediately at startup, reports every 60 seconds, and unregisters during a graceful shutdown or restart.
- The central service probes every Tinyproxy TCP port every 5 seconds. An unreachable node is removed immediately. The gateway also removes a node when a forwarding connection fails and tries the next candidate.
- A node is removed after 130 seconds without a heartbeat. The pool is stored in process memory; nodes register again after the central service restarts.

## Network topology

```mermaid
flowchart LR
    Client["Python requests client"]
    Internet["Destination / Internet"]

    subgraph Center["Central server"]
        Gateway["Proxy gateway<br/>TCP 9988<br/>Gateway BasicAuth"]
        API["FastAPI control plane<br/>TCP 8000<br/>Bearer token"]
        Pool["In-memory node pool<br/>Round robin + 5-second probes"]
        LocalProxy["Optional local Tinyproxy<br/>127.0.0.1:8888"]
        LocalAgent["Local heartbeat agent<br/>60-second heartbeat"]
        Gateway --> Pool
        API --> Pool
        Pool --> LocalProxy
        LocalAgent -->|"Register / heartbeat / unregister"| API
    end

    subgraph Remote["Remote Tinyproxy nodes, one or more"]
        RemoteAgent["tinyproxy-pool-agent<br/>systemd service"]
        RemoteProxy["Tinyproxy<br/>TCP 8888"]
        RemoteAgent -->|"Local availability check"| RemoteProxy
    end

    Client -->|"HTTP proxy / HTTPS CONNECT<br/>Gateway credentials"| Gateway
    Pool -->|"Upstream BasicAuth"| RemoteProxy
    RemoteAgent -->|"Bearer-token heartbeat every 60 seconds"| API
    LocalProxy --> Internet
    RemoteProxy --> Internet
```

Clients only connect to port `9988` on the central server. The gateway selects a Tinyproxy node from the pool, and that node connects to the destination. Port `8888` on a remote node should only allow connections from the central server. For a colocated node, bind Tinyproxy to `127.0.0.1:8888`.

## 1. Install the central service directly

The central server must allow:

- `9988/tcp` from proxy clients.
- `8000/tcp` from Tinyproxy heartbeat agents. In production, restrict source addresses or put this endpoint behind HTTPS.

Upload the complete project to an Ubuntu 22.04 or newer server, then run:

```bash
sudo GATEWAY_USERNAME='client_user' \
  GATEWAY_PASSWORD='client_password' \
  HEARTBEAT_TOKEN='long_random_token' \
  UPSTREAM_PROXY_USERNAME='upstream' \
  UPSTREAM_PROXY_PASSWORD='upstream_password' \
  ./install_server.sh
```

The installer:

- Installs Python, venv, and system dependencies with apt.
- Installs the application under `/opt/tinyproxy-pool`.
- Creates a dedicated, non-login `proxy-pool` system user.
- Creates `/opt/tinyproxy-pool/venv` and installs Python dependencies.
- Stores credentials in `/etc/tinyproxy-pool.env` with mode `0640`.
- Creates and starts `tinyproxy-pool.service`, enabled at boot.

Check status and logs:

```bash
sudo systemctl status tinyproxy-pool
sudo journalctl -u tinyproxy-pool -f
```

To update the application, upload the new project and run `install_server.sh` again with the same environment variables. The script updates the application and dependencies, then restarts the service.

Custom ports can be supplied explicitly:

```bash
sudo GATEWAY_USERNAME='client_user' \
  GATEWAY_PASSWORD='client_password' \
  HEARTBEAT_TOKEN='long_random_token' \
  UPSTREAM_PROXY_USERNAME='upstream' \
  UPSTREAM_PROXY_PASSWORD='upstream_password' \
  ./install_server.sh --api-port 8000 --gateway-port 9988
```

FastAPI and the port `9988` gateway run in the same systemd process. Do not add multiple Uvicorn workers: each process would have a different in-memory pool and would contend for port `9988`.

Check the API:

```bash
curl http://127.0.0.1:8000/health
curl -H 'Authorization: Bearer long_random_token' \
  http://127.0.0.1:8000/api/v1/nodes
```

## 2. Install a Tinyproxy node

Upload the complete project to every Ubuntu node and run:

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

Important configuration rules:

- The node `HEARTBEAT_TOKEN` must equal the central service `HEARTBEAT_TOKEN`.
- Tinyproxy `--username/--password` must equal the central `UPSTREAM_PROXY_USERNAME/UPSTREAM_PROXY_PASSWORD`.
- `--allow` is the source IP/CIDR used by the central server when it connects to this Tinyproxy node. It is not a client IP; clients never connect directly to Tinyproxy.
- `--advertise-host` must be reachable from the central server. If omitted, FastAPI uses the heartbeat request's source address. Set it explicitly when NAT, a CDN, or a reverse proxy is involved.
- Prefer private addresses when the central server and nodes share a private network. Do not expose Tinyproxy publicly unless necessary.

Check the node:

```bash
sudo systemctl status tinyproxy tinyproxy-pool-agent
sudo journalctl -u tinyproxy-pool-agent -f
```

The heartbeat agent configuration is stored in `/etc/tinyproxy-pool-agent.env` with mode `0600`. After changing it, run:

```bash
sudo systemctl restart tinyproxy-pool-agent
```

During a normal `reboot` or `shutdown`, systemd signals the heartbeat agent and it makes a best-effort unregister request. A power loss or kernel crash cannot send that request, so the central 5-second probe removes the unavailable node.

## 3. Restart, stop, and recover services

### Central service

Restart the central service:

```bash
sudo systemctl restart tinyproxy-pool
```

Because the node pool is in memory, it is empty immediately after a central restart. Wait for the next heartbeat, up to about 60 seconds, or run `sudo systemctl restart tinyproxy-pool-agent` on each node to register immediately.

Temporarily stop and start the central service:

```bash
sudo systemctl stop tinyproxy-pool
sudo systemctl start tinyproxy-pool
```

Disable or restore startup at boot:

```bash
sudo systemctl disable --now tinyproxy-pool
sudo systemctl enable --now tinyproxy-pool
```

### Tinyproxy node

Restart the node and register immediately:

```bash
sudo systemctl restart tinyproxy
sudo systemctl restart tinyproxy-pool-agent
```

For a graceful temporary shutdown, stop the heartbeat agent first so it can unregister, then stop Tinyproxy:

```bash
sudo systemctl stop tinyproxy-pool-agent
sudo systemctl stop tinyproxy
```

Restore the node:

```bash
sudo systemctl start tinyproxy
sudo systemctl start tinyproxy-pool-agent
```

Permanently disable or re-enable startup at boot:

```bash
sudo systemctl disable --now tinyproxy-pool-agent
sudo systemctl disable --now tinyproxy

sudo systemctl enable --now tinyproxy
sudo systemctl enable --now tinyproxy-pool-agent
```

If the central service and a Tinyproxy node share one server, stop only `tinyproxy` and `tinyproxy-pool-agent` to disable the node. Do not stop `tinyproxy-pool`, or the client-facing port `9988` will also be unavailable.

### Manually reboot or shut down the operating system

```bash
sudo reboot
sudo shutdown -h now
```

The project does not install a cron job or systemd timer and never reboots a server automatically. These commands only run when an administrator invokes them manually.

### Verify service state

```bash
sudo systemctl status tinyproxy-pool
sudo systemctl status tinyproxy tinyproxy-pool-agent

curl -H 'Authorization: Bearer long_random_token' \
  http://127.0.0.1:8000/api/v1/nodes
```

## 4. Client usage

First, use curl to check the proxy's egress address:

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

The proxy URL for an HTTPS destination is still `http://...:9988`. This is the standard HTTP proxy configuration: HTTPS is carried through a `CONNECT` tunnel. URL-encode special characters in usernames and passwords.

## 5. API

All endpoints except `/health` require `Authorization: Bearer <HEARTBEAT_TOKEN>`:

- `POST /api/v1/nodes/heartbeat`: register or refresh a node.
- `DELETE /api/v1/nodes/{node_id}`: unregister a node.
- `GET /api/v1/nodes`: list the current pool.

Manual registration example:

```bash
curl -X POST http://127.0.0.1:8000/api/v1/nodes/heartbeat \
  -H 'Authorization: Bearer long_random_token' \
  -H 'Content-Type: application/json' \
  -d '{"node_id":"node-1","host":"198.51.100.20","port":8888}'
```

## 6. Verification

```bash
pip install -r requirements-dev.txt
pytest -q
bash -n install_tinyproxy.sh
bash -n install_server.sh
python3 -m compileall -q proxy_service agent
```

## Current limitations

- The node pool is single-process, in-memory state intended for a simple single-instance deployment. A multi-instance central service should move node state and selection into Redis and use separate gateway listeners or a load-balanced entry point.
- The 5-second central probe confirms that the Tinyproxy TCP port accepts connections. Actual egress quality is observed through client requests. Target URL checks, failure thresholds, and latency weighting can be added later.
- A heartbeat token sent over plain HTTP is visible on the network. Use HTTPS, a VPN, or a private network across untrusted networks.
