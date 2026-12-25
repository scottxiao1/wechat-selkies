# wechat-selkies 本地部署手册（「助理」微信账号）

本手册用于在**具备 Docker 的本地环境**把 wechat-selkies 跑起来，并推进到「助理」微信号可扫码登录的状态。
当前容器环境无法运行 Docker，因此实际部署需在本地执行；本环境已完成所有不依赖 Docker 的准备工作（配置生成、Compose 渲染校验、镜像与下载源可达性核实）。

## 0. 交付内容

| 文件 | 作用 |
| --- | --- |
| `deploy/.env.template` | 环境变量模板，复制为仓库根目录 `.env` 后填写 `PASSWORD` |
| `deploy/deploy.sh` | 一键部署：前置检查 → 构建/拉取 → 启动 → 等待健康 → 打印访问地址 |
| `deploy/verify.sh` | 部署后验证：容器状态、日志、健康接口、Pelorus 鉴权、端口监听 |
| `.env` | 本环境已生成的实际配置（含随机密码），`.gitignore` 已忽略，可直接用于本地 |

未改动任何仓库源码。

## 1. 环境要求

- Docker Engine 20.10+，Docker Compose v2（`docker compose`）
- 建议 2 核 CPU / 4 GB 内存 / 8 GB 可用磁盘（镜像约 3 GB，`config` 卷随聊天记录增长）
- 支持 WebRTC 的浏览器（Chrome / Edge / Firefox / Safari 新版本）
- 宿主机端口 `3000`、`3001` 空闲
- 首次构建需访问：`ghcr.io`（基础镜像）、`dldir1v6.qq.com`（微信 .deb，约 221 MB）、`qqdl.gtimg.cn`（QQ，若启用）
  - 已核实以上域名当前均可达；若内网需代理，请为 Docker 配置 `HTTP_PROXY`/`HTTPS_PROXY`，或设置 `INSTALL_QQ=false` 减少一次外网下载

## 2. 首次部署

```bash
# 1) 进入仓库（已有仓库可跳过）
cd wechat-selkies

# 2) 生成配置文件并设置密码
cp deploy/.env.template .env
#    编辑 .env，必填项：
#      PASSWORD=<你的强密码>        # 留空容器会拒绝启动
#      PUID=1000  PGID=100          # 首次部署用默认值；写入 config 卷的属主由它决定
#      HTTP_PORT=3000  HTTPS_PORT=3001
#      TZ=Asia/Shanghai
#      SELKIES_PELORUS=true         # 外部 Agent 需要，保持开启
#      ENABLE_WECHAT_AUTO_LOGIN=false  # 本阶段人工扫码，必须关闭

# 3) 启动（二选一）
bash deploy/deploy.sh           # 从源码构建（首次约 10-20 分钟，取决于带宽）
bash deploy/deploy.sh --pull    # 直接拉取 ghcr.io/nickrunning/wechat-selkies:latest，最快
```

等价的原始命令（不使用脚本时）：

```bash
docker compose up -d --build    # 源码构建
docker compose pull && docker compose up -d --no-build   # 使用预构建镜像
docker compose logs -f --tail 100   # 观察启动日志
```

## 3. 访问地址与验证

### 访问地址

| 用途 | 地址 |
| --- | --- |
| Web 桌面（推荐） | `https://localhost:3001` 或 `https://<宿主机IP>:3001` |
| 仅 HTTP | `http://localhost:3000` 或 `http://<宿主机IP>:3000` |
| Pelorus API | 上面地址 + `/api/pelorus/` |
| 健康检查 | `http://localhost:3000/api/health` |

登录用户名 `CUSTOM_USER`（默认 `abc`），密码为 `.env` 中的 `PASSWORD`。`3001` 为自签名证书，浏览器首次访问需手动「继续前往」。

### 自动验证

```bash
bash deploy/verify.sh
```

逐项检查并输出结论：容器运行/健康状态、最近日志错误关键字、`/api/health` 状态码、`/api/pelorus/desktop` 在无凭据时应 `401`、带凭据应 `200` 并列出窗口、端口监听。

### 手动验证

