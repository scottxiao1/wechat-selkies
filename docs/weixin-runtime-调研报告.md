# `ninehills/weixin-runtime` 调研与「AI 微信」方案正面对比

> 调研对象：https://github.com/ninehills/weixin-runtime
> 调研快照：`main` @ `a4c139d`（2026-12-22 00:33 +0800），全文引用均以该 commit 为准
> 对比基线：本仓库（wechat-selkies + Selkies + Pelorus）@ `cbf9b69`
> 结论：**融合（选择性吸收代码与设计），不整体替换，也不是仅借鉴**

---

## 0. 结论先行

| 判断项 | 结论 |
| --- | --- |
| 它是什么 | **同一上游的超集**：把 wechat-selkies（UI 自动化）与 wx-cli（本地 SQLCipher 库离线读取）合并进一个镜像，外加一个 Rust 统一网关（Basic/Bearer 鉴权 + MCP + `/skill`） |
| 是不是"协议接入" | **不是**。没有 hook 收发、没有网页协议、没有逆向通信协议；**发送仍然只能走官方客户端界面**（Pelorus `ui_tool`），30 个 MCP 工具里**没有任何 send 类工具** |
| 平台 | 与基线完全一致：Linux 容器（AMD64/ARM64），Mac 上仍是 Docker 里跑 Linux；微信 `.deb` 版本同为 `4.1.13.29` |
| 对我们的核心增量 | 一条**低成本、可精确到 wxid 的消息读取通道**（历史/搜索/未读/增量/群成员/朋友圈/文件），可把"2.5 秒轮询前台控件树"换成"轮询本地库" |
| 对我们的核心冲突 | 它把 `ui_tool`（click/type/key）**直接暴露给模型**，且 `/mcp` 单 Bearer 全权、`/skill` 无鉴权——与"界面原语不暴露给模型""只有本人 @ 才进模型"两条安全边界正面冲突 |
| 建议 | 读取层替换（vendor `wx-cli` + `ptracer_any.c`）＋ 发送层与规则层保留 ＋ 网关形态部分借鉴；**不把整镜像作为生产基座**，`/mcp` 不直接给模型 |

一句话：**它解决了我们最贵的那部分（读），但拆掉了我们最在意的那部分（边界控制）。**

---

## 1. 调研方法与事实依据

- 完整克隆并逐文件阅读：`Dockerfile`、`docker-compose.yml`、`.env.example`、`README.md`、`USER_TEST.md`、`skills/weixin-runtime/SKILL.md`、`gateway/`（10 个文件，约 3.3k 行）、`wx-cli/`（约 1.76 万行）、`csrc/ptracer_any.c`、`root/`（与基线逐行 diff）。
- 与基线做文件级 diff：`root/` 目录**几乎逐行同源**，`versions/upstream.env` **完全相同**（微信 `4.1.13.29`、QQ `3.2.32-51802`）。
- 元数据取自 GitHub 页面与 shields 端点（API 限流，故用页面/scraped 值）。
- 未在真实登录实例上运行（遵守"只调研、不部署"约束），所有推断均标注了【需 PoC 验证】。

---

## 2. 形态判定：三层混合，不是协议接入

| 层 | 实现 | 说明 |
| --- | --- | --- |
| 桌面层 | Selkies WebRTC + 内网 `18080` + Pelorus | 与基线同一套，仅改为"只绑 127.0.0.1，由网关对外" |
| **读** | `wx-cli`：SQLCipher 在线只读打开本地库 | 新增能力，**这是全部价值所在** |
| **写** | Pelorus `ui_tool`（click/type/key/screenshot/launch） | 与基线等价，**没有第二种写通道** |

证据：

- 读只读：`wx-cli/src/crypto/sqlcipher.rs:21-24` 使用 `SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NO_MUTEX`；`wx-cli/src/attachment/resolver.rs:54-56` 同样只读。全仓库 `INSERT/UPDATE/DELETE` 仅出现在 `#[cfg(test)]` 测试块（如 `daemon/query.rs:2736+`），**生产路径不写微信库**。
- 写仍靠界面：`gateway/src/mcp/tools.rs:14-491` 的 30 个工具定义中，`ui_*` 只有 `ui_desktop / ui_window_tree / ui_window_outline / ui_window_action / ui_tools / ui_tool`，**无 send/发送封装**；发送流程写在 `skills/weixin-runtime/SKILL.md:151-157`（"定位会话 → 核对标题 → 输入回读 → 发送后核实"），由模型自行编排。
- 需要"客户端 hook"吗：不需要改微信二进制，但**向微信进程注入了一个 20 行的 `LD_PRELOAD` 库**（`csrc/ptracer_any.c:12-20`，`prctl(PR_SET_DUMPABLE/PR_SET_PTRACER_ANY)`），目的是让同 UID 的 `wx init` 在 `yama.ptrace_scope=1` 下能读 `/proc/<pid>/mem`。这是**进程注入 + 内存读取**，属于新增合规灰区（见 §6.5）。
- 依赖闭源/授权组件：无商业 SDK；依赖官方微信 `.deb`（闭源）、Selkies/Pelorus 基础镜像、`rusqlite` + `bundled-sqlcipher-vendored-openssl`。**注意**：`wx-cli` 的真实上游 `botiverse/wx-cli` 仓库**已转为 private**（`ninehills/wx-cli-again` README 明示），公开可得的只有快照。

---

## 3. 体系构成

### 3.1 组件

| 组件 | 位置 | 职责 |
| --- | --- | --- |
| `weixin-gateway` | `gateway/`（Rust，3.3k 行，MIT） | 同端口反代：`/`+WS+`/api/pelorus/*` 走 Basic（任意用户名 + 密码=TOKEN）；`/mcp` 走 Bearer；`/skill` 无鉴权；HTTP 3000 / HTTPS 3001（自签） |
| `wx` CLI + `wx-daemon` | `wx-cli/`（Rust，1.76 万行，Apache-2.0） | 密钥提取、SQLCipher 只读查询、mtime 感知解密缓存、按会话分片的 `shard-meta` 路由、Unix socket NDJSON IPC |
| `libptracer_any.so` | `csrc/` + `root/scripts/wechat/wechat-start.sh:3-10` | 让同 UID 进程可读微信内存（取库密钥） |
| Selkies/Pelorus | 基础镜像 `main-ubuntu26.04` | 桌面串流与无障碍树操作（与基线一致） |
| s6 服务 | `root/etc/service/weixin-gateway/run` | 网关守护；`root/etc/selkies-entrypoint.sh:45` 把 Selkies 钉在 `127.0.0.1:18080` 且关闭其自带 Basic Auth |

