#!/usr/bin/env bash
# 一键部署 wechat-selkies 本地测试环境。
# 用法：
#   bash deploy/deploy.sh              # 从源码构建镜像后启动（默认）
#   bash deploy/deploy.sh --pull       # 直接拉取官方预构建镜像启动，不构建
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"

MODE=build
case "${1:-}" in
    --pull) MODE=pull ;;
    "") ;;
    *) echo "未知参数: $1（可用: --pull）" >&2; exit 2 ;;
esac

fail() { echo "[失败] $*" >&2; exit 1; }
info() { echo "[信息] $*"; }
ok() { echo "[通过] $*"; }

# ---------- 1. 前置检查 ----------
command -v docker >/dev/null 2>&1 || fail "未找到 docker 命令。请先安装 Docker Engine：https://docs.docker.com/engine/install/"

if docker compose version >/dev/null 2>&1; then
    COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE=(docker-compose)
else
    fail "未找到 docker compose。请安装 Docker Compose v2 插件（docker compose）或 docker-compose。"
fi
ok "Docker 与 Compose 可用：$("${COMPOSE[@]}" version --short 2>/dev/null | head -1)"

docker info >/dev/null 2>&1 || fail "Docker 守护进程不可达。请确认 dockerd 已启动，且当前用户有访问 /var/run/docker.sock 的权限（可加入 docker 组）。"
ok "Docker 守护进程可访问"

[[ -f .env ]] || fail "缺少 .env。执行：cp deploy/.env.template .env，然后填写 PASSWORD。"

# shellcheck disable=SC1091
set -a; . ./.env; set +a
[[ -n "${PASSWORD:-}" ]] || fail ".env 中 PASSWORD 为空，容器会拒绝启动。"
ok "已读取 .env（PUID=${PUID:-1000} PGID=${PGID:-100} 端口=${HTTP_PORT:-3000}/${HTTPS_PORT:-3001}）"

for p in "${HTTP_PORT:-3000}" "${HTTPS_PORT:-3001}"; do
    if command -v ss >/dev/null 2>&1 && ss -ltn "sport = :$p" 2>/dev/null | grep -q LISTEN; then
        fail "宿主机端口 $p 已被占用。修改 .env 中的 HTTP_PORT/HTTPS_PORT，或释放该端口。"
    fi
done
ok "宿主机端口 ${HTTP_PORT:-3000}/${HTTPS_PORT:-3001} 空闲"

# ---------- 2. 启动 ----------
if [[ $MODE == pull ]]; then
    info "拉取预构建镜像 ghcr.io/nickrunning/wechat-selkies:latest"
    docker pull ghcr.io/nickrunning/wechat-selkies:latest
    # Compose 中镜像名固定为 wechat-selkies:latest，打标签后即可跳过本地构建
    docker tag ghcr.io/nickrunning/wechat-selkies:latest wechat-selkies:latest
    info "以预构建镜像启动（不构建本地镜像）"
    "${COMPOSE[@]}" up -d --no-build
else
    info "从源码构建并启动（首次构建需拉取基础镜像与微信安装包，耗时较长）"
    "${COMPOSE[@]}" up -d --build
fi

# ---------- 3. 等待就绪 ----------
info "等待容器健康检查通过（最长 240 秒）"
ready=0
for _ in $(seq 1 48); do
    state=$(docker inspect -f '{{.State.Status}}' wechat-selkies 2>/dev/null || echo missing)
    if [[ $state == exited || $state == dead ]]; then
        docker logs --tail 40 wechat-selkies >&2 || true
        fail "容器已退出，上面是最近的日志。"
    fi
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' wechat-selkies 2>/dev/null || echo none)
    if [[ $health == healthy ]]; then ready=1; break; fi
    sleep 5
done
if [[ $ready -eq 1 ]]; then ok "容器健康检查通过"; else info "健康检查尚未通过，继续执行验证脚本确认"; fi

# ---------- 4. 访问地址 ----------
hosts=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | head -3 || true)
echo
echo "======== 访问地址 ========"
echo "HTTP : http://localhost:${HTTP_PORT:-3000}"
[[ -n $hosts ]] && for h in $hosts; do echo "        http://$h:${HTTP_PORT:-3000}"; done
echo "HTTPS: https://localhost:${HTTPS_PORT:-3001}   （自签名证书，浏览器需手动信任）"
[[ -n $hosts ]] && for h in $hosts; do echo "        https://$h:${HTTPS_PORT:-3001}"; done
echo "用户名: ${CUSTOM_USER:-abc}   密码: 见 .env 中的 PASSWORD"
echo
echo "下一步：浏览器打开上面的地址 → 进入桌面 → 微信窗口出现二维码 → 用手机微信扫码并在手机确认登录。"
echo "验证脚本：bash deploy/verify.sh"
