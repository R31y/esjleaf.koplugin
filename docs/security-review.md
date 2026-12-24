# 安全复核记录

2026-10-27，本地开发预览审查，不代表真机或第三方渗透认证。

## 重点修复

- 2026-10-28 封面性能优化：仅 UI 查询复用最长 60 秒的已验证记录，并核对文件属性；首次/变化/过期由子进程重新完整校验。路径由当前缓存根和 URL 哈希重建，子进程回执不接受任意路径。普通 `cached(book)` 仍验证完整内容；账号、正文、EPUB、进度与同步的校验边界不变。文件系统时间戳粒度可能使同大小的原地修改短暂复用旧 UI 记录，最多至 60 秒过期；此提示不用于阅读或下载完整性判断。新增回归覆盖替换、删除、严格读取损坏内容、回执键不匹配和路径注入。

- LuaSec 默认未充分校验：显式 CA peer 验证、SNI、DNS SAN 主机匹配；真实 KOReader PC 栈正向 ESJ 登录页 200、错主机负向 TLS_VERIFY_FAILED。
- Cookie 原站限定，图片空凭据、公网 DNS 检查、固定解析 IP 连接；重定向逐次校验。密码只存在交互/worker内存，不进入任务、会话快照或发布包。
- 切换账号的旧 ReaderPort、延迟同步、Sync 菜单、下载任务均核对账号与 generation/归属。回归直接执行主入口守护逻辑。
- 过期保留离线身份与断点，移除凭据；显式退出才移除当前会话及备份。账号键为 origin+已验证身份的 SHA256，不使用可逆邮箱文件名。
- JSON 禁止执行文本，重复键/深度/体积校验；未知 schema 拒绝降级写；坏主文件保留、有效备份恢复；KOReader提供文件/目录fsync。
- EPUB 不覆盖旧版本或 sidecar。后台匿名获取，认证/密码章无安全证据时阻断；不以恢复历史掩盖下载产生的虚假已读。

## 技能扫描及人工判读

verify-module：0 error；1 warning 是扫描器不识别 esjleaf/ 下 Lua 布局。verify-quality 不支持 Lua，files_scanned=0，不能把输出 passed 当作代码质量证明；另运行真实 luacheck 与单元/集成测试。verify-change在尚无HEAD的初始仓库报告0变更，未作为差异审查证明；实际使用git staged diff/check和人工文件所有权审查。

verify-security 扫描可识别的 Python/脚本，报告 live_probe.py 四项路径风险，逐项判读为误报：

| 命中 | 实际边界 |
| --- | --- |
| Session.opener.open(request) | urllib 网络请求，URL 由固定 HTTPS ORIGIN+规范路径构造；SameOriginRedirect拒绝跨域/不确定写重定向，非本地文件 open |
| 测试书 detail URL 输入 | internal_path 仅接受同origin且 `/detail/数字.html` 完整匹配，禁止查询/fragment/外域/穿越 |
| 章节 B/C URL 输入 | 同上，完整匹配 `/forum/数字/数字.html`；另与同书目录链接核对 |

这些高严重度词法命中未作工具自动通过；针对域名、路径及非交互凭据输入有永久负向测试。扫描器不检查 Lua，不应替代 TLS/账号隔离/DOM/ZIP 的专门回归和人工检查。

## 未执行与风险

Kindle FAT/断电恢复、实际设备TLS/挑战、网站E02/E05/E09、长书峰值内存、原站并发写竞态未通过。USB 会话不是加密存储；没有原站CAS不能承诺消除远端并发。详见 validation.md 与 device-acceptance.md。