### 3.2 通信协议

| 链路 | 协议 | 细节 |
| --- | --- | --- |
| 浏览器 ↔ 网关 | HTTP/1.1 + WebSocket 升级透传 | `gateway/src/proxy.rs:29-120`，剥离 hop-by-hop 与 `Authorization` 后再转发，补 `X-Forwarded-*` |
| 网关 ↔ Selkies | HTTP/1.1 环回 | 固定 `127.0.0.1:18080`，Selkies 侧 `--enable-basic-auth=false` |
| Agent ↔ 网关 | **MCP Streamable HTTP（JSON-RPC 2.0）** | `gateway/src/mcp/mod.rs:15-16` 支持 `2025-06-18 / 2025-03-26 / 2024-11-05`；**无 `Mcp-Session-Id`、无 SSE 推流**，纯请求-响应 JSON；支持 batch 与 notifications（202） |
| gateway ↔ wx | 子进程 + Unix socket | `wx_runner.rs` 起子进程；`wx-cli/src/daemon/server.rs` 的 socket 权限 `0600`，单实例锁 |
| 鉴权 | Basic（任意用户名/密码=token）+ Bearer | `gateway/src/auth.rs` 用 `subtle::ConstantTimeEq` 常量时间比较；token 由入口脚本 `python3 secrets.token_urlsafe(32)` 生成，`0600` 落在 `/config/token`（`root/wechat-container-start` 内联脚本） |

### 3.3 消息与事件模型

- **不是事件流，是拉取**：没有推送/订阅。`wx_new_messages` 依赖**进程外游标文件** `~/.wx-cli/last_check.json`（`wx-cli/src/cli/new_messages.rs:6-40`），语义是"每个会话的 last_timestamp 快照 → 返回增量 + 新快照"。`wx watch` 是 CLI 侧轮询（`cli/watch.rs:69-97`，最小 200ms）。
- **一致性设计**比较讲究：`daemon/cache.rs:31-59` 定义四级延迟档位 `Online`（直接 SQLCipher 在线读）/ `CacheHit`（~0ms）/ `WalIncremental`（<10s，只增量 apply WAL）/ `FullDecrypt`（大库可达 ~120s）；`daemon/shard_meta.rs:1-40` 按 `Msg_<md5>` 表记录 min/max 时间窗，避免为窄时间窗解密全部分片，并**显式把 `-wal` 的 mtime 纳入新鲜度判断**（注释里写了"只看主库 mtime 会误判、导致跳过分片查不到消息"）。
- **完整性自检**：返回体带 `meta.status`，取值 `ok / possibly_stale / possibly_stale_unknown_shards`，未知分片缺密钥时会明确提示 `wx_init(force=true)`。
- **不支持**：离线解码 Linux 微信 4.1 的 V2 `.dat` 图片（`USER_TEST.md:253` 明确记录，需退回 `ui_tool(screenshot)`）。

### 3.4 多账号

- **单账号**。`config.rs:249-330` 的 `detect_db_dir_impl()` 在多个 `xwechat_files/<wxid>/db_storage` 中**按 `.db` 最新 mtime 挑一个**，不做多账号并行；一个容器一套 `/config`、一个 token、一个 daemon。
- 对我们的场景（单助理号）足够；若要"一容器多号"需要自行改造，不建议。

### 3.5 部署与运维

- 端口：`3000`(HTTP) / `3001`(HTTPS 自签或自带证书)，内部 `18080`；健康检查同时探 `/api/health` 与 `/skill`（`Dockerfile:168-171`）。
- 卷：`$HOME/.config/weixin-runtime` → `/config`，`.../files` → `/config/files`（并软链到 `/config/Desktop/files`）。
- 首次使用多一步：登录后必须 `wx_init`（或 MCP `wx_init`）取密钥，否则 `wx_*` 全部不可用；冷分片缺密钥时还要"在界面里点开对应聊天"再 `wx_init(force=true)`（`SKILL.md:50-56`）。**这一步是新增的运维动作，也是新的单点故障。**
- CI：仅 `.github/workflows/docker.yml`（`cargo test` + `docker compose config` + 双架构原生构建）。**基线里的 `detect-upstream.yml`（上游 deb 版本自动检测）、`test-volume-migration.sh`（卷迁移回归）、issue 模板全部缺失**。
- 磁盘：解密产物落在 `/config/.wx-cli/cache/<hash>.db`（`config.rs:199-201`，路径确定性生成见 `cache.rs:297`）。清理只发生在**密钥换代**时（`cache.rs:207-236` 的 `replace_keys` 会删旧产物），**没有容量配额、也没有按时间/大小的定时 GC**；大库场景会显著放大 `/config` 占用。

---

## 4. 成熟度与可持续性

