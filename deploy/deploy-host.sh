#!/bin/bash
set -euo pipefail

# ────────────────────────────────────────────────────────────────
# rd-cli — host 网络模式部署脚本（容器直接监听宿主机端口）
#
# 与 deploy/deploy.sh（llm_net 网桥模式）的差异：
#   - 使用 --network host，容器与宿主机共享网络栈，端口无需 -p 映射；
#     容器内监听哪个端口，宿主机就直接监听哪个端口。
#   - 不创建、也不依赖 llm_net 网桥。
#   - 不再使用 --add-host 屏蔽遥测域名（host 模式复用宿主 /etc/hosts，
#     --add-host 与 --network host 不兼容）。API 请求仍通过
#     ANTHROPIC_BASE_URL 走本地/宿主机可达的 api-gate 代理。
#
# 端口说明：
#   网桥模式对外端口是宿主机 19004 映射到容器 3001；
#   host 模式下容器端口即宿主机端口，为保持对外仍是 19004，
#   直接把 SERVER_PORT 设为 19004（可用 SERVER_PORT 环境变量覆盖）。
#
# 说明：host 模式仅在 Linux 上生效，Docker Desktop (Windows/macOS) 不支持。
#
# 运行：
#   ./deploy/deploy-host.sh
# ────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# 镜像版本号：优先用 VERSION 环境变量，否则从 package.json 读取
IMAGE_VERSION="${VERSION:-}"
if [ -z "$IMAGE_VERSION" ]; then
  PKG_JSON="$PROJECT_ROOT/package.json"
  if [ -f "$PKG_JSON" ]; then
    IMAGE_VERSION=$(node -e "process.stdout.write(require('$PKG_JSON').version)" 2>/dev/null) || true
  fi
  IMAGE_VERSION="${IMAGE_VERSION:-1.0.1}"
fi
IMAGE_NAME="${IMAGE_NAME:-rd-cli}"

CONTAINER_NAME=rd-cli

# host 模式下容器监听端口即宿主机端口。保持与网桥模式对外端口 19004 一致。
# 原网桥模式容器内是 3001、对外 19004；host 模式统一为 19004。
SERVER_PORT="${SERVER_PORT:-19004}"

# 宿主机局域网 IP，用于日志与访问地址展示。
detect_host_ip() {
    local ip
    ip="$(ip route get 1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
    if [ -z "$ip" ]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    fi
    echo "${ip:-localhost}"
}
PUBLIC_HOST="$(detect_host_ip)"

# LLM 网关地址。host 模式下无法用 llm_net 容器名解析，需指向宿主机可达地址：
#   - api-gate 与本服务同机且同为 host 模式：http://127.0.0.1:16005
#   - api-gate 在其它机器：改为 http://<那台机器IP>:16005
ANTHROPIC_BASE_URL="${ANTHROPIC_BASE_URL:-http://127.0.0.1:16005}"

echo 'stop current container'
docker rm -f "$CONTAINER_NAME" 2>/dev/null || true

echo 'start container (--network host)'
docker run -dit \
    --name "$CONTAINER_NAME" \
    --rm \
    --security-opt seccomp=unconfined \
    --network host \
    -w /home/rdcli/workspace \
    -e PUBLIC_HOST="$PUBLIC_HOST" \
    -e PUBLIC_PORT="$SERVER_PORT" \
    -e SERVER_PORT="$SERVER_PORT" \
    -e CONTAINER_NAME="$CONTAINER_NAME" \
    -e ANTHROPIC_BASE_URL="$ANTHROPIC_BASE_URL" \
    -e ANTHROPIC_AUTH_TOKEN=sk-12345 \
    -e API_TIMEOUT_MS=600000 \
    -e ANTHROPIC_MODEL=deepseek-v4-pro \
    -e ANTHROPIC_SMALL_FAST_MODEL=deepseek-v4-pro \
    -e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    -e CLAUDE_CODE_ATTRIBUTION_HEADER=0 \
    -e RDCLI_LOG_LEVEL=debug \
    ${IMAGE_NAME}:${IMAGE_VERSION}

echo "start tail container log"
echo ""
echo "访问地址（host 模式，端口即宿主机端口）:"
echo "  http://localhost:${SERVER_PORT}"
echo "  http://${PUBLIC_HOST}:${SERVER_PORT}"
echo ""

docker logs -f "$CONTAINER_NAME"
