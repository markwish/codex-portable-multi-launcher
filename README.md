# Codex Desktop Portable

Windows 便携启动脚本：共用一份 Codex 应用，为不同 profile 分别保存配置、API key 和桌面数据，并在启动时检查应用更新。

## Quick start

### 本地启动

将 `Start.cmd`、`Start.ps1` 和 `Update.ps1` 放在便携版根目录。

1. 双击 **`Start.cmd`**。
2. 启动器先检查更新；发现新版本时会展示**当前版本和最新版本**，选择是否先更新。没有更新则直接进入 profile 选择。
3. 首次使用选择 **“新增 profile”**，填写名称后缀、API base URL 和 API key，再点击 **“创建并启动”**。
4. 以后启动时选择已有 profile 即可。

要停止从当前便携目录运行的 Codex，双击 **`Stop.cmd`**。脚本只检查根目录 `app` 文件夹中的程序；若 45 秒内未能正常退出，会询问是否强制停止剩余进程。

例如，名称填写 `default`，数据就保存在根目录的 `profile-default` 中。没有 `app` 时，也可以通过 `Start.cmd` 接受下载安装。

```mermaid
flowchart LR
    A[双击 Start.cmd] --> B[检查应用更新]
    B --> C[选择已有 profile]
    B --> D[新增 profile]
    D --> E[填写名称 / URL / key]
    C --> F[启动 Codex]
    E --> F
```

### 为 profile 创建专属启动脚本

先通过 `Start.cmd` 创建 `default` profile，再把 `Start.cmd` 复制为 **`Start-名称.cmd`**，将“名称”换成已创建的 profile 后缀。例如，`Start-default.cmd` 会直接启动 `profile-default`，跳过 profile 选择。其他 profile 同样按此命名。

也可以显式传入参数；参数优先于文件名。指定 profile 后仍会先检查更新。

```powershell
.\Start.cmd -Profile default
.\Start.ps1
.\Start.ps1 -Profile default
```

## How it works

`Start.cmd` 负责调用 `Start.ps1`，并在脚本报错时保留窗口。`Start.ps1` 负责 profile 选择、配置和启动；通过加载 `Update.ps1` 完成更新检查与安装。`Stop.cmd` 调用 `Stop.ps1`，只操作当前便携目录 `app` 文件夹中的进程。`Update.ps1` 是启动器加载的函数文件，无需单独运行。

### 更新流程

检查更新时，请求官方 `windows-store-update.json` 中的 `releaseVersion`，与本地 `app/resources/app.asar` 内 `package.json` 的版本比较。此阶段不发送 MSIX 的 HEAD 请求，也不下载安装包。

```mermaid
flowchart TD
    A[读取本地 asar 版本] --> B[请求官方 releaseVersion 并比较]
    B --> C{有更新或尚未安装?}
    C -->|否| P[选择 profile 或使用指定 profile]
    C -->|是| D{展示版本号并询问更新}
    D -->|否，已有 app| P
    D -->|否，尚未安装| X[结束启动]
    D -->|是| E[请求退出当前目录的 Codex 并等待]
    E --> F[在根目录下载 MSIX / 显示进度条]
    F --> G[检查包内版本并解包]
    G --> H[备份旧 app / 同卷替换新 app]
    H --> I[清理更新临时目录并保留一份备份]
    I --> P
    P --> J[加载独立配置和数据 / 启动 Codex]
```

确认更新后，启动器请求关闭**从当前便携目录启动的 Codex**，等待最多 45 秒；超时则中止更新，提示手动关闭后重试。选择不更新会继续使用已安装的应用。检查更新失败时，已有应用可选择继续启动。

下载进度优先使用服务器返回的 `Content-Length`；没有总大小时，按 **737.86 MB** 估算。下载实际完成前最多显示 **99%**，完成后显示 **100%**。100% 表示下载完成，之后仍需校验、解包、替换和清理，控制台会持续输出对应阶段及耗时。

MSIX 和解包产物都位于便携根目录的 `.update-随机标识` 下。新旧 `app` 在同一卷内移动，无需从系统临时目录跨盘复制。更新成功后只保留一份 `app.backup-版本号`，例如 `app.backup-26.1209.22210.0`。替换失败时尝试恢复原 `app`；恢复异常时保留现场并输出路径。