| 指标 | 数值（2026-12-25） | 解读 |
| --- | --- | --- |
| 提交数 | **4**（`0aa93b9` 21 日初始合并 → `a4c139d` 22 日补 4 个工具） | 一次性大提交 + 3 个补丁，几乎没有演进历史 |
| 作者 | 单人（Tao Yang / ninehills） | 单点；此人同时维护 `wechat-selkies` 的下游副本 `ninehills/wechat-selkies`（0 star / 2 fork），并非 `nickrunning/wechat-selkies` 主仓 |
| Star | 90（基线上游 `nickrunning/wechat-selkies` 为 **5.3k**） | 生态验证远低于基线 |
| Issue / PR | issues 查询无结果（0） | 没有真实用户反馈闭环，也意味着**没有踩坑记录可参考** |
| Tag / Release | 无 | 无版本号、无变更日志，只能锁 commit |
| 最近提交 | 2026-12-22 | 距今 3 天，处于"刚发布"状态 |
| 许可证 | 根目录 MIT（继承自 wechat-selkies，`Copyright (c) 2025 Nick007`）；`wx-cli/` Apache-2.0（`Cargo.toml`） | 法律上可用；但 `gateway/` 新增代码未单独标注版权头，商用前需补 NOTICE |
| 上游可用性 | `wx-cli` 真实上游 `botiverse/wx-cli` **private**；公开镜像 `ninehills/wx-cli-again` 仅 **1 star** | **这是最大的可持续性风险**：只能 vendor 快照自养，无法跟随上游修 bug |
| 文档自洽性 | 工具数前后不一：矩阵写"30 个"（`USER_TEST.md:31`），实测记录写 `tools/list (26)`（`USER_TEST.md:246`）；代码实际为 30（`tools.rs:14-491`） | 说明测试记录与代码未对齐，属于"刚发布"状态的典型迹象 |

**封号/协议风险判断**：全链路本地——不解协议、不发伪造包、不改微信二进制、发送走官方客户端。因此"因协议异常被风控"的概率与基线同量级（低）。新增的是两类灰区：①向客户端进程 `LD_PRELOAD` 注入并设置 `PR_SET_PTRACER_ANY`；②离线解密本地库（可能触及《微信软件许可及服务协议》中关于反向工程的条款）。**服务端无感知，技术上不会因此"必然封号"，但合规解释面变宽**；一旦微信加入反调试/`seccomp`/Yama 收紧，表现是**功能失效**而非封号——这点对内部测试是可接受的失败模式。

---

## 5. 与基线逐项对比

> 基线 = 官方客户端 + Selkies + Pelorus，规则判定由我们自研编排层完成；weixin-runtime = 基线 + `wx-cli` 读通道 + 统一网关/MCP。

### 5.1 能力覆盖

| 能力 | 基线 | weixin-runtime | 判断 |
| --- | --- | --- | --- |
| 读消息 | 只能读**当前前台窗口可见区**的 AT-SPI 树；不滚屏就只能看一屏 | 全量历史、跨分片、时间/类型过滤、FTS 搜索、跨会话时间线、统计、导出 | **全面超越** |
| 增量/未读 | 靠控件树差异推断，易漏（切窗、折叠、置底） | `wx_unread` / `wx_new_messages`（游标快照） | **超越** |
| 发送者身份 | 只能从界面文本推断昵称，**重名即不可靠** | `sender_username`（wxid 级）+ 群昵称/备注（`daemon/query.rs:2198-2215`） | **超越**，直接决定"只认本人 @"能否做硬 |
| 群成员/群昵称 | 需进群设置页点开 | `wx_members` 结构化（含 `is_owner`） | 超越 |
| 朋友圈/公众号/收藏 | 需界面操作 | `wx_sns_*` / `wx_biz_articles` / `wx_favorites` | 超越（但仅限本地已缓存） |
| 图片/文件 | 只能截图看 | 图片附件 `wx_attachments`（Linux V2 不解码）+ 双向文件互传 | 部分超越 |
| 发送 | Pelorus click/type/key + 我们自研确定性流程 | 同样是 `ui_tool`，**由模型自己编排** | **等价甚至更弱**（无确定性封装） |
| 触达方式 | 裸 HTTP（`/api/pelorus/*`） | MCP（Cursor/Claude Code/Codex 可直连）+ `/skill` 自解释 | 生态接入更好，但与我们的编排层定位重叠 |

### 5.2 稳定性与抗升级

| 维度 | 基线 | weixin-runtime |
| --- | --- | --- |
| 读的失效面 | 微信 UI 改版（控件名/层级/虚拟列表）；窗口必须前台 | 微信 **DB schema、分片命名、SQLCipher 参数、密钥混淆方式**（已在 4.1+ 适配过一次 XOR 混淆，见 `scanner/mod.rs:396-431`） |
| 读的降级 | 无（坏了就是坏了） | 四级缓存档位 + `meta.status` 自检；文档自述"WAL 写入竞争偶发 `解密缓存 sqlite_master 探测失败`，等 1–2 秒重试"（`SKILL.md:72`） |
| 首次成本 | 无 | 冷启动全量解密**可达 ~120s**（`cli/transport.rs:14-16` 把 daemon 启动超时从 15s 调到 120s 就是为此） |
| 写的失效面 | 完全相同（同一 Pelorus 路径、同一套坐标/缩放坑） | 相同 |
| 抗升级自动化 | **基线更强**：`detect-upstream.yml` 定时检测官方 deb 版本并触发重建；`test-volume-migration.sh` 做卷迁移回归 | 只有 `docker.yml`，无版本检测、无迁移回归 |
| 版本锁定 | `4.1.13.29` | 同为 `4.1.13.29`（`versions/upstream.env` 完全一致） |

结论：**读的稳定性是"换了一种依赖"而非"更稳"**；写完全等同；流程层面的抗升级能力基线更强。

### 5.3 部署复杂度

| 维度 | 基线 | weixin-runtime |
| --- | --- | --- |
| 容器数 | 1 | 1（但内部多一个 s6 网关服务 + 一个按需拉起的 daemon） |
| 端口 | 3000/3001 直连 Selkies | 3000/3001 → 网关 → 18080 Selkies |
| 密码 | `.env` 里 `PASSWORD` | 首次启动自动生成 43 位 token（`0600`），也可 `TOKEN/TOKEN_FILE` 覆盖 |
| 初始化步骤 | 扫码登录即可 | 扫码登录 **+ `wx_init` 取密钥**（冷分片还要点开对应聊天再 force 一次） |
| 平台耦合 | 无 | 依赖同 UID 读 `/proc/<pid>/mem`；需要 `LD_PRELOAD` 生效；`yama.ptrace_scope>=2` 时官方建议 `cap_add: SYS_PTRACE`（compose 注释里写了） |
| 失败可诊断性 | 中 | 较好（`wx_doctor` / `wx_key_list` / `meta.status`） |

