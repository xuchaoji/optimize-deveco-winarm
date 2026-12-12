---
name: optimize-deveco-winarm
description: 'Use on Windows on ARM (ARM64) machines when DevEco Studio feels heavy because it runs under x64 emulation: slow hvigor builds, laggy ArkTS completion, high CPU/fan, or a request to "optimize DevEco on this Snapdragon/ARM laptop". Handles any install path: discovers every DevEco installation, deploys a version-matched ARM64 Node, redirects the IDE''s Node consumers (hvigor, ohpm, ace-server language service, per-project run configs), tunes JVM options, prunes heavy plugins by dependency graph, and applies OS-level fixes, all with backup, verification and rollback. Also explains why an ARM64 JBR swap does not work and how to re-verify that claim.'
---

# 优化 Windows ARM64 上的 DevEco Studio

DevEco Studio 没有官方 ARM64 构建，主进程只能跑在 x64 模拟层（Prism）上。**但 IDE 里最费 CPU 的子进程都是纯 JS**：hvigor 构建、ohpm、ArkTS/ArkUI 语言服务 `ace-server`。把它们换成官方 ARM64 Node，就把重负载移出了模拟层；再削减 IDE 自身开销（JVM 参数、插件、索引范围），是这台机器上能拿到的最大收益。

实测量级（骁龙 8cx Gen3 / 8C / 16 GB，任意工程，`clean` + `assembleHap`）：

| 指标 | x64 模拟 | ARM64 原生 | 倍数 |
|---|---|---|---|
| 全量构建 | 53 s | 21–26 s | 2.1–2.5× |
| JS 纯 CPU 负载 | 785 ms | 135 ms | 5.8× |
| 打开工程 | 135 s | 110–122 s | 1.1–1.2× |

移植到别的情况：只承诺"构建快一倍以上、补全不再卡、CPU 不再打满"，不承诺具体秒数。

## 硬性前提（不满足就停下来问）

1. `$env:PROCESSOR_ARCHITECTURE` 必须是 `ARM64`。x64 主机没有模拟层，本技能收益接近 0。
2. 必须找到目标安装：根目录含 `bin\devecostudio64.exe` 与 `product-info.json`。找不到就让用户给路径，**不要猜**。
3. 写入任何配置前 IDE 必须完全退出（`Get-Process devecostudio64` 为空）。IDE 运行中改 `vmoptions`/`other.xml`/`disabled_plugins.txt` 会在退出时被覆盖。
4. 所有改动先备份。用户没明确要求"帮我改"，只做 `Recon` 并给结论。

## 用脚本，不要手搓

脚本随技能放在 `scripts/deveco-arm64-optimize.ps1`（相对本 SKILL.md 所在目录）。它有五个子命令，彼此幂等：

```powershell
$S = "<本技能目录>\scripts\deveco-arm64-optimize.ps1"

pwsh -File $S Recon                                        # 只读：安装、架构、配置目录、冲突、运行状态
pwsh -File $S DeployNode -IdeHome '<IDE_HOME>'             # 部署版本对齐的 ARM64 Node 并冒烟 hvigor/ohpm
pwsh -File $S Apply     -IdeHome '<IDE_HOME>' -DisablePlugins
pwsh -File $S Verify    -IdeHome '<IDE_HOME>' -StartIde
pwsh -File $S Rollback  -IdeHome '<IDE_HOME>'
```

公共参数：`-NodeHome`（默认 `%LOCALAPPDATA%\DevEcoTools\node-arm64`）、`-StateDir`（备份与报告，默认 `%LOCALAPPDATA%\DevEcoTools`）、`-StateDir`、`-ProjectRoots`（不传则从最近工程列表推断）、`-HeapMb`（覆盖按内存推算的堆）、`-DryRun`（只打印计划）、`-Force`。

## 工作流

### 阶段 0 — 侦察，先看 `Recon` 的四件事

- **有几个 DevEco？** 桌面/开始菜单快捷方式、卸载登记表、`DEVECO_HOME`、常见安装根、PATH 都会被扫到。用户日常点的那个入口指向哪套，决定改哪套。
- **架构确认**：`product-info.json` 的 `launch[].arch`、`jbr/release` 的 `OS_ARCH`、`tools/node/node.exe` 的 PE 头。全是 x64 才对得上本技能。
- **配置目录 `dataDirectoryName`**：配置在 `%APPDATA%\Huawei\<dataDirectoryName>`，缓存/日志在 `%LOCALAPPDATA%\Huawei\<dataDirectoryName>`。**两个不同版本共用同一个 `dataDirectoryName` 是本技能最大的坑**，见"故障库"第 1 条，务必向用户点明。
- **vmoptions 是否可写**：Huawei 安装器通常给当前用户 FullControl，但不是必然。不可写就走"用户级 vmoptions + 《ENVVAR》_VM_OPTIONS"，并在报告里说清降级。

### 阶段 1 — 部署 ARM64 Node

`DeployNode` 做三件事，别绕开：

