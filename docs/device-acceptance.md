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

模拟器与 mock 结果不能勾选此表。逐项真实执行后记录 PASS/FAIL、插件 commit、KOReader 版本、设备和证据位置。