判断：**略复杂一档，且多了一个"密钥初始化"的运维前置**。在用户 Mac（Docker Desktop / OrbStack）上 `ptrace_scope` 一般为 1，理论上可用，但【需 PoC 验证】。

### 5.4 合规与封号风险

| 维度 | 基线 | weixin-runtime |
| --- | --- | --- |
| 协议接入 | 无 | 无 |
| 客户端修改 | 无 | **`LD_PRELOAD` 注入 + `PR_SET_PTRACER_ANY`**（`csrc/ptracer_any.c:17-20`） |
| 内存读取 | 无 | 有（`/proc/<pid>/mem`，`scanner/linux.rs:79-163`） |
| 本地库解密 | 无 | 有（只读） |
| 服务端可见性 | 无 | 无（全部本地） |
| 失败模式 | 界面改版 → 功能异常 | 密钥/schema 变更 → 读功能失效（可回退 UI） |
| 综合 | 极低 | **低–中**：技术上不构成必封，但反向工程条款的解释空间变大；内部测试可接受，**不建议对外商用** |

### 5.5 维护成本

| 维度 | 基线 | weixin-runtime |
| --- | --- | --- |
| 自有代码量 | `root/` 脚本 + Dockerfile（千行级 shell/python） | 追加 **~2.1 万行 Rust**（wx-cli 1.76 万 + gateway 0.33 万） |
| 上游可跟随性 | 好（nickrunning/wechat-selkies 5.3k star，活跃） | `wx-cli` 上游 **private**，只能 vendor 自养 |
| 需要跟踪的变更 | 微信 UI / Selkies 版本 | 追加：微信 DB schema、密钥混淆、分片策略、SQLCipher 参数 |
| CI 与回归 | 版本自动检测 + 卷迁移测试 + issue 治理 | 仅 `cargo test` + compose 校验 |

判断：**维护面扩大约一个数量级**，且其中一块（wx-cli）没有可跟随的公开上游。

### 5.6 接入"只认本人 @"与工具框架的改造成本

| 待接入点 | 改造成本 | 说明 |
| --- | --- | --- |
| 触发判定（本人 @） | **中**，但收益最大 | 它给了 `sender_username`（wxid 级）→ 可以把"是不是本人"做成**硬判定**（白名单 wxid 精确匹配），不再依赖昵称文本。但**没有结构化 `atusers` 字段**（全仓库 grep 无 `atuser/mention`），@ 仍要从 `content` 文本判断（`fmt_content` 会剥掉 `"发送者:\n"` 前缀，`daemon/query.rs:2351-2376`）→【需 PoC 验证】`@昵称` 的实际形态（含 `\u2005`、@所有人、引用回复、图片消息附带 @） |
| 前台常驻 2.5s 轮询 | **可删**（若 PoC 通过） | DB 是"全量落库"，不要求目标群在前台；这是对现有架构最大的一处简化 |
| 界面原语不暴露给模型 | **需自建边界** | 它的 `/mcp` 会**直接**把 `ui_tool` 交给模型（`tools.rs:478-490`），且单 Bearer 即可调用。我们必须在自己编排层持有 token、只把裁剪后的工具暴露给模型，**不能把 `/mcp` 端点直接给模型** |
| dry-run / 私聊确认 / 命令白名单 | **自建**（它没有） | 它只有"SKILL.md 里的文字纪律"（`SKILL.md:151-157`），没有代码级闸门 |
| Provider 抽象 / 任务理解 / 进度提示 / 工具框架 | **自建**（它没有 LLM 概念） | 它止步于"工具提供方"，不管编排 |
| 部署形态（鉴权/端口） | **低**，可直接借鉴 | Basic(任意用户名)+Bearer 双轨、token 自动生成、`/skill` 自解释、文件互传目录 |

---

## 6. 建议：融合（选择性吸收），分四种处置

### 6.1 要替换的（Replace）

1. **读通道**：`AT-SPI 前台控件树轮询` → `wx-daemon` 只读 DB 查询。
   - 引入方式二选一（建议 A）：
     - **A. 同容器 sidecar 服务**：把 `wx-cli/` 与 `csrc/ptracer_any.c` vendor 进我们仓库，作为 s6 服务常驻；
     - B. 独立 sidecar 容器共享 `/config` 卷（隔离更好，但要处理 UID 与 socket 跨容器）。
   - 保留 `UI 读` 作为**降级通道**：由 `ReadChannel` 接口切换（`db` / `ui` / `auto`），密钥或 schema 失效时自动退回基线行为。
2. **密钥获取**：采用 `libptracer_any.so` + `LD_PRELOAD`（`csrc/ptracer_any.c` + `root/scripts/wechat/wechat-start.sh:3-10` 的写法）。

### 6.2 要保留的（Keep）

- **Pelorus 确定性发送**：click/type/key + 发送前回读 + 发送后核实，**界面原语只在我们的代码里，不进模型上下文**。
- **规则层**：`owner wxid 白名单` + `@ 前缀` + `排除 @所有人/引用` + 触发去重（同一 message_id 只处理一次）。
- **三档放行**：全量 dry-run → 私聊确认 → 命令白名单自动发送。
- **模型 Provider 抽象、任务理解、工具框架、进度提示**。
- **我们的 Dockerfile 与 CI**（`detect-upstream.yml`、卷迁移回归、issue 模板）——这是基线比它强的地方，不要因为引入 Rust 组件而丢掉。

### 6.3 要借鉴的（Borrow）

- `SKILL.md` 的工程经验（`skills/weixin-runtime/SKILL.md:134-149`）：HiDPI `scale` 坐标换算、`Escape` 会把 Linux 微信主窗口藏进托盘、`launch` 恢复、`failed` 字段要看、V2 图片只能截图。
- `SKILL.md:151-157` 的**发送安全五步**（起草→定位→核对标题与草稿→输入回读→发送后核实），直接写进我们的确定性发送代码与注释。
- 网关形态：单端口收敛 + Basic/Bearer 双轨 + token 自动生成 `0600` + `/skill` 自解释 + `/config/files` 互传（`SELKIES_FILE_MANAGER_PATH`）。
- 性能思路（即使自研也值得抄）：mtime 感知缓存、`shard-meta` 按表记录时间窗、**WAL mtime 必须纳入新鲜度判断**。