1. **对齐版本**：读 IDE 自带 `tools\node\node.exe -v`，下载**同一版本号**的 `node-<ver>-win-arm64.zip`。版本漂移会让 hvigor / ArkTS 的服务端版本校验出问题。
2. **多镜像**：npmmirror → cdn.npmmirror → nodejs.org 依次回退；`curl.exe` 失败再试 `Invoke-WebRequest`。企业代理环境先问清出口。
3. **PE 头校验**：解压后必须 `0xAA64`（ARM64），只信 `process.arch` 会漏掉拿错包的情况。然后跑 `hvigorw.js --version` 与 `ohpm.bat --version` 两个冒烟。

### 阶段 2 — 把 IDE 的 Node 消费者接过去（三条独立通路）

DevEco 有多个组件各自解析 node，缺一条就有一条链路仍在模拟层：

| 通路 | 落点 | 作用 |
|---|---|---|
| 系统属性 `-Dide.node.location=<NODE_HOME>` | `bin\devecostudio64.exe.vmoptions` | Huawei 的 `InnerToolsLocationUtil.getIdeNodeLocation()` 读它，是 hvigor 等工具的默认 node；也决定新工程的默认解释器 |
| `ace.nodejs.path` | `<CFG>\options\other.xml` 里 `PropertyService` 的 CDATA JSON，键 `keyToString` | ArkTS/ArkUI 语言服务 `ace-server` 的可执行文件，**编辑期最大的 CPU 消耗者** |
| `nodeInterpreter` | 各工程 `.idea\workspace.xml` 的 `<option name="nodeInterpreter" value="..."/>` | hvigor run 配置里写死的 node 路径，不改就一直在跑 x64 |
| 用户变量 `NODE_HOME` | 用户环境变量 | `ohpm.bat`、`hvigorw` 等命令行工具按它找 node |

注意：
- `other.xml` 写的是**目录**不是 `node.exe`；JSON 里反斜杠要双写；保留原文件的 BOM 状态；写完必须同时校验 XML 与内嵌 JSON，失败立刻回滚该文件。
- 工程里的旧值是形如 `C:/...\tools\node` 或 `$APPLICATION_HOME_DIR$\tools\node` 的目录，统一替换为 ARM64 目录，分隔符用 `/`。
- vmoptions 不支持注释行，只写裸参数。

### 阶段 3 — JVM 参数（按机器算，不要照抄）

- `-Xms1024m`，`-Xmx`：RAM ≥24 GB → 4096；12–24 GB → 3584；<12 GB → 2560。覆盖值用 `-HeapMb`。
- `-XX:ReservedCodeCacheSize=384m`（默认 512m 在模拟层上是浪费）。
- `-XX:ParallelGCThreads=min(4, cores/2)`、`-XX:ConcGCThreads=1`：8 核机器上别让 GC 抢走 node 构建需要的核。
- `-Didea.auto.reload.plugins=false`：省启动时的插件热重载扫描。
- 保留 IDE 原有的 `-XX:CICompilerCount=2`、`--add-opens`、`-Djna.*`、`-Dskiko.*` 等，只改堆/GC，别删别人的参数。

### 阶段 4 — 插件裁剪（按依赖图，不按 id 硬编码）

`-DisablePlugins` 时会：解析每个 `plugins\<dir>\**\*.jar` 里的 `META-INF/plugin.xml` 得到 id/名称/`<depends>`；用特征词（`codegenie`、`analyzer`、`profiler/insight`、`diagnostic`、`obfuscation`、`screenmirror`、`codelinter`、`codescanner`、`mcpserver`、`grazi`、`keymap`、`performanceplugin`、`copyright`、`configurationScript`、`subversion`、`transui`）挑候选；再把"被未禁用插件依赖的 id"全部保护起来，剩下的才写入。

永远保护：`com.huawei.ohos`、`com.huawei.harmony`（鸿蒙工程模型，禁了 UI 还在但 Run/Emulator 链路会残）、`com.huawei.deveco.hvigor`、中文本地化、`Git4Idea`、JSON/YAML/TOML/Properties/Terminal/EditorConfig。

连带效应是正常的：例如 trace 插件依赖 `diagnostic`，禁用后者会让前者被 IDE 自动停用。**不要**手工把这类型"被连带"的 id 也写进清单。

### 阶段 5 — 系统层（每项都要说明为什么）

