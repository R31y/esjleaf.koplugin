# 安装与升级

设备需先安装 KOReader；开发与测试版本为 KOReader v2026.07.1。

## 手动安装

1. 从 [最新 Release](https://github.com/R31y/esjreader/releases/latest) 下载 `ESJReader-1.1.0.zip` 与 `ESJReader-1.1.0.zip.sha256`。
2. 退出 KOReader，通过 USB 连接设备。
3. 解压安装包，将 `esjzone.koplugin` 文件夹复制到 `koreader/plugins/`。
4. 确认存在 `koreader/plugins/esjzone.koplugin/main.lua`，避免多套一层目录。
5. 安全弹出设备，启动 KOReader，在工具菜单打开 **ESJReader** 并登录。

可使用 `Get-FileHash -Algorithm SHA256 <安装包>` 与 `.sha256` 文件核对。

## 用脚本安装（Windows）

退出 KOReader、连接 USB 后在 PowerShell 中运行：

```powershell
.\scripts\deploy-kindle.ps1 -DriveRoot E:\ -Package .\ESJReader-1.1.0.zip
```

`-DriveRoot` 为 Kindle 盘符根目录。脚本校验 SHA256、ZIP 内路径与 Kindle 目录结构；已有插件先移到 `koreader/plugins/esjzone.backup-<时间>`。回滚时退出 KOReader，移走新插件目录，再把备份目录改回 `esjzone.koplugin`。

## 升级与卸载

升级前退出 KOReader，用新版 `esjzone.koplugin` 替换旧插件。卸载时移除该插件文件夹即可。

数据保存在 `<KOReader 数据>/esjzone/`：全局库 `esjreader.sqlite3`，每个账号的 `accounts/<账号键>/account.sqlite3` 与下载的 EPUB。替换插件不会删除它们。备份或回滚前保留该目录及 EPUB 的 `.sdr` 标注文件。

从 1.0.0 升级时，1.0.0 的下载与阅读记录不会迁移，需要重新下载；KOReader 保存的标注不受影响。

「我的 → 记住密码」可以关闭并删除保存的密码；开启时密码以明文保存在设备数据目录。请勿分享该目录中的会话、密码或账号文件。