### 6.4 不采用的（Reject）

1. **不把 `weixin-runtime` 整镜像作为生产基座**：4 天 4 提交、单人、0 issue、无 release、无版本检测与迁移测试；而我们真正的差异化（规则与安全边界）本就不在镜像层。
2. **不把完整 `/mcp`（30 工具含 `ui_tool`）交给模型**：这等于把"模型不能点界面"的约束删掉。
3. **不对外暴露无鉴权的 `/skill`**：它虽不含 token，但会把部署形态、工具清单、端口策略完整暴露。
4. **不使用"单 Bearer 全权 token"**：一个 token 同时能发消息、读全部历史、下载文件，超出我们"只读上下文 + 受控发送"的最小权限原则。

### 6.5 落地次序与验收门（不设时间，只设门禁）

| 阶段 | 内容 | 通过标准（Go/No-Go） |
| --- | --- | --- |
| **S0 PoC**（不改主链路，临时容器验证） | 见 §7 的 5 项 | 5 项全过 → 进入 S1；①或③失败 → 降级为"仅借鉴" |
| **S1 读通道抽象** | 新增 `ReadChannel`（`db`/`ui`/`auto`），默认 `auto` | 同一群同一时间窗，DB 与 UI 两条通道内容一致率 ≥ 99%；DB 故障时 5s 内自动回退 UI |
| **S2 触发硬化** | owner wxid 精确匹配 + `@` 规则 + 去重 + 排除 @所有人 | 回放历史消息 1000 条，误触发 0、漏触发 0（对照人工标注） |
| **S3 灰度** | dry-run → 私聊确认 → 命令白名单 | 连续 72h 无重复发送、无错发；每条发送都有"发送后核实"证据 |

### 6.6 如果坚持要"整体替换"，前置条件

必须同时满足，否则不建议：① 上游出 release 并恢复 issue 响应；② 其 `/mcp` 支持**工具级白名单/权限**（目前没有）；③ 补齐 `detect-upstream` + 卷迁移回归；④ 通过 24h soak（含 WAL 并发错误率与 `/config` 磁盘增长）；⑤ 我们的编排层只依赖 `wx_*` 只读工具，不依赖 `ui_*`。

---

## 7. 未验证项（PoC 清单，必须先做）

1. **密钥可提取性**：用户 Mac（Docker Desktop / OrbStack，`yama.ptrace_scope` 通常为 1）下，容器内 `wx init` 能否拿到 `session.db` 与**全部分片**密钥；冷分片补齐路径是否可用。【最高优先级】
2. **"未打开会话"的落库时效**：目标群**不在前台**时，新消息是否即时进 `message_N.db`；`wx_new_messages` 相对消息到达的 P95 延迟，是否满足原先 2.5s 轮询的时效目标。
3. **群 @ 的真实形态**：`@昵称` 是否带 `\u2005`、@所有人如何处理、引用回复/图片消息能否带 @、`sender_username` 是否 100% 有值（退回 `content.split(":\n")` 的分支是否会误判）。
4. **长稳压测**：24h、秒级轮询 + 微信持续写 WAL 下的错误率（重点统计 `解密缓存 sqlite_master 探测失败`）、首次全量解密耗时、`/config/.wx-cli/cache` 磁盘增长（无 GC）。
5. **IO 干扰**：全量解密期间是否影响微信正常收发（是否抢占文件锁/大量顺序读）。

任一项失败时的**最小可用降级**：读取仍走 UI 前台轮询，仅把 DB 通道用于**发送后核实**与**上下文补全**（低风险、高收益），其余方案不变。

---

## 8. 风险清单与缓解

| # | 风险 | 影响 | 缓解 |
| --- | --- | --- | --- |
| R1 | 上游单点（4 提交/单人/0 issue/无 release） | 断更即无人修 | vendor + 锁 `a4c139d`，不追 `main`；在我们仓库建自维护分支 |
| R2 | `wx-cli` 真实上游 private | 无法跟随修复 | 视为自研组件纳入代码评审；关键路径写单测 |
| R3 | 微信升级破坏 DB schema/密钥混淆 | 读功能失效 | `ReadChannel` 开关回退 UI；CI 在微信版本变更时自动跑 `wx doctor` |
| R4 | `LD_PRELOAD` + 内存读取的合规争议 | 合规解释面变宽 | 仅内部测试、不上量、不对外；与账号持有人书面约定 |
| R5 | `/config` 解密缓存无配额 | 磁盘膨胀 | 挂载配额 + 定时清理 + 监控 |
| R6 | 单 Bearer 全权 token | 越权（模型可发消息/读全量） | token 只在编排层；模型侧只暴露裁剪工具 |
| R7 | MCP 无 session/SSE/审计 | 排障与合规留痕不足 | 审计日志放在编排层（谁触发、读了什么、发了什么、核验结果） |
| R8 | `wx_new_messages` 游标是全局文件 | 多消费者互相踩游标 | 编排层自持游标（用 `wx_history(since=last_ts)`），不共用 `last_check.json` |

---

## 9. 附录：关键代码位置索引

均以 commit `a4c139d` 为准（`https://github.com/ninehills/weixin-runtime/blob/a4c139d/...`）。

