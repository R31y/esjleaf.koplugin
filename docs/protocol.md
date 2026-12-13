# 当前协议实现与证据

2026-10-27。规范来源为 ../esjzone-koreader-plan/PROTOCOL.md，不把其规划内容当实现验证。

已实现原生 Lua 三步登录（GET /my/login、POST 同页 getAuthToken、POST /inc/mem_login.php），检查业务 status 并读取 /my/profile.html，以经过验证的邮箱归一化身份的 SHA256 为账号隔离键。退出仅保证本地删除会话与 generation 隔离；远端注销语义未知，未冒称服务端吊销。Cookie 保存域、路径、secure、expiry，多 Set-Cookie 兼容 LuaSocket 合并头。

Client.snapshot/restore 仅传 jar、已验证账号、generation、remember、UA、请求节流时刻与 Retry-After 截止时刻；不保存密码。过期清凭据、保留 EXPIRED 身份，以便离线书库和新阅读意图继续持久化；同账号重新登录且成功读取认证记录后自动恢复旧待发事件，其他账号事件仍拒绝绑定。同步按用户选择以本机实际阅读为准，写后必须读回确认；预加载导致的网站位置变化不反向覆盖本机。父 worker 负责提交快照。importSession 验证版本、同站 origin、Cookie 域、secure、有效期并访问账号页；失败恢复旧状态。目标页面→token→提交→读回通过一个 Client 交易与父 worker 串行。常规网页脚本存在不等于挑战，联合挑战标题/表单/HTTP状态识别。

页面解析使用固定 KOReader 自带 htmlparser (5ce9a775a345cf458c0388d7288e246bb1b82bff)，不执行网页 JavaScript。收藏与历史只在 .table-responsive 的记录行中解析；收藏最新章节不当阅读位置。章节 ID 从目录链接取得，论坛 ID 不等同作品 ID。首页按真实语义标题分段，搜索 URI UTF8 编码。部分分类分页 URL 来源为候选，实际站点覆盖仍待真实账号测试。

TLS 审查发现基线 KOReader 9192014d8bd82a91dc1012473be0f238dedfdb54 的 base 是 6e4bc81af4e04f78d81677a323a780a71b29702a，LuaSec v1.3.2 当时仅 visibility patch，未默认验证。插件因此使用 LuaSocket/LuaSec 自有连接封装，显式 verify=peer，使用运行包 data/ca-bundle.crt（缺失拒绝发凭据），设置 SNI 并检查证书 2.5.29.17 的 dNSName。仅支持完整 DNS 名或单个左侧标签通配符，无 CN 回退；TLS 1.2，禁止旧协议。此源码审查不等于 Kindle TLS 验收。

当前传输只支持直接 TLS 连接；发现 LuaSocket 全局代理时拒绝发送，避免把 ESJ 的认证头发给代理的另一 TLS 终点。连接主机与443端口也再次与原 HTTPS URL 校验；插图连接固定在已验证的公有 DNS 解析 IP，TLS SNI 和 SAN 仍用原主机。

能力详情见 esj-capabilities.json 与 adr/001-sync.md、adr/002-download-history.md。真实写路径 unknown 时拒绝写回，真实收藏切换同样未放行；mock 可启用，不改变真实能力文件。

## 可执行验证

在本机用户自己的交互终端运行（不要将密码作为参数、环境变量或聊天内容）：

```powershell
cd E:\aigent\esjzone.koplugin
python tools/live_probe.py --read-only --output .work/live-probe.json
# 确认有专用测试作品，再运行带 A/B/C 对照的完整实验：
python tools/live_probe.py --output .work/live-probe.json
```

程序必须在 TTY 中，getpass 不可隐藏输入时立即失败；密码/邮箱不保存。结果 JSON 只包含实验状态，不含账号、Cookie、token、作品标题或私有 URL。默认 .work 不进 Git/ZIP。测试后由维护者审阅脱敏摘要并更新真实能力，工具不会自动解锁产品写能力。

## 当前结果

| 层级 | 验证 | 状态 |
| --- | --- | --- |
| L1 | SHA256向量、URL编码、Cookie隔离、DOM解析、内容净化、同步状态机 | PASS，2026-10-27 WSL LuaJIT；具体运行结果见集成报告 |
| 工具 | live_probe Python 编译与非交互拒绝 | PASS；无凭据请求未执行 |
| L5 匿名/PC HTTP栈 | 固定KOReader请求 /my/login HTTP200，verify=peer、TLS1.2与DNS SAN；wrong.host.badssl.com 拒绝 TLS_VERIFY_FAILED | PASS，2026-10-27；无凭据，无章节访问，不能代表 Kindle |
| L5 匿名/PC 传输层 | 插件 HTTP/1.1 连接池对 `/my/login`、`/my/login`、`/` 三次 GET：均 200 且 HTML 完整，第 2、3 次复用连接；网站返回 gzip，线上 4,104 / 4,102 / 3,878 字节，解码后 12,863 / 12,863 / 13,329 字节（约 3.1–3.4 倍）；同日复跑 TLS 正负检查 PASS | PASS，2026-12-13；无凭据，不能代表 Kindle |
| L5 | 插件 `Client` 只读登录核验：登录（个人页确认身份，账号键格式正确）、收藏第 1 页 11 本、观看记录第 1 页 27 本、首页 7 个分区、收藏中第 1 本作品详情（1,176 章、0 个卷标题、0 个站外章、有封面地址与目录指纹、收藏状态为已收藏），全部 PASS；8 次请求 1 次建连、7 次复用；未访问章节、未写入，凭据未落盘 | PASS，2026-12-13；PC KOReader 运行时，不能代表 Kindle |
| L5 | E02认证GET写回、E05下载副作用、E09另一浏览器读回 | BLOCKED，缺少账号与专用A/B/C测试作品 |
| L5 | E03/E04/E06/E07/E08/E10 | NOT_RUN，不能引用mock作为实测 |
| L6 | Kindle TLS、阅读双向同步与休眠 | NOT_RUN，未取得设备 |

原有研究登录/Home/收藏/观看记录为继承证据，日期2026-10-27；未重复无目的真实请求。CI 无真实账号或站点访问。

可在 WSL 内复跑匿名 TLS 正负检查，不需要账号：

```bash
cd /mnt/e/aigent/esjzone.koplugin
python3 tools/live_probe.py --tls-runtime /opt/esjzone-dev/koreader-v2026.07.1/lib/koreader --output .work/tls-probe.json
```

插件传输层的 HTTP/1.1 Keep-Alive 与 gzip 也可以匿名检查，不需要账号：通过插件自己的 `Http`（`keep_alive=true`、`allow_gzip=true`）对公开页面依次发 3 个 GET，按真实站点的 1.05 秒间隔发送。

```bash
python3 tools/live_probe.py --transport-runtime /opt/esjzone-dev/koreader-v2026.07.1/lib/koreader --output .work/transport-probe.json
```

判定：`transport=PASS` 要求 3 个请求都返回 200 且是完整 HTML，第 2、3 个请求复用同一条连接（`reused=true`）。`compression_negotiated` 单独报告网站是否返回了压缩内容（传输层会消化 `Content-Encoding`，因此以线上字节数小于解码后字节数为证据）；网站不压缩时它为 `false`，不影响 `transport` 的结论。`--test-origin` 只接受 `http://127.0.0.1:端口`，用于本地回环自测。
