<div align="center">

# ESJLeaf

**在 Kindle 墨水屏上读 ESJ Zone 轻小说的 KOReader 插件**

在线阅读 · 后台下载 · 离线阅读 · 进度同步

[![Release](https://img.shields.io/github/v/release/R31y/esjleaf.koplugin?label=Release)](https://github.com/R31y/esjleaf.koplugin/releases/latest)
[![KOReader](https://img.shields.io/badge/KOReader-v2026.07.1-black)](https://github.com/koreader/koreader/releases/tag/v2026.07.1)
[![Kindle](https://img.shields.io/badge/Kindle-Paperwhite%20%7C%20Scribe-555)](#快速开始)
[![License](https://img.shields.io/badge/License-AGPL--3.0-blue)](LICENSE)

[屏幕截图](#屏幕截图) · [功能一览](#功能一览) · [快速开始](#快速开始) · [使用提示](#使用提示) · [文档](#文档) · [开发](#开发)

</div>

## 屏幕截图

<table>
  <tr>
    <td width="50%"><img src="docs/images/shelf.png" alt="书架页：继续阅读卡片与收藏的书"></td>
    <td width="50%"><img src="docs/images/discover.png" alt="发现页：热门推荐、最新更新与上周最热门"></td>
  </tr>
  <tr>
    <td align="center"><b>书架</b><br>接着上次读 · 有更新的排前面</td>
    <td align="center"><b>发现</b><br>热门推荐 · 最新更新 · 上周最热门</td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/images/detail.png" alt="作品详情页：阅读进度、继续阅读按钮、还没读的章节与简介"></td>
    <td width="50%"><img src="docs/images/category.png" alt="分类页：类型与排序筛选，双列书籍卡片"></td>
  </tr>
  <tr>
    <td align="center"><b>作品详情</b><br>从第几话继续 · 还剩几章没读</td>
    <td align="center"><b>分类</b><br>按类型与排序筛选</td>
  </tr>
</table>

## 功能一览

### 找书

- **书架**分收藏、观看记录与已下载三栏。有更新的书默认排在前面，每本都显示读到哪一话、最新到哪一话。
- **发现**汇集热门推荐、最新更新与上周最热门；**分类**可按类型与排序筛选。
- **搜索**打开就能输入，先列出书架里匹配的书，再搜全站；下方有最近搜过的词和常看的标签。
- **长按**一本书：继续阅读、看新章节、目录、下载、评论、标为已读。
- 网站没有提供封面的书，会画一张文字封面，有书名页、竖排、左下对齐三种样式。

### 阅读

- 正文交给 KOReader 排版，字典、标注、字体与翻页设置照常使用。
- 提前准备好前后章节，翻到章末直接进入下一章（可关闭，或设为前后 1 章、2 章）。
- 在网站上读过的书，可以从网站记录的章节接着读；本机读得更靠后时不会倒退。
- 目录打开就停在当前章，支持正序 / 倒序、按卷折叠与目录内搜索；长目录可以拖动底部进度条。
- 阅读器菜单里有 ESJLeaf 子菜单，上一章、下一章、目录、本章评论等动作也能绑定到手势或按键。

### 下载与离线

- 可按卷、整本、从当前章起 20 / 50 章、全部未读或起止章号下载，也可手动勾选。
- 下载在后台进行，期间可以继续阅读；各页面底部显示进度。断网时自动暂停，联网后继续。
- 需要密码的章节不会弹窗打断阅读，在下载任务里输入密码后继续。
- 整本或整卷超过设备容量预算时自动拆分为多个 EPUB（Paperwhite 每份最多 128 章，Scribe 256 章）。
- 更新已下载的卷时，带标注的旧版本会保留，KOReader 标注不会丢失。

### 同步

- 阅读位置保存在本机，并按章节同步到网站的观看记录；网站只记录章节，不记录章内位置。
- 「我的 → 阅读进度同步」可以手动发送待同步记录，也可以用本机进度覆盖网站；覆盖前会说明涉及几本作品。

### 为墨水屏优化

- 翻页时只刷新内容区，页头和导航不动；没有封面的页面不使用抖动刷新，文字更清晰。
- 下载与封面处理在一个后台进程中进行，空闲 60 秒后自动退出。
- 网页内容压缩传输，流量约为原来的三分之一；封面缩小并转为灰度后缓存，上限 32 MiB。

### 存储与隐私

- 「我的 → 存储与缓存」分项显示封面缓存、浏览缓存、离线下载与在线预加载的占用，可单独清理；清理不会删除阅读进度、下载内容或标注。
- 账号之间的数据完全隔离；切换账号或退出登录后，旧账号的数据库不再打开。
- 「记住密码」开启时，密码以明文保存在设备的 KOReader 数据目录中，可在「我的」里关闭并删除。

## 快速开始

需要已安装 KOReader 的 Kindle（开发与测试版本为 KOReader v2026.07.1）。

1. 从 [Releases](https://github.com/R31y/esjleaf.koplugin/releases/latest) 下载 `ESJLeaf-1.1.0.zip`。
2. 退出 KOReader，用 USB 连接 Kindle。
3. 解压后把 `esjleaf.koplugin` 文件夹复制到 `koreader/plugins/`，确认存在 `koreader/plugins/esjleaf.koplugin/main.lua`。
4. 弹出设备，启动 KOReader，在工具菜单打开 **ESJLeaf** 并登录。

Windows 上也可以用脚本安装，它会校验 SHA256 并把旧插件保留为备份：

```powershell
.\scripts\deploy-kindle.ps1 -DriveRoot E:\ -Package .\ESJLeaf-1.1.0.zip
```

升级、回滚与卸载见 [docs/install.md](docs/install.md)。

ESJLeaf 原名 ESJReader。从 1.0.0 升级时，先删除 `koreader/plugins/esjzone.koplugin`，否则两个插件会同时加载；1.0.0 的下载与阅读记录不会迁移，需要重新下载，KOReader 保存的标注不受影响。

## 使用提示

- **点页码** 可以直接跳到指定页。
- **阅读时** 打开 KOReader 主菜单 → ESJLeaf，或在「手势管理」中为「ESJLeaf：下一章」等动作绑定手势。
- **作品详情 → 更多** 里有「从网站进度继续」「更新已下载内容」与缓存信息。
- 网站上的最新目录可在 **作品详情 → 更多 → 刷新目录与详情** 重新获取；书架与分类默认缓存 12 小时。

## 文档

| 主题 | 文档 |
| --- | --- |
| 安装、升级与回滚 | [install.md](docs/install.md) |
| 架构与设计决策 | [DESIGN.md](DESIGN.md) · [interfaces.md](docs/interfaces.md) |
| 网站协议与实测记录 | [protocol.md](docs/protocol.md) · [esj-capabilities.json](docs/esj-capabilities.json) |
| 阅读位置与同步精度 | [reader-api.md](docs/reader-api.md) · [sync-precision.md](docs/sync-precision.md) |
| 安全审查 | [security-review.md](docs/security-review.md) |
| 测试与验收 | [validation.md](docs/validation.md) · [device-acceptance.md](docs/device-acceptance.md) |
| 开发环境 | [environment.md](docs/environment.md) |

## 开发

开发与测试在 WSL2 Ubuntu 中进行，使用固定版本的 KOReader 运行时（`docs/environment.md`）：

```bash
export KOREADER_DIR=/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader
luacheck main.lua _meta.lua esjleaf spec
bash scripts/test-unit.sh                  # 单元测试
bash scripts/test-koreader.sh ui-browse    # 在 KOReader 中运行的界面与集成测试
bash scripts/test-contract.sh              # 协议契约测试
python3 scripts/package.py --version 1.1.0 # 打包
```

代码结构：`adapters/esj`（网站协议与解析）、`infra`（HTTP/1.1、SQLite、EPUB、压缩与哈希）、`domain`、`services`（阅读、下载队列、同步、封面）、`worker`（常驻后台进程）、`koreader`（阅读器适配）、`ui`（界面）。

## 致谢

- [KOReader](https://github.com/koreader/koreader)：阅读引擎、界面组件与随附的 C 库。

## 许可证

本项目基于 [GNU Affero General Public License v3.0](LICENSE) 发布。