```bash
docker compose ps                     # STATUS 应为 Up (healthy)
docker compose logs --tail 100        # 不应出现 "Set PASSWORD for web access" 等致命错误
curl -sk -o /dev/null -w '%{http_code}\n' https://localhost:3001/api/pelorus/desktop   # 期望 401
curl -sk -u abc:<PASSWORD> https://localhost:3001/api/pelorus/desktop | head -c 300    # 期望 200 + JSON
```

## 4. 「助理」账号扫码登录（必须人工完成）

1. 浏览器打开 `https://localhost:3001`，用 `abc` / `.env` 中的 `PASSWORD` 登录（HTTP Basic 弹窗）。
2. 等待桌面加载完成。`AUTO_START_WECHAT=true`，微信窗口会自动出现；若未出现，在桌面空白处右键 → 菜单中选择 **WeChat**。
3. 微信窗口显示二维码。**二维码有时效（约 2 分钟）**，过期后点击窗口内的刷新按钮重新生成。
4. 用**手机微信**（登录「助理」账号的手机）扫描二维码 → 手机上点「登录」/确认。
5. 容器内微信窗口切换到会话列表即登录成功。桌面此时显示「助理」的聊天列表。
6. 用验证脚本确认 API 侧可见：

   ```bash
   bash deploy/verify.sh
   curl -sk -u abc:<PASSWORD> https://localhost:3001/api/pelorus/desktop
   ```

   返回的 `windows` 中应能看到 `app_id`/`title` 为微信的窗口及其数字 `id`。

注意事项：

- 登录态保存在挂载卷 `./config` 中，`docker compose restart/up` 后无需重新扫码；`docker compose down -v` 或删除 `config` 目录会导致需重新扫码。
- 请勿开启 `ENABLE_WECHAT_AUTO_LOGIN` 于本阶段：该功能用于已登录账号在重启后的自动重登，会干扰人工扫码调试。
- 扫码必须由账号持有者本人完成；任何自动化流程都不应代替用户扫码或绕过扫码验证。

## 5. Pelorus API（供后续 Agent 应用接入）

- 鉴权：与 Web 相同的 **HTTP Basic**，用户名 `CUSTOM_USER`（默认 `abc`），密码 `PASSWORD`；由 `SELKIES_PELORUS=true` 开启。
- 常用端点（相对 `/api/pelorus/`）：
  - `GET desktop` — 列出窗口，含 `id` / `app_id` / `title`
  - `GET window/{id}/tree` — 读取该窗口的无障碍树，用于定位控件与读取可见消息
- 自签名证书下 `curl` 需加 `-k`；生产环境建议放到反向代理后使用正式证书。
- 若通过反向代理访问后桌面连不上且日志出现 `disallowed Origin`，在 Compose 的 `environment` 中增加 `SELKIES_ALLOWED_ORIGINS=https://你的域名`。

## 6. 升级与回滚

```bash
# 升级：保留原 .env 与 ./config，仅换镜像
docker compose pull && docker compose up -d --no-build

# 回滚：指定之前记录的镜像标签/摘要
docker compose down
docker tag ghcr.io/nickrunning/wechat-selkies:<旧标签> wechat-selkies:latest
docker compose up -d --no-build
```

升级前先 `cp -a config config.bak.$(date +%F)` 备份，备份需保留数字属主与权限（用 `cp -a` 或 `tar`）。
`PUID`/`PGID` 必须在升级后保持不变，否则 `config` 卷内文件会出现权限问题。

## 7. 遗留问题

1. 本环境无法实际启动容器，`docker compose up` 之后的行为（健康检查、扫码界面）尚未在真实容器中验证，需在本地跑完后补一次 `verify.sh` 结果。
2. 尚未验证微信客户端在容器内的实际版本与二维码渲染；首次启动后请记录 `docker compose logs` 与微信版本号（Dockerfile 拉取的是 `WeChatLinux_x86_64.deb` 最新稳定包，本次核实其大小 231 MB、更新时间 2026-11-20）。
3. 容量评估未做：单账号测试环境建议 2 核 / 4 GB / 8 GB 磁盘；正式上线若多账号并发，需按「每账号一容器 + 独立 config 卷」重新评估内存与 WebRTC 带宽。
4. 反向代理 / HTTPS 正式证书、访问控制（公网暴露需额外鉴权层）未配置，当前仅适合内网或本机测试。
5. 备份策略未落地，仅给出人工 `cp -a` 方案。
