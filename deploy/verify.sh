#!/usr/bin/env bash
# 部署后验证：容器状态、启动日志、健康检查、Pelorus API 鉴权、端口监听。
# 用法：bash deploy/verify.sh
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"

CONTAINER=wechat-selkies
FAILED=0
pass() { echo "[通过] $*"; }
fail() { echo "[失败] $*"; FAILED=$((FAILED + 1)); }
warn() { echo "[注意] $*"; }
info() { echo "[信息] $*"; }

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "[失败] Docker 不可用，无法执行验证。" >&2
    exit 1
fi
[[ -f .env ]] || { echo "[失败] 缺少 .env" >&2; exit 1; }
# shellcheck disable=SC1091
set -a; . ./.env; set +a
USER_NAME=${CUSTOM_USER:-abc}
PORT_HTTP=${HTTP_PORT:-3000}
PORT_HTTPS=${HTTPS_PORT:-3001}

echo "===== 1. 容器状态 ====="
status=$(docker inspect -f '{{.State.Status}}' "$CONTAINER" 2>/dev/null || echo missing)
health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CONTAINER" 2>/dev/null || echo none)
if [[ $status == running ]]; then pass "容器运行中，健康状态：$health"; else fail "容器状态为 $status"; fi
docker ps --filter "name=$CONTAINER" --format '    {{.Names}}  {{.Status}}  {{.Ports}}'

echo
echo "===== 2. 启动日志 ====="
if docker logs --tail 120 "$CONTAINER" >/tmp/wechat-selkies.log 2>&1; then
    hits=$(grep -Eic 'cannot|failed|fatal|panic|traceback|permission denied|not found' /tmp/wechat-selkies.log || true)
    if [[ ${hits:-0} -eq 0 ]]; then
        pass "最近 120 行日志未发现错误关键字"
    else
        warn "最近 120 行日志命中 $hits 行可疑关键字，请人工确认："
        grep -Ein 'cannot|failed|fatal|panic|traceback|permission denied|not found' /tmp/wechat-selkies.log | tail -10 | sed 's/^/    /'
    fi
    if grep -q 'Set PASSWORD for web access' /tmp/wechat-selkies.log; then
        fail "容器启动时报缺少 PASSWORD（.env 未生效）"
    fi
else
    fail "无法读取容器日志"
fi

echo
echo "===== 3. 健康检查接口 ====="
code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "http://localhost:${PORT_HTTP}/api/health" || true)
info "GET http://localhost:${PORT_HTTP}/api/health -> ${code:-无响应}"
if [[ $code == 200 ]]; then pass "HTTP 健康检查 200"
elif [[ $code == 401 ]]; then pass "HTTP 健康检查可达（401 表示需要 Basic 认证，属正常）"
else warn "健康检查未返回预期状态码，稍后重试或查看日志"; fi

echo
echo "===== 4. Pelorus API 鉴权 ====="
code_anon=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "https://localhost:${PORT_HTTPS}/api/pelorus/desktop" || true)
info "无凭据 GET https://localhost:${PORT_HTTPS}/api/pelorus/desktop -> ${code_anon:-无响应}"
if [[ $code_anon == 401 ]]; then pass "未认证请求被拒绝（401），HTTP Basic 鉴权生效"
elif [[ $code_anon == 200 ]]; then fail "未认证请求返回 200，鉴权未生效"
else warn "返回 ${code_anon:-无响应}（TLS 或端口连通性可能有问题）"; fi

code_auth=$(curl -sk -o /tmp/pelorus-desktop.json -w '%{http_code}' --max-time 10 \
    -u "${USER_NAME}:${PASSWORD:-}" "https://localhost:${PORT_HTTPS}/api/pelorus/desktop" || true)
info "带凭据 GET /api/pelorus/desktop -> ${code_auth:-无响应}"
if [[ $code_auth == 200 ]]; then
    pass "认证通过，已取得桌面窗口列表"
    if command -v python3 >/dev/null 2>&1 && head -c 1 /tmp/pelorus-desktop.json | grep -q '{'; then
        python3 - <<'PY' || true
import json
try:
    d = json.load(open('/tmp/pelorus-desktop.json'))
except Exception:
    raise SystemExit
ws = d.get('windows') or []
print(f"    当前窗口数：{len(ws)}")
for w in ws[:10]:
    print(f"    - id={w.get('id')} app_id={w.get('app_id')} title={w.get('title')}")
PY
    fi
else
    fail "带凭据请求未通过（检查 .env 的 PASSWORD / CUSTOM_USER，或容器尚未就绪）"
fi

echo
echo "===== 5. 端口监听 ====="
if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | grep -E ":(${PORT_HTTP}|${PORT_HTTPS})\b" | sed 's/^/    /' || warn "未看到 ${PORT_HTTP}/${PORT_HTTPS} 监听"
fi

echo
if [[ $FAILED -eq 0 ]]; then
    echo "===== 结果：全部检查通过 ====="
    echo "浏览器打开 https://localhost:${PORT_HTTPS} ，使用 ${USER_NAME} / .env 中的 PASSWORD 登录，然后人工扫码。"
    exit 0
else
    echo "===== 结果：$FAILED 项检查失败，请按上面提示排查 =====" >&2
    exit 1
fi
