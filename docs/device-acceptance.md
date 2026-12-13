# 目标 Kindle 验收

2026-10-27，**BLOCKED**：目标设备信息和实际操作结果尚未提供。型号/固件/CPU/分辨率/空间、越狱/启动器、KOReader 版本、USB 身份均未确认。

| 用例 | 状态 | 所需证据 |
| --- | --- | --- |
| USB 安装、中文菜单、升级/回滚 | NOT_RUN | 设备信息、操作与截图 |
| Kindle TLS、登录、收藏、章节 | NOT_RUN | 真实设备网络及脱敏结果 |
| 原生翻页、关书重开、精确位置 | NOT_RUN | XPointer 前后对照 |
| Kindle A→B，网站另一会话确认 | NOT_RUN | 真实网站读回 B |
| 网站 B→C，Kindle 继续 C | NOT_RUN | 双向操作，无回传循环 |
| 离线、休眠、重启、联网补发 | NOT_RUN | 断点/outbox保留及远端确认 |
| 全本下载不污染历史 | BLOCKED | E05及真机对照 |
| 新 EPUB 与旧标注保留 | NOT_RUN | 文件/sidecar及新版本定位 |
| 长书/图片/内存/30分钟响应 | NOT_RUN | 真机采样数据 |

## 重构版（0.2.0-rc）验收步骤

目标设备：Kindle Paperwhite 7（1264×1680，300 dpi）与 Kindle Scribe 2025（1986×2648，300 dpi），KOReader v2026.07.1。每台设备逐项记录 PASS/FAIL 与证据。

1. **构建与安装**：在 WSL 中运行 `python3 scripts/package.py --version 0.2.0-rc.1 --output .work/dist-rc`，再用 `python3 scripts/test-installed-package.py .work/dist-rc/ESJReader-0.2.0-rc.1.zip` 验证安装包。设备经 USB 连接、退出 KOReader 后，在 Windows 上运行 `scripts/deploy-kindle.ps1 -DriveRoot <盘符>:\ -Package <zip>`；脚本校验 SHA256、ZIP 路径与 Kindle 目录结构，旧插件移入 `esjzone.backup-<时间>` 以便回滚。
2. **首次启动**：数据目录下生成 `esjzone/esjreader.sqlite3`；登录后生成 `accounts/<账号键>/account.sqlite3`。
3. **网络**：登录、书架、发现、分类、搜索、详情、目录；确认 TLS 校验通过，后台进程只有一个常驻 worker。
4. **封面**：书架翻页不重解 PNG、无整页闪烁；「存储与缓存」显示封面张数与体积，清除后重新浏览会重新下载。
5. **阅读**：在线单章打开、上下章、双向预加载；关书重开回到原位置；休眠唤醒后位置不变。
6. **下载**：按卷、整本、后 20 章与范围下载在后台进行，下载期间可继续阅读；进度条显示在各页面底部；断网自动暂停、联网继续；密码章进入「需章节密码」且不弹窗打断。
7. **标注**：在旧版本 EPUB 上做标注，更新同一卷后旧版本归档保留，标注不丢失，新旧版本不共享标注。
8. **阅读器集成**：阅读器菜单 ESJReader 子菜单的目录、下载章节、本章评论、返回 ESJ 书架；把 Dispatcher 动作绑定到手势后在 ESJ 作品与普通 EPUB 上各试一次（普通 EPUB 只应提示）。
9. **资源**：连续阅读 30 分钟记录响应；打包与封面解码并发时的内存峰值（桌面实测封面解码峰值约 59 MiB）；空闲时无后台活动。
10. **回滚**：退出 KOReader，移走新插件并恢复备份目录，确认旧插件可启动。

性能计数器默认关闭；需要采样时以 `ESJ_BENCH=1` 启动 KOReader（结果为本机文件，不联网）。

模拟器与 mock 结果不能勾选此表。逐项真实执行后记录 PASS/FAIL、插件 commit、KOReader 版本、设备和证据位置。
