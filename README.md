# Codex Profile Manager

Codex Windows 便携版启动器：支持多开、使用多个 API key，每份配置和数据独立保存，启动时自动检查更新。

## Quick start

### 下载便携包

从 GitHub Releases 下载 `Codex-Profile-Manager-v*.exe`，放到希望保存数据的文件夹后双击运行。首次运行会在 EXE 旁边创建 `codex-portable-multi-launcher` 文件夹并解压启动器文件；之后直接运行管理器即可。这个发行 EXE 不包含任何本机 profile、API key 或 Codex 应用文件，避免把个人数据打进包里。

如果本机已经安装了对应版本的 Store 版，启动时可以直接从本机复制应用；否则会按提示联网下载约 750 MB 的官方安装包。

### 本地启动

双击根目录的 **`Manager.cmd`** 打开图形管理器。也可以继续使用 `Start.cmd` 和 `Stop.cmd` 命令行脚本。

图形管理器可以新建 profile、编辑 API 地址和 key、模型参数，启动 profile，向窗口发送关闭请求，或在确认后强制停止该 profile 的全部便携进程。列表会自动刷新运行状态；启动仍经过 `Start.ps1`，因此会执行现有的版本检查和更新流程。

如果使用命令行方式，将 `Start.cmd`、`Start.ps1`、`Update.ps1` 和 `Processes.ps1` 放在便携版根目录；需要命令行停止操作时，再放入 `Stop.cmd` 和 `Stop.ps1`。

1. 双击 **`Start.cmd`**。
2. 本地还没有 `app` 时，启动器会先检查本机 Store 版；如果找到，会显示“环境准备中”和复制进度，直接从本机复制应用，不请求远端版本，也不下载网络安装包。找不到 Store 版时才检查更新；若远端检查失败，只记录日志并继续启动。发现新版本时会展示**当前版本和最新版本**，并检查本机是否已有相同版本的 Store 版。若有，会提示本次直接从本机复制、无需联网下载；没有则提示需要联网下载约 750 MB。选择“现在更新”开始更新，或“忽略这个版本”继续启动并记住该版本；同一版本之后不再提示，新版本发布后会重新提示。没有更新则直接进入 profile 选择。
3. 首次使用选择 **“新增 profile”**，填写名称后缀、API base URL 和 API key，再点击 **“创建并启动”**。
4. 以后启动时选择已有 profile 即可。

同一个 profile 同时只能运行一份。再次启动已运行的 profile 时，启动器会向现有实例发送显示窗口的请求；不同 profile 可以同时运行。若后台实例无法唤回，可用 `Stop.cmd` 停止对应 profile 后再启动。

要关闭从当前便携目录打开的 Codex 窗口，双击 **`Stop.cmd`**，列表会显示窗口对应的 **profile 名称**、标题、PID 和窗口标识；没有可见窗口但仍在运行的 profile，会列为 **“后台运行（无可见窗口）”**。输入编号选择对应窗口或后台实例，输入 `a` 停止全部，输入 `q` 或直接回车取消。脚本只检查根目录 `app` 文件夹中的程序；无法识别归属的后台进程显示 `（未知 profile）` 并按 PID 单独列出。

选择单个窗口时，只向该窗口发送关闭请求，最多等待 45 秒，不会强制结束它所在的进程，避免影响同进程的其他窗口。窗口可能关闭到托盘，后台进程仍会运行。选择 `a` 时，会尝试关闭全部窗口；若 45 秒后仍有进程，会询问是否强制停止。

关闭窗口后想完全退出该 profile，可再次运行 `Stop.cmd`，选择它的后台实例，再输入 `y` 确认，脚本会直接强制停止该 profile 的后台进程，不等待 45 秒，也不影响其他 profile。未知归属时只停止选中的 PID；如果确认期间该实例重新出现窗口，脚本会取消停止并提示重新选择。

例如，名称填写 `default`，数据就保存在根目录的 `profile-default` 中。没有 `app` 时，也可以通过 `Start.cmd` 接受下载安装。

也可以直接复制已有的 profile 目录来新建，无需通过程序的“新增 profile”。例如，将 `profile-default` 完整复制为同一根目录下的 `profile-other`，启动器会自动识别。复制会保留原 profile 的配置、API key 和桌面数据；需要不同 API 地址或 key 时，修改新目录中 `codex-home/config.toml` 和 `codex-home/auth.json` 即可。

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

已有 `default` profile 后，把 `Start.cmd` 复制为 **`Start-名称.cmd`**，将“名称”换成已创建的 profile 后缀。例如，`Start-default.cmd` 会直接启动 `profile-default`，跳过 profile 选择。其他 profile 同样按此命名。

也可以显式传入参数；参数优先于文件名。指定 profile 后仍会先检查更新。

```powershell
.\Start.cmd -Profile default
.\Start.ps1
.\Start.ps1 -Profile default
```

## How it works

基于官方 MSIX 安装包，共用一份应用，通过独立的 `CODEX_HOME` 和桌面数据目录隔离各个 profile。直接读取 `app.asar` 版本并对比官方更新信息，下载、解包和替换均在便携目录内完成，提供进度条并保留一份旧版备份。

### profile 与目录结构

所有 profile 直接放在根目录；每个 profile 都有独立的 `codex-home` 和 `desktop-data`，共用 `app`。

