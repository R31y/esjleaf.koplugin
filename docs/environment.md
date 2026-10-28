# 实际开发环境与运行记录

2026-10-27 在 Windows 工作区实际安装并验证。独立发行版为 **Ubuntu-24.04 / Ubuntu 24.04.5 LTS**，WSL2 内核 `6.6.87.2-microsoft-standard-WSL2`，没有使用 docker-desktop 内部发行版。创建了普通用户 `esjdev`；未更改 Windows/WSL 默认用户。WSLg 环境 `DISPLAY=:0`、`WAYLAND_DISPLAY=wayland-0`。

固定基线：KOReader `v2026.07.1`，研究中对应源码 SHA `9192014d8bd82a91dc1012473be0f238dedfdb54`。本机运行的是同版官方 Linux x86_64 tar.xz；下载 URL 和实算 SHA256 收录于 `versions.lock`，读取 `git-rev` 确认版本。未完成本机源码编译及完整子模块构建；不能把预构建运行测试表述成源码构建通过。

实际运行根目录（包含 reader.lua、luajit、plugins）：

```text
/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader
```

官方运行包内含 SDL3 `libs/libSDL3.so.0`，实际 SDL 启动使用 x11 驱动。内置 LuaJIT `2.1.1783773675`、LuaSec `1.3.2`、`htmlparser.parse`、`libs/libkoreader-lfs` 均实际加载。CA 文件为运行目录内 `data/ca-bundle.crt`。系统另安装 LuaJIT、LuaFileSystem、luacheck、ShellCheck、shfmt、Python 3、Xvfb、中文字体；EPUBCheck 使用固定 5.2.1 官方包及 Java 21，开发工具不进入 Kindle 发布包。

Windows 下载缓存位于 `E:\aigent\.esjzone-dev`。首次 Windows tar 解包因 Linux symlink 失败，随即使用 Linux tar 解包到上述 ext4 路径；Windows 中的部分副本不是运行根目录，不用于验收。

## 重复运行

PowerShell 中以普通用户运行测试（系统安装与 GUI 启动仍遵守终端权限）：

```powershell
wsl.exe -d Ubuntu-24.04 -u esjdev -- bash -lc 'KOREADER_DIR=/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader bash /mnt/e/aigent/esjzone.koplugin/scripts/doctor.sh'
wsl.exe -d Ubuntu-24.04 -u esjdev -- bash -lc 'KOREADER_DIR=/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader bash /mnt/e/aigent/esjzone.koplugin/scripts/test-unit.sh'
wsl.exe -d Ubuntu-24.04 -u esjdev -- bash -lc 'KOREADER_DIR=/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader bash /mnt/e/aigent/esjzone.koplugin/scripts/test-koreader.sh'
wsl.exe -d Ubuntu-24.04 -u esjdev -- bash -lc 'KOREADER_DIR=/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader python3 /mnt/e/aigent/esjzone.koplugin/scripts/test-roundtrip.py'
```

在新的 Ubuntu 主机先运行 `bash scripts/bootstrap-wsl.sh`，它安装依赖、下载固定包、校验锁定 SHA256 后解压，不改写已有插件目录。脚本输出新的 `KOREADER_DIR`。需要完整源码构建时运行 `bash scripts/bootstrap-source.sh /path/on/linux/koreader`；它检查已有仓库与未提交改动后固定 SHA、取第三方依赖并编译。源码构建脚本目前为 **NOT_RUN**。

交互模拟器（WSLg 窗口）：

```bash
KOREADER_DIR=/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader bash scripts/run-emulator.sh --profile .work/manual --width 1072 --height 1448 --dpi 300
```

开发插件链接放在隔离 profile 的 plugins 目录，普通用户无需改写 /opt 运行包。脚本拒绝非本项目的已有 profile，以 marker 确认所有权后通过 KOReader LuaSettings 追加插件路径，保留其他设置。`--mock` 显式设置测试模式和 `http://127.0.0.1:8765`；另在开发终端运行 `python3 tools/mock_esj.py`。合成账号 `fake@example.invalid` / `mock-password`、合成密码章 `open-sesame` 都是公开 fixture，不是真实账号。生产模式固定 ESJ HTTPS origin；普通保存设置不能切换到 mock。

## 验收边界

| 项目 | 结果 | 证据/说明 |
|---|---|---|
| 独立 Ubuntu / WSLg / 普通用户 | PASS | 实装系统，esjdev 运行测试 |
| 固定官方 KOReader runtime / LuaJIT / SDL3 | PASS | doctor 与真实 SDL 初始化日志 |
| 600×800 原生控件、ReaderUI、精确重开、子进程取消 | PASS L3 | `.work/koreader-integration-20261027-151901-281` |
| 1072×1448 实际 ESJ 菜单、隐藏密码、中文正文 | PASS L3 GUI 自动渲染 | `.work/koreader-integration-20261027-151952-640`；截图已视觉检查 |
| WeRead 固定 commit 同装、双插件实例化与 ReaderUI 重开 | PASS I01 / L3 | `.work/koreader-integration-20261027-152208-779` |
| 插件完整合成网站闭环与逻辑 XPointer | PASS L2/L3 | `.work/roundtrip-1793129093-596`；chapter 1→2 服务读回确认 |
| 模拟网站 chapter 2→3 后按网站继续，无自动回传 | PASS L2/L3 | `.work/roundtrip-1793129172-606`；实际 Screens.continueRemote 与 main/ReaderPort，服务最终仍为 chapter 3 |
| EPUBCheck 普通/插图/流式大章节 | PASS | `run-1793128994-3515` 内 5 本；0 fatal / error / warning |
| 12 项 Python mock/打包契约、2 项 live probe 路由边界检查、ShellCheck、PowerShell语法 | PASS | `scripts/test-contract.sh` 与脚本检查 |
| 真实 Lua Client HTTP 密码章/会话隔离/历史不变/挑战/过期 | PASS L2 | `.work/protocol-1793129380-427`；显式 dummy SDL 模式，不依赖真实账号 |
| 扩展真实 Lua Client 登录恢复/三页收藏/收藏写后读回/首页/Unicode搜索/429/503 | PASS L2 | `.work/protocol-1793129421-569`；另一个 Client 读回服务端历史 |
| 最终会话保护/fsync 代码复核 | PASS L2/L3/I01 | `.work/koreader-integration-20261027-153222-597`（1072×1448 WSLg + WeRead），`.work/roundtrip-1793129542-600`（完整双向章节），`.work/protocol-1793129577-813`（真实 Lua HTTP） |
| 源码编译/子模块完整构建 | NOT_RUN | 当前采用官方固定版快速路径 |
| 模拟器人工触摸/中文输入完整流程 | NOT_RUN | 自动控件渲染不替代人工操作 |
| GitHub Actions 云端执行 | NOT_RUN | 已交付工作流，未外部发布或上传 |
| 真实网站账号章节回写/下载副作用 | BLOCKED | 需通过安全输入提供授权会话；不使用 mock 结果替代 |
| 目标 Kindle 的 TLS/安装/休眠/同步/性能 | NOT_RUN | 需目标设备，参见 device-acceptance.md |

集成截图仅含合成文本和合成输入，原始运行日志保存在忽略的 `.work`。`tests` 的退出码、完成标记与服务读回共同判断结果；没有完成标记的早退不能算通过。

实际 `scripts/run-emulator.sh` 也通过官方 `koreader.sh` 启动入口验证发现插件，日志为 `.work/manual-profile-final.log`。该次为 5 秒有界启动检查，进程由测试超时结束，没有声称完成手动点击与正常退出验收。
