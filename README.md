# ESJReader

在 Kindle 的 KOReader 中浏览、下载和阅读 ESJ Zone 轻小说。

## 功能

- 浏览首页、分类、收藏书架，搜索作品和章节。
- 搜索页保留最近关键词，点关键词重新搜索，点右侧「×」单独删除该条记录。
- 下载单章、多章或整本小说，支持插图与离线阅读。
- 自动保存本机阅读位置，支持 KOReader 字典、标注和排版。
- 按设置预加载前后章节，连续翻页切换章节。
- 缓存书架、分类、作品详情和封面，减少重复加载；搜索实时更新。
- 封面在后台加载和校验，完成后局部刷新，保持书架位置与操作响应。
- 以本机进度为准同步到网站，也可点击「用本机进度覆盖网站」重新同步。
- 按整本或指定章节管理、删除已下载内容。
- 在任意插件页面点顶部或向下滑可呼出 KOReader 菜单；首页右上角「×」可退出插件。

## 安装

设备需已安装 KOReader。本项目使用 KOReader v2026.07.1 开发与测试。

1. 从 [Releases](https://github.com/R31y/esjreader/releases/latest) 下载 **ESJReader-1.0.0.zip**。
2. 退出 KOReader，解压安装包，将 `esjzone.koplugin` 文件夹复制到 `koreader/plugins/`。
3. 确认文件路径为 `koreader/plugins/esjzone.koplugin/main.lua`，然后重启 KOReader。
4. 在工具菜单打开 **ESJReader**，登录 ESJ Zone 账号后即可使用。

插件打开时，工具菜单中的入口显示为「退出 ESJReader」。退出后返回打开插件前的 KOReader 页面。

升级时退出 KOReader，用新版文件夹替换原插件；阅读记录与下载数据单独保存。

作品页的「继续阅读」使用本机记录。需要网站记录时，选择「更多 → 从网站进度继续」。目录更新可使用「更多 → 刷新目录与详情」。
