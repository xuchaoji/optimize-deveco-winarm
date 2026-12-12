# optimize-deveco-winarm

在 **Windows on ARM（ARM64）** 机器上，把 DevEco Studio 的 x64 模拟负载换成原生 ARM64 执行的可复用工具与技能。

DevEco Studio 没有官方 ARM64 构建，主进程只能跑在 Windows 的 x64 模拟层（Prism）上。**但 IDE 里最费 CPU 的子进程都是纯 JS**——hvigor 构建、ohpm、ArkTS/ArkUI 语言服务 `ace-server`。把它们切到官方 ARM64 Node，就把重负载移出了模拟层；再削减 IDE 自身开销（JVM 参数、插件、索引范围），是这个平台上能拿到的最大收益。

不写死任何机器路径：安装位置、Node 目录、备份目录、堆大小、可裁插件全部由参数或自动发现决定。

## 实测收益

骁龙 8cx Gen 3 / 8C8T / 16 GB，任意鸿蒙工程，`clean` + `assembleHap`：

| 指标 | x64 模拟 | ARM64 原生 | 倍数 |
|---|---|---|---|
| 全量构建 | 53 s | 21–26 s | 2.1–2.5× |
| JS 纯 CPU 负载 | 785 ms | 135 ms | 5.8× |
| 打开工程 | 135 s | 110–122 s | 1.1–1.2× |

换机器只承诺"构建快一倍以上、补全不再卡、CPU 不再打满"，不承诺具体秒数。

## 快速开始

需要 PowerShell 7（`pwsh`）。先只读侦察，确认它找到了你实际在用的那套 DevEco：

```powershell
git clone https://github.com/xuchaoji/optimize-deveco-winarm
cd optimize-deveco-winarm
$S = ".\scripts\deveco-arm64-optimize.ps1"

pwsh -File $S Recon
```

然后按需执行（写入前必须完全退出 DevEco）：

```powershell
# 1) 部署与 IDE 自带版本对齐的 ARM64 Node，并冒烟 hvigor / ohpm
pwsh -File $S DeployNode -IdeHome '<DEVECO_HOME>'

# 2) 写入配置（IDE 已退出）；-DisablePlugins 可选
pwsh -File $S Apply -IdeHome '<DEVECO_HOME>' -DisablePlugins

# 3) 启动并核对日志证据
pwsh -File $S Verify -IdeHome '<DEVECO_HOME>' -StartIde

# 回滚
pwsh -File $S Rollback -IdeHome '<DEVECO_HOME>'
```

`<DEVECO_HOME>` 是含 `bin\devecostudio64.exe` 与 `product-info.json` 的安装根目录，例如 `C:\Program Files\Huawei\DS-6.1.1.300`。

## 子命令

| 子命令 | 作用 | 是否写盘 |
|---|---|---|
| `Recon` | 发现所有安装、架构、配置目录、多安装冲突、运行状态、可回收资源 | 否（只写 `recon.json`） |
| `DeployNode` | 按 IDE 自带 node 版本下载 arm64 包，PE 头校验为 `0xAA64` 后落盘，并冒烟 `hvigorw.js --version` / `ohpm --version` | 是（仅 Node 目录） |
| `Apply` | vmoptions（JVM 参数 + `ide.node.location`）、`ace.nodejs.path`、各工程 `nodeInterpreter`、可选插件裁剪、用户变量 `NODE_HOME` | 是（全部先备份） |
| `Verify` | 只截取日志中最后一次 `IDE STARTED` 之后的内容，核对参数是否生效、语言服务是否走 ARM64、插件清单、node 进程 PE 头 | 否 |
| `Rollback` | 从最近（或 `-BackupDir` 指定）的备份恢复并清除用户变量 | 是 |

公共参数：`-NodeHome`（默认 `%LOCALAPPDATA%\DevEcoTools\node-arm64`）、`-StateDir`（备份与报告）、`-ProjectRoots`（不传则从最近工程列表推断）、`-HeapMb`、`-DryRun`、`-Force`。

`Apply -DryRun` 只打印计划，不落盘。

## 它到底改了什么

| 通路 | 落点 | 为什么必须改 |
|---|---|---|
| 系统属性 `-Dide.node.location=<NODE_HOME>` | `bin\devecostudio64.exe.vmoptions` | Huawei 的 `InnerToolsLocationUtil.getIdeNodeLocation()` 读它，决定 hvigor 等工具的默认 node，也决定新工程的默认解释器 |
| `ace.nodejs.path` | `<配置目录>\options\other.xml` 中 `PropertyService` 的 CDATA JSON | ArkTS/ArkUI 语言服务 `ace-server` 的可执行文件，编辑期最大的 CPU 消耗者 |
| `nodeInterpreter` | 各工程 `.idea\workspace.xml` | hvigor run 配置里写死的 node 路径，不改就一直跑 x64 |
| 用户变量 `NODE_HOME` | 用户环境变量 | `ohpm.bat`、`hvigorw` 等命令行工具按它找 node |