| 主题 | 位置 |
| --- | --- |
| 30 个工具定义（无 send） | `gateway/src/mcp/tools.rs:14-491`；`ui_*` 在 `:418-491` |
| 工具分发 | `gateway/src/mcp/tools.rs:503-810` |
| 路由与三套鉴权 | `gateway/src/main.rs:204-269`（`/skill` 无鉴权 `:213-215`；`/mcp` Bearer `:218-252`；其余 Basic `:256-266`） |
| 常量时间比较 / Basic 任意用户名 | `gateway/src/auth.rs:8-60` |
| MCP 协议版本与 JSON-RPC 处理 | `gateway/src/mcp/mod.rs:15-16, 100-230`（无 session、无 SSE） |
| WebSocket 反代 | `gateway/src/proxy.rs:29-120` |
| token 解析优先级 | `gateway/src/config.rs:139-180` |
| Selkies 钉环回 + 关自带 Basic | `root/etc/selkies-entrypoint.sh:45`；`root/wechat-container-start`（`unset PASSWORD...` 段） |
| 网关 s6 服务 | `root/etc/service/weixin-gateway/run` |
| 微信启动注入 ptracer | `root/scripts/wechat/wechat-start.sh:3-10`；`csrc/ptracer_any.c:12-20` |
| 只读打开 SQLCipher | `wx-cli/src/crypto/sqlcipher.rs:21-24`；`wx-cli/src/attachment/resolver.rs:54-56` |
| Linux 内存密钥扫描 | `wx-cli/src/scanner/linux.rs:79-163` |
| 缓存四级档位 | `wx-cli/src/daemon/cache.rs:31-59` |
| 分片时间元数据（含 WAL mtime） | `wx-cli/src/daemon/shard_meta.rs:1-40` |
| 会话/未读 SQL | `wx-cli/src/daemon/query.rs:290-371` |
| 历史消息字段与发送者解析 | `wx-cli/src/daemon/query.rs:1543-1600`；`sender_username` `:2175-2196`；`add_sender_identity` `:2198-2215` |
| 正文渲染（剥"发送者:\\n"） | `wx-cli/src/daemon/query.rs:2351-2376` |
| 增量游标文件 | `wx-cli/src/cli/new_messages.rs:6-40`；`wx-cli/src/cli/watch.rs:69-97` |
| daemon 启动超时 120s | `wx-cli/src/cli/transport.rs:14-16` |
| IPC socket 0600 | `wx-cli/src/daemon/server.rs:20-45` |
| 解密缓存目录（仅换代清理，无配额） | `wx-cli/src/config.rs:199-201`；`wx-cli/src/daemon/cache.rs:207-236, 297` |
| 发送安全流程（文档级） | `skills/weixin-runtime/SKILL.md:151-157` |
| HiDPI / Escape 陷阱 | `skills/weixin-runtime/SKILL.md:134-149` |
| Linux V2 图片不支持 | `USER_TEST.md:253`；`SKILL.md:75` |
| 部署与卷 | `docker-compose.yml`；`Dockerfile:114-171` |

---

## 10. 补充调研（2026-12-25）：`ninehills/wx-cli-again` 能否替代 vendor 快照

> 新增对象：https://github.com/ninehills/wx-cli-again（fork，HEAD `8999a6d`）
> 顺藤摸到的上游真身：https://github.com/jackwener/wx-cli-again（HEAD `01f71f8`，tag `v0.6.4`）
> 对比基准：本报告 §3 中 weixin-runtime 里 vendor 的 `wx-cli/`（weixin-runtime `a4c139d`）
> 全部结论基于 `git clone` + `diff -r` + 源码阅读；未运行、未部署。

### 10.1 三个层次的同一份代码（结论）

| 层次 | 仓库 | 状态 | 与本报告 vendor 快照的关系 |
| --- | --- | --- | --- |
| 前身 | `jackwener/wx-cli` | **HTTP 451，DMCA 下架**（"Repository unavailable due to DMCA takedown…The notice has been publicly posted"） | 血缘源头，已不可访问 |
| 私有主仓 | `botiverse/wx-cli` | **404（private）**，fork 的 README 明确写"源码与发布仓库…private" | 取不到，无法核对 |
| **真身上游** | `jackwener/wx-cli-again` | 公开，**1.4k star**，19 commits，tag `v0.6.4`，HEAD 2026-12-21 | 与 vendor 快照**同源**，但**缺容器的 4 处 Linux 补丁**（见 10.2） |
| 被调研对象 | `ninehills/wx-cli-again` | **`jackwener/wx-cli-again` 的 fork**，HEAD `8999a6d`（2026-12-11），4 commits，**0 tag / 0 release**，1 star | 落后上游 15 个提交；也**缺同样 4 处补丁** |
| 本报告 vendor | `weixin-runtime/wx-cli/` | 快照，`Cargo.toml` 仍写 `repository = botiverse/wx-cli` | **第三态**：fork 的 12-11 基线 **+ ninehills 为容器加的补丁** |

三点直接回答"是什么关系"：

1. **是同一个项目的公开续作**，不是另起炉灶：`8999a6d` 是 `01f71f8` 的祖先（`git merge-base --is-ancestor` 为真），共有文件里 `src/` **仅 4 个文件不同**，其余**逐字节相同**。
2. **`ninehills/wx-cli-again` 是二手 fork，不是主仓**：作者字段仍是 `jackwener`/`Bin.Chen`，README 仍写"上游 `botiverse/wx-cli` private"，即 fork 停在"上游还没迁到公开地址"的那个文档状态。
3. **我们 vendor 的那份比这两个公开仓库都新（仅限 Linux 取键路径）**：4 处差异全部是容器/多进程相关（见 10.2），任何公开仓库都没有。

### 10.2 代码同源程度与差异清单

`diff -rq` 结果：`src/` 下仅 4 个文件不同，其余相同（包括 `daemon/query.rs`、`crypto/`、`attachment/`、`cli/` 主体）。

| 文件 | fork `8999a6d` vs vendor | 上游 `01f71f8` vs vendor | 差异性质 |
| --- | --- | --- | --- |
| `scanner/linux.rs` | ~121 行 | ~121 行 | **关键**：vendor 支持**多进程**扫描 + **salt 邻接取键**；两者都只有 `find_wechat_pid()` 单进程 + `x'<hex>'` 模式 |
| `scanner/mod.rs` | ~22 行 | ~22 行 | `collect_salt_adjacent_keys` 的 `cfg_attr`：vendor 为 `not(any(macos, linux, windows))`（**Linux 启用**），两者为 `not(any(macos, windows))`（**Linux 视为 dead_code**） |
| `config.rs` | ~20 行 | ~20 行 | vendor 同时探测 `~/xwechat_files` 与 `~/Documents/xwechat_files`；两者只有后者 |
| `cli/init.rs` | ~24 行 | ~30 行 | vendor 在 `wx init` 后**热重载** 运行中的 daemon（`Request::ReloadConfig`）；两者没有 |