```text
codex-portable-multi-launcher/
├── Start.cmd
├── Manager.cmd                      # 打开现代化图形管理器
├── Manager.ps1                      # profile 管理界面与操作逻辑
├── manager.ico                      # 管理器窗口与发行启动器图标
├── Start-名称.cmd                   # 复制 Start.cmd；名称为 profile 后缀，检查更新后跳过选择直接启动
│                                    # 例如 Start-default.cmd 对应 profile-default，启动时跳过 profile 选择，仍会先检查更新。
├── Start.ps1                        # profile 与启动逻辑
├── Update.ps1                       # 更新检查、下载、解包与替换
├── Processes.ps1                    # 识别进程所属 profile，防止同一 profile 重复启动
├── Stop.cmd                         # 关闭窗口、停止指定 profile 后台实例或全部 Codex
├── Stop.ps1                         # 按 app 路径筛选进程，列出 profile 的窗口与后台实例
├── app.log                          # 追加记录启动和更新日志
├── ignored-version.txt              # 可选：记录已忽略的远端版本
├── app/                             # 当前应用
│   └── ChatGPT.exe                  # 桌面应用入口
├── app.backup-26.1209.22210.0/      # 上一次应用备份（更新后生成）
├── profile-default/
│   ├── codex-home/                  # 模型与 API provider 配置、auth.json
│   └── desktop-data/                # 桌面应用数据
├── profile-other/                   # 其他 profile 同样直接放在根目录
│   ├── codex-home/
│   └── desktop-data/
└── .update-随机标识/                 # 更新期间临时存在
```

### 发行 EXE

维护者可以运行 `tools\Build-Release.ps1` 生成自解压便携启动器。它只打包启动脚本、管理器和文档，不包含 `app`、`profile-*`、日志或更新状态文件。

```powershell
.\tools\Build-Release.ps1 -Version 1.0.0
```

生成的 EXE 和 SHA-256 校验文件位于 `dist\`。将 EXE 上传到 GitHub Release，用户下载后即可随处运行；运行目录旁会自动生成独立的数据目录。

仓库已配置 GitHub Actions。提交并推送版本 tag 后，会在 Windows runner 上自动构建并发布附件：

```powershell
git tag v1.0.0
git push origin v1.0.0
```

启动时将 `CODEX_HOME` 指向所选 profile 的 `codex-home`，将桌面数据目录指向该 profile 的 `desktop-data`，并指定便携目录内的 `codex.exe`。

通过进程启动参数中的 `--user-data-dir` 识别 profile；没有该参数的子进程沿父进程查找归属。启动器用 profile 路径对应的互斥锁防止同时启动，并在修改配置前、启动应用前检查已有进程。无需保存 PID 或锁文件，复制 profile 目录不会带入旧的占用记录。

### 更新流程

首次启动且本地还没有 `app` 时，启动器会先检查当前用户是否已经安装可用的 Microsoft Store 版。如果找到，会直接从本机复制应用文件，显示“环境准备中”和复制进度，整个过程跳过远端版本请求和 MSIX 下载。只有本机没有可用 Store 版时，才请求官方 `windows-store-update.json` 中的 `releaseVersion`，再与本地 `app/resources/app.asar` 内 `package.json` 的版本比较。

```mermaid
flowchart TD
    A{本地已有可用 app?} -->|否| B[检查本机 Store 版]
    B -->|找到| F[显示环境准备中 / 复制应用文件]
    B -->|没有| C[请求官方 releaseVersion 并比较]
    A -->|是| C
    C --> D{有更新?}
    D -->|否| P[选择 profile 或使用指定 profile]
    D -->|是| E[检查本机 Store 是否有相同版本]
    E --> G{展示版本号与更新方式}
    G -->|忽略，已有 app| P
    G -->|忽略，尚未安装| X[结束启动]
    G -->|是，本机有相同 Store 版| F
    G -->|是，本机没有对应版本| H[关闭便携进程并下载 MSIX / 显示进度条]
    F --> J[备份旧 app / 同卷替换新 app]
    H --> I[检查包内版本并解包]
    I --> J
    J --> K[清理更新临时目录并保留一份备份]
    K --> P[加载独立配置和数据 / 启动 Codex]
```

首次没有便携 `app` 时，只要本机有可用 Store 版，就直接复制最新的本地 Store 版本并启动，不再等待网络检查。复制窗口会显示“环境准备中”、进度百分比、已复制大小和文件数量。已有便携 `app` 或本机没有 Store 版时，才进入正常的远端版本检查；当远端发现新版本且 Store 版版本正好匹配时，更新提示仍会说明将从本机复制、无需联网下载。Store 版不存在、版本不匹配或无法读取时，使用下载 MSIX 的流程。

更新检查请求失败时只在控制台和 `app.log` 记录原因，然后继续进入 profile 流程。选择“忽略这个版本”会将远端版本号写入根目录的 `ignored-version.txt`；再次检查到相同版本时直接继续启动，远端版本变化后会重新显示更新提示。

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
- **启动 profile 后窗口仍未出现**：启动器会向后台实例发送唤回请求；若未能显示，用 `Stop.cmd` 选择对应的“后台运行” profile 并确认停止，再重新启动。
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
