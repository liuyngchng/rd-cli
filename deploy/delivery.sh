#!/bin/bash
set -euo pipefail

# ---------------------------------------------------------------------------
# rd-cli — 交付脚本：导出 Docker 镜像 + 打包部署文件
#
# Usage:
#   ./deploy/delivery.sh                 # Version from package.json, fallback "1.0"
#   ./deploy/delivery.sh 1.0.1           # Explicit version (positional)
#   VERSION=1.0.1 ./deploy/delivery.sh   # Via environment variable
#
# 前置条件：已执行 ./deploy/build.sh 构建出对应版本的镜像。
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE_NAME="${IMAGE_NAME:-rd-cli}"

# ── 参数解析 ────────────────────────────────────────────────────
TAG_VERSION=""
for arg in "$@"; do
  case "$arg" in
    -h|--help|help)
      echo "用法: ./deploy/delivery.sh [version]"
      echo "  导出本地已构建的 Docker 镜像为 tar.gz，并打包部署脚本/配置文件。"
      echo "  请先执行 ./deploy/build.sh 构建镜像。"
      exit 0 ;;
    -*) echo "WARNING: 未知参数 '$arg'，已忽略" ;;
    *)  TAG_VERSION="$arg" ;;
  esac
done

# Priority: $VERSION env > positional arg > package.json > "1.0"
if [ -z "$TAG_VERSION" ]; then
  if [ -n "${VERSION:-}" ]; then
    TAG_VERSION="$VERSION"
  else
    PKG_JSON="$PROJECT_ROOT/package.json"
    if [ -f "$PKG_JSON" ]; then
      TAG_VERSION=$(node -e "process.stdout.write(require('$PKG_JSON').version)" 2>/dev/null) || true
    fi
    TAG_VERSION="${TAG_VERSION:-1.0}"
  fi
fi

FULL_TAG="${IMAGE_NAME}:${TAG_VERSION}"

# 校验镜像存在
if ! docker image inspect "$FULL_TAG" >/dev/null 2>&1; then
  echo "ERROR: 镜像 $FULL_TAG 不存在，请先执行 ./deploy/build.sh $TAG_VERSION" >&2
  exit 1
fi

# ---- Export image to tar + tar.gz ----
TAR_BASENAME="${IMAGE_NAME}.${TAG_VERSION}"
TAR_OUT_DIR="$PROJECT_ROOT"
EXPORT_TS="$(date +%Y%m%d%H%M%S)"
TAR_FILE="$TAR_OUT_DIR/${TAR_BASENAME}.${EXPORT_TS}.tar"
TAR_GZ_FILE="${TAR_FILE}.gz"

echo ""
echo "=== 导出 Docker 镜像 ==="
echo "[export] 清理历史 docker image 导出文件 (${IMAGE_NAME}.${TAG_VERSION}.*.tar / .tar.gz)"
find "$TAR_OUT_DIR" -maxdepth 1 -type f \
  \( -name "${IMAGE_NAME}.${TAG_VERSION}.*.tar.gz" -o -name "${IMAGE_NAME}.${TAG_VERSION}.*.tar" \) \
  -delete -print || true

echo "[export] docker save ${FULL_TAG} -> ${TAR_FILE}"
docker save "${FULL_TAG}" -o "$TAR_FILE"
ls -lh "$TAR_FILE"

echo "[export] 生成 tar.gz"
gzip -f "$TAR_FILE"
ls -lh "$TAR_GZ_FILE"

# ---- 打包部署文件（server 部署必需，不含 build.sh/Dockerfile） ----
BUILD_DEPLOY_BASENAME="${IMAGE_NAME}-deploy-config.${TAG_VERSION}"
BUILD_DEPLOY_FILE="$TAR_OUT_DIR/${BUILD_DEPLOY_BASENAME}.${EXPORT_TS}.tar.gz"

echo ""
echo "=== 打包部署文件 ==="
echo "[build-pkg] 清理历史部署包 (${IMAGE_NAME}-deploy-config.*.tar.gz)"
find "$TAR_OUT_DIR" -maxdepth 1 -type f -name "${IMAGE_NAME}-deploy-config.*.tar.gz" -delete -print || true

echo "[build-pkg] tar -czf -> ${BUILD_DEPLOY_FILE}"
tar -czf "$BUILD_DEPLOY_FILE" \
  -C "$PROJECT_ROOT" \
  deploy/deploy.sh \
  deploy/deploy-host.sh \
  package.json
ls -lh "$BUILD_DEPLOY_FILE"

echo ""
echo "============================================"
echo " 交付完成: ${FULL_TAG}"
echo " 镜像归档: ${TAR_GZ_FILE}"
echo " 部署包:   ${BUILD_DEPLOY_FILE}"
echo "============================================"
