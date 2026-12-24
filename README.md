# ESJLeaf

在 Kindle 的 KOReader 中浏览、下载和阅读 ESJ Zone 轻小说。为墨水屏设计：翻页只重绘需要变化的区域，网络与封面解码在一个常驻后台进程中完成，阅读时不会被下载或弹窗打断。

## 功能

- **书架 · 发现 · 分类 · 我的** 四个一级页，右上角「×」退出。书架按屏幕宽度排版（Paperwhite 3 列、Scribe 5 列），第 1 页顶部有「继续阅读」；长按作品可直接继续阅读、打开目录或下载。
- 搜索直接弹出键盘，结果可按类型与排序筛选；分类页用一行选择条筛选。
- 作品详情：一键开始/继续阅读，显示本机阅读进度；目录支持正序/倒序、定位当前章、按卷折叠、目录内搜索。
- **后台下载**：按卷、整本、从当前章起 20/50 章、全部未读或起止章号下载，下载期间可继续看书，各页面底部显示进度；断网自动暂停、联网后继续；需要密码的章节等你在下载任务里输入，不会弹窗打断阅读。
- 在线阅读时自动准备前后章节（可选关闭、前后 1 章或 2 章），连续翻页切换章节。
- 更新已下载的卷时，带标注的旧版本会保留，标注不会丢失。
- 阅读位置保存在本机，并可同步到网站的观看记录；「我的 → 阅读进度同步」可以用本机进度覆盖网站（会先告诉你涉及几本书）。
- 评论默认最新在前，生僻汉字正常显示；回复与草稿保留。
- 阅读器菜单的 ESJLeaf 子菜单提供目录、上/下一章、下载、本章评论、返回详情与返回书架；这些动作也可以绑定到 KOReader 的手势或按键。
- 「我的 → 存储与缓存」分项显示封面缓存、浏览缓存、离线下载与在线预加载的占用，可清理缓存；清理不会删除阅读进度、下载或标注。

## 安装

设备需已安装 KOReader。本项目使用 KOReader v2026.07.1 开发与测试。

1. 从 [Releases](https://github.com/R31y/esjleaf.koplugin/releases/latest) 下载 **ESJLeaf-1.1.0.zip**。
2. 退出 KOReader，解压安装包，将 `esjleaf.koplugin` 文件夹复制到 `koreader/plugins/`。
3. 确认文件路径为 `koreader/plugins/esjleaf.koplugin/main.lua`，然后重启 KOReader。
4. 在工具菜单打开 **ESJLeaf**，登录 ESJ Zone 账号后即可使用。

Windows 上也可以用 `scripts/deploy-kindle.ps1` 安装：它校验安装包的 SHA256，并把旧插件保留为备份目录以便回滚。详见 [docs/install.md](docs/install.md)。

## 数据

数据保存在 KOReader 数据目录下的 `esjleaf/`：全局库 `esjleaf.sqlite3`，每个账号一个 `accounts/<账号键>/account.sqlite3`，下载的 EPUB 放在账号目录中。替换插件不会删除这些数据。

ESJLeaf 原名 ESJReader。从 1.0.0 升级时，先删除 `koreader/plugins/esjzone.koplugin`；1.0.0 的下载与阅读记录不会迁移，需要重新下载；KOReader 自己保存的标注不受影响。