### profile 与目录结构

所有 profile 直接放在根目录；每个 profile 都有独立的 `codex-home` 和 `desktop-data`，共用 `app`。

```text
codex-desktop-portable/
├── Start.cmd
├── Start-名称.cmd                   # 专属启动脚本，按需从 Start.cmd 复制
├── Start.ps1                        # profile 与启动逻辑
├── Update.ps1                       # 更新检查、下载、解包与替换
├── Stop.cmd                         # 停止当前便携目录中的 Codex
├── Stop.ps1                         # 按 app 可执行文件路径筛选并退出进程
├── app.log                          # 追加记录启动和更新日志
├── app/                             # 当前应用
├── app.backup-26.1209.22210.0/      # 上一次应用备份（更新后生成）
├── profile-default/
│   ├── codex-home/                  # 模型与 API provider 配置、auth.json
│   └── desktop-data/                # 桌面应用数据
├── profile-other/                   # 其他 profile 同样直接放在根目录
│   ├── codex-home/
│   └── desktop-data/
└── .update-随机标识/                 # 更新期间临时存在
```

启动时将 `CODEX_HOME` 指向所选 profile 的 `codex-home`，将桌面数据目录指向该 profile 的 `desktop-data`，并指定便携目录内的 `codex.exe`。

## 默认配置

新建 `default` profile 时，`profile-default/codex-home/config.toml` 使用以下配置；默认 `base_url` 为 OpenAI 官方 API 地址，provider 的 `name` 使用 profile 名称后缀。

```toml
cli_auth_credentials_store = "file"
model = "gpt-6.1-sol"
model_context_window = 272000
model_reasoning_effort = "high"
model_provider = "portable_gateway"

[model_providers.portable_gateway]
name = "default"
base_url = "https://api.openai.com/v1"
wire_api = "responses"
requires_openai_auth = true
```

API key 直接写入同目录的 `auth.json`，无需执行 `codex.exe login`：

```json
{
  "auth_mode": "apikey",
  "OPENAI_API_KEY": "sk-xxx"
}
```

需要不同 API 地址或 key 时，可以分别创建 profile。修改现有配置可在退出对应 profile 后编辑其 `config.toml` 和 `auth.json`。

## 日志与排查

启动、更新检查、用户选择、下载进度、解包、备份、替换、清理和应用进程启动都会输出到控制台，并追加到根目录的 **`app.log`**。日志不记录 API key。

- **双击后启动失败**：`Start.cmd` 会保留错误窗口，也可查看 `app.log`。
- **下载已到 100%，还没打开应用**：查看控制台的校验、解包或清理阶段日志；下载完成后仍需完成安装流程。
- **提示 profile 不存在**：先通过 `Start.cmd` 新建，再使用 `Start-名称.cmd` 或 `-Profile`。
- **提示更新前进程未退出**：关闭当前便携目录启动的 Codex，再重新启动更新。

## 遗留问题

### 多个 Codex 实例运行时，托盘图标可能指向不同实例

已观察到以下现象：依次启动 **Microsoft Store 版 → 便携版** 后，点击托盘图标会显示**便携版**窗口。随后在图标上右键选择 **Exit**，图标消失；通过任务管理器重启 Windows 资源管理器后，图标重新出现，但点击它显示的是 **Store 版** 窗口。

目前怀疑多个安装实例共用托盘 GUID 或通知区域身份，导致 Explorer 重启后由仍在运行的实例重新注册图标。这个原因尚未验证；目前记录的是复现顺序和观察结果，不能据此确认 GUID 冲突。

## 参考资料

- [Codex 官方离线部署文档](https://learn.chatgpt.com/zh-Hans/docs/enterprise/windows-deployment?deployment=user&user-source=offline)
- [Codex 官方认证说明](https://developers.openai.com/codex/auth)
- [GitHub 便携版项目](https://github.com/AVA-2568/codex-desktop-portable)
- [没有 Store 安装 Codex](https://www.cnblogs.com/DarkKandaoMaster/p/23392737)
- [Microsoft Store 页面](https://apps.microsoft.com/detail/9plm9xgg6vks?hl=zh-CN&gl=CN) / [Store 下载链接查询](https://store.rg-adguard.net/)
