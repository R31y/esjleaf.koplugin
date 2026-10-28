# 实施与验收记录

日期：2026-10-27。工作分支 feature/implementation；精确源码提交见 Git 与交付 ZIP 内 build.json。运行包为 **0.1.0-dev 开发预览**，整体产品目标尚未完成验收。

## 已执行

| 层级 | 实际结果 | 证据 |
| --- | --- | --- |
| 环境 | 独立 Ubuntu-24.04 WSL2、普通用户、WSLg、固定官方 KOReader v2026.07.1、LuaJIT/SDL3/CA | environment.md、versions.lock |
| L1 | 35 组 Lua 回归通过；包含持久化恢复、未知schema、Cookie/TLS边界、解析、同步、真实main旧账号回调隔离/联网补发、下载/断点 | scripts/test-unit.sh；spec/unit |
| 静态 | 22 个运行 Lua 文件 luacheck，0 warning / 0 error | .luacheckrc 与本地命令 |
| L2 | 12 Python mock/打包契约、2 Python安全输入/URL负向测试，真实Lua Client HTTP契约通过 | scripts/test-contract.sh、最终`.work/protocol-1793129809-513` |
| L3 | 真 PluginLoader、中文原生菜单/密码框、ReaderUI、精确逻辑XPointer重开、worker取消、固定 WeRead 同装 | 同装`.work/koreader-integration-20261027-153222-597`；最终普通集成`.work/koreader-integration-20261027-153645-303` |
| L2/L3 | 真实插件：mock登录→收藏→目录→三章EPUB→原生第2章→本地位置/outbox→服务端读回第2章；mock远端改第3章→screens.continueRemote→章3，无新outbox；含最终文件/目录fsync路径 | 最终`.work/roundtrip-1793129821-579`，exit0，mock最终章3 |
| EPUB | EPUBCheck 5.2.1 + Java21，对5本普通、GIF插图、4MiB流式样本，0 fatal/error/warning | environment.md、reader-test-results.md |
| GUI | WSLg 1072×1448及离屏600×800真实渲染，截图视觉核验；非人工触摸全流程 | environment.md |
| L5匿名/PC栈 | KOReader自带LuaSec访问ESJ登录页200；错主机测试TLS_VERIFY_FAILED，无凭据、无章节访问 | protocol.md、`.work/tls-probe.json` |
| 包 | 白名单、单顶层目录、确定性输出、ZIP CRC、SHA256、开发源码归档 | spec/contract/test_package.py |
| 安装包 L3 | 将实际ZIP解包到新profile，从包内代码真实加载PluginLoader、菜单、ReaderUI、精确重开与取消，exit0 | scripts/test-installed-package.py；`.work/installed-package-1793130015034859916`；不是USB真机验收 |

2026-10-27 15:36–15:37 America/New_York 最终重跑：Lua35、Python12+2、真实LuaHTTP、PluginLoader/ReaderUI、完整mock双向链及ShellCheck均exit0；ZIP CRC/XML/OPF测试1项通过。EPUB模块之后未改变，沿用5本EPUBCheck结果。JSON摘要见evidence/validation-20261027.json。

## 发布阻断及未执行

| 项目 | 状态与原因 |
| --- | --- |
| 本会话真实账号登录/收藏/历史 | BLOCKED；交接不携秘密，尚未收到本机安全输入结果。旧调研是继承证据，不冒充本插件实测 |
| E02/E05/E09跨章节写回、下载副作用、另一会话读回 | BLOCKED；需授权账号、专用测试书A/B/C与独立浏览器。真实写能力仍unknown/关闭 |
| 原网页同段落继续 | 未证明原站支持；段落API unknown，详见sync-precision.md；未静默以本地XPointer替代 |
| Kindle安装/TLS/休眠/双向同步/性能 | NOT_RUN/BLOCKED；未提供目标设备，见device-acceptance.md |
| 人工触摸/中文输入完整流程 | NOT_RUN；自动渲染不等于人工操作 |
| 新EPUB跨版本精确位置迁移的真实引擎/真机覆盖 | L1有验证与降级逻辑，完整L3/L6仍NOT_RUN；旧文件/标注保留 |
| 长书2000目录/500章/5000收藏与内存曲线 | NOT_RUN；流式4MiB样本不替代目标Kindle压力与30分钟稳定性 |
| 固定源码/全部子模块本机构建 | NOT_RUN；使用DEV_ENV允许的同版官方运行包快速路径，已锁SHA256 |
| GitHub Actions云端执行/外部发布 | NOT_RUN；已交付工作流，无外部上传 |
| 真机USB安装回滚 | NOT_RUN；脚本语法/包结构通过不等于设备验收 |

## 阶段结论

P0协议/设备闸门未闭合。P1环境和真实runtime骨架已运行，源码构建与人工交互未验收。P2核心会话与P3合成完整链已实现验证；P3真实站点/Kindle仍未通过。P4浏览、P5安全匿名下载、P6持久同步与恢复有代码及回归，真实站点覆盖和故障/性能矩阵未全部通过。P7交付可安装开发预览及源码工具，不能标记为完整1.0发布。

下一项依赖输入的真实操作是运行 tools/live_probe.py 安全输入账号，并提供目标Kindle信息；其余失败注入继续用mock。工具不会根据mock结果自动打开真实写能力。安装/回滚见install.md，安全复核见security-review.md。

## 0.2.0-dev 视觉界面与解析修复（2026-10-27）

- 新增墨水屏界面：底部导航（书架/书城/分类/我的）、书城区块流（封面行 + 榜单）、带进度与更新角标的书架、分类 Chip 筛选、重排详情页与分页列表。
- 解析修复：首页侧栏榜单、区块标题清洗、bootpag 分页（列表/搜索可翻页）、收藏页最新/最后观看/更新日期；收藏封面从详情页补齐并缓存。
- 封面缓存损坏或提交中断后可重取；无法解码的封面回退为书名书衣。
- 自动测试：单元 47/47、契约、原生 UI（600x800、1072x1448）、KOReader 集成、luacheck 0 警告。
- 真实账号只读验证：登录、首页 7 区块、收藏、观看记录、搜索/分类分页、详情、目录、我的，均在 Xvfb 原生渲染核对。未打开章节；网站写回、下载副作用与 Kindle 真机仍为 NOT_RUN。

## 2026-10-27 真实网站补充验证

- 匿名访问小说详情与章节会跳转论坛页；正文必须登录获取（用户已接受登录抓章可能改变「最後觀看」）。
- 登录状态访问章节会把该书「最後觀看」改为该章（/my/view 读回确认）；据此启用 `history_write=visit_chapter`，阅读进度按章节写回网站。
- 插件自身抓章引起的网站位置变化通过 `Sync:adoptFetch` 作为新基准，避免误报冲突。