另：上游另有 fork **完全没有的新模块** `src/mcp/`、`src/intel/`、`src/kb/`、`src/media/`、`src/storage/`、`src/index/`、`src/biz/`、`src/html_report.rs`、`src/cli/extended.rs`——这些是 12-08 之后上游独有的能力增量。

**含义**：vendor 快照 = 上游 12-11 基线 + 4 处"容器内 Linux 取键"补丁。这 4 处补丁恰好是我们在 §7 PoC#1 里最依赖的东西，**换任何一个公开仓库的现成代码都会把它丢掉**。

### 10.3 能力边界与运行条件

| 维度 | 读到的实现事实 |
| --- | --- |
| 能读什么 | 与 vendor 同源：会话/历史/搜索/未读/增量/联系人/群成员/群昵称/收藏/统计/导出/图片附件；**上游额外**：CJK FTS5 全量索引 `fast_search`、`context`（按 `local_id`/时间戳取前后文窗口）、`media`/`storage`（媒体与空间）、`biz`（公众号归档）、`intel`（群情报/承诺/关系）、`kb`（Obsidian 知识库）、`html_report` |
| 能不能写 | **不能**。三份代码都没有 send/click/type；MCP 也只有只读工具 |
| 取密钥方式 | **仍然依赖读进程内存**：Linux `open("/proc/<pid>/mem")`（`src/scanner/linux.rs:44,88-104`）；macOS `task_for_pid` + LLDB hook `CCCryptorCreate`。**两个公开仓库都没有** `ptrace`/`PR_SET_PTRACER`（grep 无命中）——`libptracer_any.so` 是 weixin-runtime 的 `csrc/` 自己加的 |
| Linux 运行条件 | README 明确 `sudo wx init`（本报告 §3.5 的"容器内免 sudo"是 weixin-runtime 的补丁，不是上游能力） |
| 平台 | `release.yml` 矩阵 5 个目标：`aarch64-apple-darwin`、`x86_64-apple-darwin`、`x86_64-unknown-linux-gnu`、**`aarch64-unknown-linux-gnu`**、`x86_64-pc-windows-msvc`。**arm64 可用**（Linux/ macOS 都有产物定义） |
| macOS 可用性 | **有条件**：README "macOS 新用户必读"写明"现代 macOS + 完整 SIP + 官方原版微信（Hardened Runtime）下 `task_for_pid()` 与 `lldb`/`debugserver` 均被 `macOSTaskPolicy` 拦截，`sudo` 也大概率失败"，**推荐关闭 SIP 调试保护（`csrutil enable --without debug`）** |
| 分发渠道 | GitHub tag 存在（`v0.6.4`）；**npm 不可用**：`@jackwener/wx-cli*` 最新仍是 `0.3.0`（2026-05-15），说明 `release.yml` 里 npm publish 因缺 `NPM_TOKEN` 被跳过（脚本显式 `skipping npm publish`） |

**对我们的拓扑怎么解读 macOS 条件**：我们的微信跑在 **Linux 容器**里（Mac 只是 Docker 宿主），走的是 Linux 路径，**不受 SIP 约束**；但这也意味着"把 wx 直接跑在宿主 Mac、容器只做桌面"的替代架构**被 SIP 门槛否掉**，这条路线不用再评估。

### 10.4 许可证、活跃度、发布

| 项 | `ninehills/wx-cli-again`（fork） | `jackwener/wx-cli-again`（上游） |
| --- | --- | --- |
| 许可证 | Apache-2.0（`LICENSE` 全文 + `Cargo.toml`） | Apache-2.0（同） |
| 提交 | 4（全部继承自上游，无自有提交） | 19（jackwener 主导 + Bin.Chen 参与） |
| 最近提交 | 2026-12-11 | **2026-12-21** |
| Tag / Release | **0 / 0** | `v0.6.4`（`release.yml` 定义 5 平台产物） |
| Star | 1 | **1.4k** |
| 版本号 | `0.6.4` | `0.6.4`（tag 后另有 15 个未发版提交） |
| 法律前科 | 前身 `jackwener/wx-cli` 已被 **DMCA 下架（451）**，通知已公开张贴；续作换名/换地址重新上线 | 同左 |

**结论**：fork 自身**没有任何独立维护活动**（0 自有提交、0 tag、1 star），把它当"可跟随的上游"没有意义；真正活跃的是 `jackwener/wx-cli-again`。同时必须把 **DMCA 前科**写进风险登记：权利人已经实际行使过一次下架权，这意味着 ①不要对外分发二进制/镜像，②内部使用时不要把它当成"有法律背书"的依赖。

### 10.5 对"能否替代我们维护 vendor 快照"的判断

**结论：不能替代，但应当改认上游坐标。**

| 方案 | 判断 | 理由 |
| --- | --- | --- |
| 用 fork `ninehills/wx-cli-again` 直接替掉 vendor | ❌ 不可 | 能力倒退：丢掉多进程扫描、Linux salt 邻接取键、`~/xwechat_files` 探测、init 热重载——正好是容器场景的关键 4 处；且 fork 无 tag/无自有提交，等于换个地方继续自持 |
| 用上游 `jackwener/wx-cli-again` 直接替掉 vendor | ⚠️ 需改造后可用 | 少 4 处 Linux 补丁 + 无 ptracer，直接换会在容器里**降低取键成功率**；但它是活跃上游（19 commits/1.4k star/tag/release），长期跟随价值最高 |
| 保持 vendor + 把上游登记为 `jackwener/wx-cli-again` | ✅ **建议** | 现状可用；把 4 处补丁整理成可重放 patch，未来 rebase 到上游只做一次机械合并 |
| 上游 + 4 patch + ptracer 的自维护分支（中期） | ✅ 备选 | 可额外拿到上游的 `fast_search`/`context`/`intel`/原生 MCP；代价是维护面从"读文件"扩大到"跟随上游 diff" |

