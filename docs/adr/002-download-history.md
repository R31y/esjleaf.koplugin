# ADR 002: 下载与阅读意图隔离

日期：2026-10-27。状态：安全闸门已实现；真实 E05 仍 BLOCKED。

没有证据表明带账号 GET 章节不改网站观看记录。另一个带同账号 Cookie 的 jar 仍共享服务器记录，不能当隔离。默认 chapter_fetch_side_effect=unknown 时，Client.chapter 拒绝所有认证抓章；后台下载不会调用 visitChapter，不提供“下载完恢复旧章”的并发覆盖方案。

普通与密码章采用新的匿名 CookieJar，正文 GET→token→密码提交为完整串行上下文，绝不复制账号 Cookie。密码只在当前事务内存中存在，不进缓存、快照或日志。匿名解锁失败、错误密码、外链、空正文、字体映射及插图不完整均显式失败，不当已完成。插图使用独立无 Cookie 请求，HTTPS 链与 DNS SAN 验证、DNS 解析全部地址公有检查、连接 IP 固定、重定向再检查、MIME 魔数与预算限制。

匿名下载策略已实现，但其“不改变真实账号记录”的 E05 仍需独立服务器读回实验，不能只凭 Cookie 隔离就宣称全本下载通过验收。需要认证才能获取的正文会阻断，等待能证明无副作用的获取路径。预取默认不启用。

tools/live_probe.py 支持安全本机交互：隐藏输入凭据，验证登录账号，再让用户提供专用作品及 A/B/C，显式输入 MUTATE 后比较认证 B、匿名 C、认证 C 的历史，并在最后仍处于 C 时还原 A。另一个普通浏览器观察清楚标 SELF_REPORTED，不能代替 Kindle。异常中断后不盲目还原，输出 history_may_have_changed。

验证：本机 mock 认证 GET 改历史、匿名 GET 和匿名密码章不改历史。真实网站结果见 docs/esj-capabilities.json，当前未知。
