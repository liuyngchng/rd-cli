#!/bin/bash
set -euo pipefail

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

# 容器名，同时也是 llm_net 网络内其它容器解析该服务时使用的 DNS 名。
CONTAINER_NAME=rd-cli

# 自定义 llm_net 子网（可选）。
#   默认不指定 IP 段，由 Docker 自动分配（172.*）。
#   可通过环境变量 LLM_NET_SUBNET / LLM_NET_GATEWAY，或命令行参数 --subnet= / --gateway= 覆盖。
#   例：./deploy/deploy.sh --subnet=11.234.0.0/16 --gateway=11.234.0.1
LLM_NET_SUBNET="${LLM_NET_SUBNET:-}"
LLM_NET_GATEWAY="${LLM_NET_GATEWAY:-}"

usage() {
  cat <<'EOF'
用法: ./deploy/deploy.sh [--subnet=<网段>] [--gateway=<网关>]

说明:
  部署 rd-cli 容器到 llm_net 网桥。
  网段默认由 Docker 自动分配（172.*）；如需固定网段，用 --subnet 指定。

参数（均可选）:
  --subnet=<网段>      llm_net 网桥子网，如 11.234.0.0/16
  --gateway=<网关>     llm_net 网桥网关，配合 --subnet 使用
  -h | --help          显示本帮助并退出

也支持环境变量:
  LLM_NET_SUBNET=11.234.0.0/16 LLM_NET_GATEWAY=11.234.0.1 ./deploy/deploy.sh

示例:
  ./deploy/deploy.sh
  ./deploy/deploy.sh --subnet=11.234.0.0/16 --gateway=11.234.0.1
EOF
}

# 从命令行参数中抽取 --subnet / --gateway，其余参数忽略（本脚本原本不接受位置参数）。
PARSED_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --subnet=*)  LLM_NET_SUBNET="${1#*=}" ;;
    --gateway=*) LLM_NET_GATEWAY="${1#*=}" ;;
    --subnet)    LLM_NET_SUBNET="${2:-}"; shift ;;
    --gateway)   LLM_NET_GATEWAY="${2:-}"; shift ;;
    -h|--help|help) usage; exit 0 ;;
    *)           PARSED_ARGS+=("$1") ;;
  esac
  shift
done
set -- "${PARSED_ARGS[@]}"

# gateway 依赖 subnet；只传 gateway 不传 subnet 时 Docker 会报错，这里提前拦截。
if [[ -z "$LLM_NET_SUBNET" && -n "$LLM_NET_GATEWAY" ]]; then
  echo "错误：指定了 --gateway 但未指定 --subnet，请同时提供 --subnet=..."
  exit 1
fi

# 宿主机端口映射（host_port:container_port）。下方 PUBLIC_PORT 与 HOST_PORT 保持一致，
# 容器日志才能给出容器外可访问的 URL。
# 容器内服务端口与宿主机端口统一为 19004（通过 SERVER_PORT 环境变量传入）。
HOST_PORT=19004
CONTAINER_PORT=19004

# 阻断容器内直连 Claude Code 官方/遥测域名，全部指向本地环回。
# API 请求已通过 ANTHROPIC_BASE_URL 走 llm_net 内的 api_adapter_g_app 代理，不受影响；
# 这里只拦截官网、更新、遥测、托管 MCP 等非必需外联，保证离线部署不泄露数据。
ADD_HOSTS=(
    # Anthropic 核心 API / 站点
    api.anthropic.com
    api-staging.anthropic.com
    anthropic.com
    www.anthropic.com
    claude.ai
    claude.com
    platform.claude.com
    mcp-proxy.anthropic.com
    # 更新 / 下载
    downloads.claude.ai
    # 文档 / 状态 / 支持
    code.claude.com
    docs.anthropic.com
    status.anthropic.com
    status.claude.com
    support.anthropic.com
    support.claude.com
    # 遥测 / 分析
    api.datadoghq.com
    browser-intake-us5-datadoghq.com
    http-intake.logs.us5.datadoghq.com
    mcp.amplitude.com
    mcp.intercom.com
    mcp.sentry.dev
    telemetry.googleapis.com
    # 托管 MCP 集成
    microsoft365.mcp.claude.com
    slack.mcp.claude.com
)

# 探测宿主机局域网 IP，用于容器日志中给出容器外可访问的 URL。
detect_host_ip() {
    local ip
    ip="$(ip route get 1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
    if [ -z "$ip" ]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    fi
    echo "${ip:-localhost}"
}
PUBLIC_HOST="$(detect_host_ip)"

echo 'stop current container'
docker rm -f "$CONTAINER_NAME" 2>/dev/null || true

echo 'ensure network llm_net exists'
CREATE_ARGS=(--driver bridge)
if [[ -n "$LLM_NET_SUBNET" ]]; then
    CREATE_ARGS+=(--subnet="$LLM_NET_SUBNET")
    [[ -n "$LLM_NET_GATEWAY" ]] && CREATE_ARGS+=(--gateway="$LLM_NET_GATEWAY")
fi

if docker network inspect llm_net >/dev/null 2>&1; then
    # 仅当显式指定 subnet 时才校验既有网段是否一致；未指定时直接复用既有网桥。
    if [[ -n "$LLM_NET_SUBNET" ]]; then
        current_subnet=$(docker network inspect llm_net --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' 2>/dev/null)
        if [ "$current_subnet" != "$LLM_NET_SUBNET" ]; then
            echo "错误：检测到 llm_net 网桥 subnet 为 $current_subnet，需要重建为 $LLM_NET_SUBNET"
            echo "请先 docker rm -f 相关容器，然后 docker network rm llm_net，再重新部署"
            exit 1
        fi
    fi
else
    if [[ -n "$LLM_NET_SUBNET" ]]; then
        echo "创建 llm_net 网桥 (driver=bridge, subnet=$LLM_NET_SUBNET)"
    else
        echo "创建 llm_net 网桥 (driver=bridge, 使用 Docker 默认网段)"
    fi
    docker network create "${CREATE_ARGS[@]}" llm_net
fi

echo 'start container'
# 构建 --add-host 参数数组（每个域名同时封 IPv4 和 IPv6）
ADD_HOST_ARGS=()
for d in "${ADD_HOSTS[@]}"; do
    ADD_HOST_ARGS+=(--add-host "$d:127.0.0.1" --add-host "$d:::1")
done

docker run -dit \
    --name "$CONTAINER_NAME" \
    --rm \
    --security-opt seccomp=unconfined \
    --network llm_net \
    "${ADD_HOST_ARGS[@]}" \
    -w /home/rdcli/workspace \
    -e PUBLIC_HOST="$PUBLIC_HOST" \
    -e PUBLIC_PORT="$HOST_PORT" \
    -e SERVER_PORT="$CONTAINER_PORT" \
    -e CONTAINER_NAME="$CONTAINER_NAME" \
    -e ANTHROPIC_BASE_URL=http://api-gate:16001 \
    -e ANTHROPIC_AUTH_TOKEN=sk-12345 \
    -e API_TIMEOUT_MS=600000 \
    -e ANTHROPIC_MODEL=deepseek-v4-pro \
    -e ANTHROPIC_SMALL_FAST_MODEL=deepseek-v4-pro \
    -e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    -e CLAUDE_CODE_ATTRIBUTION_HEADER=0 \
    -e RDCLI_LOG_LEVEL=debug \
    -p ${HOST_PORT}:${CONTAINER_PORT} \
    ${IMAGE_NAME}:${IMAGE_VERSION}

echo "start tail container log"

docker logs -f "$CONTAINER_NAME"