**为什么"能替代"这个问法本身有偏差**：我们真正需要自维护的不是"整个 wx-cli"，而是**4 处容器补丁 + 20 行 ptracer**。上游已经把 1.7 万行的读引擎维护得很好；把它当上游、把补丁当资产，比"整包 vendor 并自行演进"成本低一个量级。

### 10.6 对现有方案与 PoC 的影响

| 影响面 | 结论 |
| --- | --- |
| 读通道降级（`ReadChannel`：db/ui/auto） | **设计不变**。变的只是 `db` 实现的上游坐标；`auto` 的判据建议增加一条"`wx_doctor` 的 `critical_missing > 0` 或连续 N 次取键失败 → 退回 `ui`" |
| wxid 身份判定（"只认本人 @"） | **不受影响**。`sender_username` 在三份代码中都存在（vendor `daemon/query.rs:2175-2215`；上游 `daemon/query.rs:2270, 2303`） |
| @ 判定 | **仍无结构化 `atusers` 字段**。上游唯一相关实现是 `intel` 的 `owner_mentions`，做法是 `content.contains(&format!("@{}", kw))` 的**文本启发式**（`src/intel/mod.rs:309, 445-452`），不是协议字段 |
| 新增可选能力 | 上游 `wx mcp`：**只读 30 工具 + 5 resources + 9 prompts**，HTTP 模式强制"仅回环绑定 + ≥24 位 Bearer + 常量时间 SHA-256 比较 + Host/Origin DNS-rebinding 防护"，另有 `--strip-wxid` 隐私模式（`src/mcp/mod.rs:1-10, 197-266`）。**这比 weixin-runtime 的 `/mcp`（含 `ui_tool`）更贴合我们的边界**，可作为"读 MCP"的候选实现，抵消 §6.4 中"不采用其 MCP"的部分理由 |
| 分发/合规 | 不上 npm、不发布二进制；DMCA 前科入风险登记 |

**五项 PoC 是否需要改：不取消任何一项，其中 3 项要加条件。**

| PoC | 是否保留 | 调整 |
| --- | --- | --- |
| ① 容器内取密钥（Yama=1） | **保留并加重** | 必须**分别验证两份实现**：vendor 快照（多进程 + salt 邻接 + ptracer）vs 上游/ fork（单进程 + 仅 `x''` 模式、需 `sudo`）。若上游实现失败率明显更高，则"换上游"必须先带上 4 处补丁 + ptracer |
| ② 未打开会话的落库时效 | 保留，不变 | 与代码版本无关 |
| ③ 群 @ 的真实形态 | **保留，加口径** | 用上游 `intel::owner_mentions` 的同一口径（`@昵称` 文本包含）做人工标注比对；重点仍验证 `\u2005`、@所有人、引用回复、图片消息带 @ |
| ④ 24h 长稳 + 磁盘 | **保留，加监控项** | 若启用上游 `fast_search`/`wx index`，会新增 FTS5 索引文件；`/config/.wx-cli/` 下需同时监控 `cache/`、索引、`topics/` |
| ⑤ 首次解密 IO 干扰 | 保留，不变 | 与代码版本无关 |

### 10.7 建议动作（只列调研结论，不含实现）

1. **改认上游**：在 vendor 目录旁加一份 `UPSTREAM.md`，记录"真身上游 `jackwener/wx-cli-again` @ `01f71f8`、我们基线 `8999a6d`、4 处本地补丁清单、DMCA 前科"。
2. **补丁资产化**：把 10.2 的 4 处差异整理成可重放 patch（`scanner/linux.rs` 多进程 + salt 邻接、`scanner/mod.rs` cfg、`config.rs` 路径、`cli/init.rs` 热重载），未来换上游只做一次机械 rebase。
3. **短期不换代码**：PoC#1 未通过前不替换任何实现；通过后评估"上游 + 4 patch + ptracer"分支。
4. **可选吸收**：若需要给模型提供"读 MCP"，优先评估上游 `wx mcp`（只读、回环、Bearer、可 `--strip-wxid`），而不是 weixin-runtime 的 30 工具全量网关。
5. **合规**：不对外分发二进制/镜像；不把 DMCA 前科当成"已解决"。

### 10.8 本节代码位置索引

| 主题 | 位置（`jackwener/wx-cli-again` @ `01f71f8` / `ninehills/wx-cli-again` @ `8999a6d`） |
| --- | --- |
| Linux 单进程扫描（两仓库相同） | `src/scanner/linux.rs:44`（`find_wechat_pid()`）、`:90-92`（`open /proc/<pid>/mem`） |
| salt 邻接取键在 Linux 被标 dead_code | `src/scanner/mod.rs:462`（`cfg_attr(not(any(macos, windows)), allow(dead_code))`） |
| 仅探测 `Documents/xwechat_files` | `src/config.rs:284` |
| vendor 侧对应补丁 | `weixin-runtime/wx-cli/src/scanner/linux.rs:79-163`、`scanner/mod.rs:459`、`config.rs:281-300`、`cli/init.rs:199-222` |
| 上游原生 MCP（只读 30 工具） | `src/mcp/mod.rs:610-1042`（`list_tools`）；安全约束 `:197-266`（仅回环、≥24 位 token、常量时间比较、Host/Origin 校验） |
| owner @ 文本启发式 | `src/intel/mod.rs:309, 445-452` |
| 发送者 wxid（上游） | `src/daemon/query.rs:2270, 2303` |
| macOS SIP 门槛 | `README.md` "macOS 新用户必读"（约 `:110-134`） |
| 5 平台发布矩阵 | `.github/workflows/release.yml`（含 `aarch64-unknown-linux-gnu`） |
| 版本/许可证 | `Cargo.toml`（`0.6.4`, `Apache-2.0`）；`LICENSE` |
| 上游迁移说明 | 上游 HEAD 提交 `01f71f8` *docs: migrate repo/install links to public jackwener/wx-cli-again* |