- **电源方案**：`powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c`（高性能）。先 `powercfg /list` 确认该 GUID 存在，再设，设完回读确认。
- **释放内存**：WSA（`vmmemWSA`/`WsaClient`）与鸿蒙开发无关，常年占 2–3 GB；关掉能直接改善 IDE 的堆外压力。
- **Defender 排除**：需要管理员。可复用 IDE 自带的 `bin\defender-exclusions.ps1 <paths...>`，排除 IDE 目录、`NODE_HOME`、`.hvigor`、`.ohpm`、`%APPDATA%/Huawei`、`%LOCALAPPDATA%/Huawei`、工程根。**不要**替用户静默提权；给出一条可复制命令让他自己点。
- **启动优先级**：`start "" /high <exe>` 的 cmd 包装，子进程继承；只在构建密集时才有意义，当可选项给。
- **快捷方式**：`%ProgramData%\...\Start Menu` 下的 lnk 常需管理员，改不动就在用户级 `%APPDATA%\Microsoft\Windows\Start Menu\Programs\<Vendor>\` 建同名快捷方式（用户级优先生效），改完回读 `TargetPath` 确认。

### 阶段 6 — 验证，拿证据说话

`Verify` 会读 `<CACHE>\log\idea.log`（**只取最后一次 `IDE STARTED` 之后的片段**，日志是累加的，不切会话会读到历史）。必须全部通过：

| 检查 | 通过标准 |
|---|---|
| vmoptions | 本次会话 `JVM options:` 行含 `-Dide.node.location=<NODE_HOME>` 与预期 `-Xmx` |
| ArkTS 语言服务 | `RawCommandServerDefinition :` 里 ace-server 的可执行文件位于 `NODE_HOME` |
| 插件 | `Disabled plugins:` 条数与预期一致 |
| 鸿蒙插件保留 | 该行不含 `harmony` |
| 进程架构 | 至少一个 `node.exe` 的 PE 头是 `ARM64` 且路径在 `NODE_HOME` 下 |

再补两件事：用真实工程跑一次 `clean` + `assembleHap`，分别记录 x64 与 ARM64 的耗时给用户看数；`openProjectWholeStep` 可以读出打开工程耗时。

## 汇报要求

给用户：改了哪些文件（每条带备份路径）、每条改动的目的、前后数字、入口应该点哪个快捷方式、以及"下次升级 IDE 后要重做什么"。不要把中间探索过程倒给用户。

## 回滚

`Rollback` 用最近一次 `backup-<时间戳>` 恢复 vmoptions、`other.xml`、`disabled_plugins.txt`、各工程 `workspace.xml`，并清除 `NODE_HOME` 与可能的 `<ENVVAR>_VM_OPTIONS`。ARM64 Node 目录默认保留，避免用户下一次又要重下。

## 已证伪：换 ARM64 JBR 让整个 IDE 原生跑

别在这上面浪费时间，也别向用户承诺。判据（换机器也成立）：

1. 官方 `jbr-<ver>-windows-aarch64` 与 IDE 需要的 JCEF 不在一个包里：解包后 `bin\` 里没有 `jcef.dll` / `libcef.dll`，而 DevEco 的平台 UI 依赖它。
2. IDE 自带的 JBR 是华为定制构建（`-nomod`），官方 vanilla 不含其补丁。
3. 平台原生件全 x64：`lib\native\win-x86_64`、`lib\jna\amd64`、`lib\pty4j\win\x86-64`、`lib\skiko-awt-runtime-all\skiko-windows-x64.dll`，插件里还有 `opencv/openblas/ffmpeg ...-windows-x86_64.jar`。
4. `product-info.json` 只声明 `"arch": "amd64"`。

要复验：下载对应版本的 `jbr-*-windows-aarch64.tar.gz`，`tar -tzf` 里 grep `jcef.dll`，再对照上面四条。四条同时满足才有移植空间，属于改移植不是改配置。

## 故障库

1. **旧版 IDE 污染配置目录（最坑）**：两个安装若 `dataDirectoryName` 相同（例如 26.0.0.461 与 6.1.1.300 都用 `DevEcoStudio26.0`），启动低版本会把高版本插件判为不兼容并写进 `disabled_plugins.txt`，症状是优化版丢了 `harmony`、日志每秒刷 `EmulatorService ... emulatorProducts fail`、`DisabledPluginsState - Plugins to disable: [...]`。修法：退出所有实例 → 按"应当禁用的清单"重写 `disabled_plugins.txt`（可用 `Apply -DisablePlugins` 重新生成）→ 再启动。预防：只启动同一套，或给旧版单独 `idea.paths.selector`（其 `bin\idea.properties` 常属管理员，改不动就明确建议用户别点那个入口）。
2. **`$home` 是只读自动变量**：脚本里用 `$ideRoot` 之类名字，别用 `$home`。
3. **`other.xml` 写坏**：IDE 启动会报 `文档根元素 "application" 必须匹配 DOCTYPE`，或直接忽略设置。写前备份、写后同时校验 XML+JSON、失败立刻回滚。
4. **Node 版本不对**：hvigor 可能报引擎/依赖校验失败，或 ohpm 立即退出。版本对齐即可，别自己升级到更新的大版本。
5. **下载失败**：镜像全部 404/超时，常见于企业代理。让用户手动下载到 `%TEMP%\node-<ver>-win-arm64.zip`，脚本会复用缓存。
6. **vmoptions 只读**：走用户级文件 + `《ENVVAR》_VM_OPTIONS`，并说明"若该版本仍以安装目录内文件为准，需要管理员覆盖"。
7. **日志判读**：`idea.log` 跨会话累加，`Disabled plugins:` 会出现多次；务必从最后一次 `IDE STARTED` 之后取。
8. **改完没生效**：先确认改的是用户实际启动的那一套（`Recon` 的 `entry:`），再看是否 IDE 当时没退出、或该版本只认安装目录内 vmoptions。