另外按机器算 JVM 参数（堆按内存分档、GC 线程按核数收窄）、按依赖图裁剪重插件，并给出电源方案 / WSA 内存回收 / Defender 排除 / 高优先级启动等系统层建议。

所有被改写的文件都先备份到 `%LOCALAPPDATA%\DevEcoTools\backup-<时间戳>`。

## 作为 DSH 技能安装

`SKILL.md` 是 DeepSeek Harness 的技能描述，`scripts/` 是它调用的工具。想让它成为当前会话可自动命中的技能：

```powershell
pwsh -File .\install.ps1
```

默认装到 `%USERPROFILE%\.dsh\skills\optimize-deveco-winarm`，可用 `-SkillsRoot` 指定别处。之后对 agent 说"帮我优化这台 ARM 机器上的 DevEco"即可命中。

## 验证标准

`Verify` 全绿才算成功：

| 检查 | 通过标准 |
|---|---|
| vmoptions | 本次会话 `JVM options:` 行含 `-Dide.node.location=<NODE_HOME>` 与预期 `-Xmx` |
| ArkTS 语言服务 | `RawCommandServerDefinition :` 里 ace-server 的可执行文件位于 `NODE_HOME` |
| 插件 | `Disabled plugins:` 条数与预期一致，且不含 `harmony` |
| 进程架构 | 至少一个 `node.exe` 的 PE 头为 `ARM64` 且路径在 `NODE_HOME` 下 |

## 它刻意不做的事

**不替换 JBR。** 让整个 IDE 原生跑看起来更彻底，但实测不可行，四条判据：

1. 官方 `jbr-<ver>-windows-aarch64` 不含 `jcef.dll` / `libcef.dll`，而平台 UI 依赖 JCEF；
2. DevEco 自带的是华为定制 JBR（`-nomod`），官方 vanilla 不含其补丁；
3. 平台原生件全是 x64：`lib\native\win-x86_64`、`lib\jna\amd64`、`lib\pty4j\win\x86-64`、`lib\skiko-awt-runtime-all\skiko-windows-x64.dll`，插件里还有 `opencv/openblas/ffmpeg ...-windows-x86_64.jar`；
4. `product-info.json` 的 `launch` 只声明 `"arch": "amd64"`。

要复验：下载对应版本的 `jbr-*-windows-aarch64.tar.gz`，`tar -tzf` 里 grep `jcef.dll`，再对照上面四条。四条同时满足才有移植空间，那属于代码移植而不是改配置。

## 常见坑

1. **两个安装共用配置目录**：若 `product-info.json` 的 `dataDirectoryName` 相同（例如 26.0.0.461 与 6.1.1.300 都用 `DevEcoStudio26.0`），启动低版本会把高版本插件判为不兼容并写进 `disabled_plugins.txt`。症状：优化版丢了 `harmony`、日志每秒刷 `EmulatorService ... emulatorProducts fail`。`Recon` 会报这个冲突；修法是退出所有实例后用 `Apply -DisablePlugins` 重新生成清单。
2. **日志是累加的**：`idea.log` 跨会话追加，`Disabled plugins:` 会出现多次，必须从最后一次 `IDE STARTED` 之后取。
3. **vmoptions 只读**：Huawei 安装器通常给当前用户完全控制，但不保证；不可写时脚本降级为用户级文件 + `<ENVVAR>_VM_OPTIONS`，并在输出里说明。
4. **Node 版本要一致**：与 IDE 自带版本对齐，别自行升大版本，否则 hvigor / ArkTS 的服务端版本校验会出问题。
5. **插件连带禁用是正常的**：trace 插件强制依赖 `diagnostic`，禁用后者会让前者被 IDE 自动停用，不要手工再写一遍。`optional="true"` 的依赖只降级、不阻止，脚本会单独提示。
6. **`$home` 在 PowerShell 里是只读自动变量**，脚本里一律用 `$ideRoot` 之类的名字。

## 环境要求

- Windows 11 / Windows 10 on ARM64（`PROCESSOR_ARCHITECTURE=ARM64`）
- PowerShell 7+
- 目标 IDE 根目录含 `bin\devecostudio64.exe` 与 `product-info.json`
- 写入配置时 DevEco 必须完全退出；需要管理员的操作（Defender 排除、部分安装目录）脚本不会自行提权，会在输出里给命令

## 许可

未附许可文件。需要开源授权时自行添加（如 MIT）。
