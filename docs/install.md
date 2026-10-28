# 安装与升级

设备需先安装 KOReader；开发与测试版本为 KOReader v2026.07.1。

1. 从 [最新 Release](https://github.com/R31y/esjreader/releases/latest) 下载 `ESJReader-1.0.0.zip`。
2. 退出 KOReader，通过 USB 连接设备。
3. 解压安装包，将 `esjzone.koplugin` 文件夹复制到 `koreader/plugins/`。
4. 确认存在 `koreader/plugins/esjzone.koplugin/main.lua`，避免多套一层目录。
5. 安全弹出设备，启动 KOReader，在工具菜单打开 **ESJReader** 并登录。

Release 附带 `.sha256` 文件，可使用 `Get-FileHash -Algorithm SHA256 <安装包>` 核对。

## 升级与卸载

升级前退出 KOReader，用新版 `esjzone.koplugin` 替换旧插件。卸载时移除该插件文件夹即可。

下载、阅读记录和账号数据单独保存在 `<KOReader 数据>/esjzone/`，替换插件不会删除它们。备份或回滚前保留该目录及 EPUB 的 `.sdr` 标注文件。

「我的 → 记住密码」可以关闭并删除保存的密码；开启时密码以明文保存在设备数据目录。请勿分享该目录中的会话、密码或账号文件。
