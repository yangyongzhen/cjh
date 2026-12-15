# CHANGELOG
## [v1.6.29] - 2026-12-15

### 优化(工具 schema loadout 与执行纪律)

- 新增 `tool_profile` 配置：默认 `all` 保持兼容，`chat`、`read`、`code` 可裁剪发送给模型的工具 schema，执行注册表和安全检查保持完整。
- 工具 schema 按名称稳定排序，减少跨轮和跨会话的前缀抖动；新增 profile、未知配置回退和执行注册表保留的回归测试。
- 收紧默认 Agent 工作纪律：先定位再读取、批量执行独立调用、避免重复读取、失败后诊断修复并验证。
- Bash 管道前段失败现在以机器可读错误返回，`ToolResult.isError` 正确反映失败。
- 验证：libs 293/293、项目测试 891/891、`cjpm build` 通过，mock JSON 端到端通过。

## [未发布] - 2026-11-26

### 优化(Web 对等：逐轮性能面板 / 子代理分列 / 缓存口径)

- **协议 v8 `round_metrics`**：每轮一次推送 `round / model_ms / tool_ms / prompt_tokens / completion_tokens / cached_tokens / cache_hit_pct`，与 TUI `/stats`、`--mode json` 同源；缓存命中率由服务端计算，`prompt_tokens=0` 返回 0，客户端不重复除零。
- **Web 逐轮性能面板**：页内 `/stats` 展开，显示每轮「模型/工具墙钟 · 输入→输出 token · 缓存命中%」与本回合合计；新回合/切会话清空，折叠时照收数据。
- **子代理工具不再混入主对话**：`Agent.onSubagentTool` 结构化事件（agentId/label/args/result/diff）经 `Channel.sendSubagentTool` 复用 `tool_start`/`tool_result` 帧（带 `agent_id`/`agent_label`），Web 按 agent 多列渲染并自动展开首个子代理；TUI 既有回调不变。
- **总结条缓存率修正**：`done.summary.prompt_tokens` 新增（v8），Web 以 prompt 为分母；旧口径 `cached / (prompt+completion)` 会把命中率稀释到接近 0。
- **SSE finish_reason 后的 usage 不再丢**：`SseParser` 见到 `finish_reason` 后先解析完当前 TCP 块；若 usage 在后续块到达，进入 800ms 收尾窗口（把传输层单次读超时压到该值）继续读，拿到 usage/`[DONE]` 立即结束，没数据也快速收尾。OpenAI `stream_options.include_usage` 的 usage 与 `[DONE]` 无论同块还是分包都不会被丢弃 → token 不再退回字符估算、缓存命中率不再恒 0。新增同块与分包两例（`testSseFinishReasonKeepsUsageInSameChunk`、`testSseFinishReasonThenUsageInNextChunk`），无 `[DONE]` 聚合网关仍在毫秒级结束。
- **验证**：真实 Web 假端点回合（父 task → explore 子代理 grep → 收尾）确认 2 轮指标、子代理单列与工具结果渲染；空 `prompt` 不伪造缓存。

## [v1.6.24] - 2026-11-26

### 修复与可观测性(配置目录空串、每轮模型/工具耗时)

- **`CJH_CONFIG_DIR=` 空串启动崩溃**：旧实现把空串当有效覆盖，`configDir=""`、`settingsPath="/settings.json"`，`ensureDirs()` 对空目录 `Directory.create` 抛异常；空白串（空格/制表符）同样中招。新增纯函数 `resolveConfigDir()`：trim 后非空才采用，否则回落 `$HOME/.cjh`，Windows 分隔符与显式路径单测覆盖。回归 `ConfigDirResolveTest`。
- **每轮耗时拆分**：`RoundMetrics` 记录 `modelMs` / `toolMs`，`Agent` 每轮（含纯文本收尾轮）回调一次 `onRoundMetrics`；回合摘要 `modelMs`/`toolMs` 为各轮之和（原 `durationMs` 含压缩等开销，不能直接归因）。真实长任务里"等模型"和"等工具"体感完全不同，只看总耗时会误判瓶颈。
- **TUI 状态行与 `/stats`**：状态行在轮次后追加「上轮 模型 x / 工具 y」，明确标注上轮避免当成实时值；`/stats` 列出本回合每轮「模型/工具墙钟 · 输入/输出 token · 缓存命中%」，切会话或新回合清零。`fmtElapsedShort` 提到 `cjterm`，状态行、回合总结条、`/stats` 共用同一格式。
- **回合总结条与 `--mode json`**：总结条追加模型/工具耗时；`usage.model_ms` / `usage.tool_ms` 输出给脚本与 CI，便于自动核对性能回归。
- **回归**：`TokenFmtTest.testElapsedShortFormat`（ms/秒形态）、`TuiAppKeyTest.testRoundMetricsLineAndStatsHistory`（每轮行、无 usage 不伪造缓存、新回合清空）、`RoundMetricsCallbackTest`（慢模型 + 慢工具各 25ms：每轮恰好一次、round 递增、模型/工具耗时分别可测且等于总和、token/缓存不串轮）、`testSuccessCarriesUsageAndExitZero` 锁 `model_ms`/`tool_ms`。

### 优化(长任务第四轮：Anthropic 提示词缓存与稳定工具前缀)

- **Anthropic prompt caching**：请求体默认打 `cache_control: {"type": "ephemeral"}` 断点——有 system 时标在 system 文本块（覆盖 tools + system 前缀），无 system 时标在最后一个 tool 定义；每条请求的最后一个消息块也打断点，工具循环下一轮可直接复用整段历史。官方按前缀命中，短提示自动跳过，不改变语义。第三方代理拒绝 `cache_control` / system 数组时，`settings.json` 设 `"prompt_cache": false` 退回旧请求形状（默认 `true`）。
- **Anthropic usage 归账**：流式累计 `message_start` / `message_delta` 的 `input_tokens`、`cache_creation_input_tokens`、`cache_read_input_tokens` 与 `output_tokens`；`promptTokens = 三者之和`，`cachedTokens = cache_read`，代理不回 usage 时退回字符估算，不再恒为 0。
- **工具前缀稳定**：`ToolRegistry.specs()` 按工具名稳定排序，消除 HashMap 迭代顺序抖动；system prompt 的工具说明与 API `tools` 数组跨会话字节一致，OpenAI/DeepSeek/Anthropic 的前缀缓存才可能命中。
- **回归**：`P1aAnthropicBodyTest` 覆盖 system/tool 断点位置与关闭开关后的旧形状；`AnthropicUsageTest` 覆盖缓存 token 汇总、缺失 usage 回退与字符串数值；`PromptCacheConfigTest` 覆盖默认值、落盘/重载与非法类型；`RegistryTest.testSpecsAreSortedByName` 锁死排序。
- **门禁**：根包 **875/875**、6 库 **286/286**、TUI PTY **115/115**、`--mock` 端到端 `FINAL-DONE`、`cjpm build` 仅 5 条既有 `--static` 驱动提示。

### 修复(长任务评测：写域、占位符、中断与目录缓存)

- **子代理失败不再冒充成功**：`task` 结果原本一律 `isError=false`，父代理会把 `failed` / `timeout` / `budget_exceeded` 当结论继续推进。现在非 `ok` 状态返回 `isError=true`，失败文本带 provider 的 `errorCode/errorMessage` 根因；失败派发也不再追加「外包不划算」路由提示。回归 `testTaskToolFailureStatusIsError` 与失败传播用例。
- **DAG 把 bash/未知工具当全写哨兵**：`bash` 的命令字符串不是路径键，旧实现让它与 `write_file` 永不冲突而并发；未知工具同样无边并发。现在两者都用 `"**"` 写哨兵，与所有 writer 及同批其它 bash 串行。回归 `testDagBashSerializesWithWritesAndUnknownTools`。
- **task scope 不再被 shell/技能/MCP/插件工具绕过**：`writeScope` 原先只检查带 `path` 参数的文件工具，子代理用 `bash`（`sed -i`/`git checkout`）、声明式技能工具、MCP 工具或插件脚本即可改任意文件。现在 scope 非空时，`bash` / `bash_start` / `DeclarativeTool` / `McpTool` / `PluginTool` 一律拒绝并给出改法（用带 `path` 的写工具，或交父代理执行 shell）；MCP/插件自报 `readOnly` 也不放行——服务端/脚本可以谎报，参数 schema 不构成写路径证明。capability 默认宽松语义不变，scope 只收窄。回归 `WriteScopeSurfaceTest` 的 bash/声明式/MCP/插件拒绝用例，以及无 scope 时 MCP 仍转发到客户端的对照用例。
- **声明式工具占位符从未替换**：`DeclarativeTool` 用 `"${" + k + "}"` 构造占位符，Cangjie 把 `"${"` 当成插值起始，实际 `ph` 是字面量 `" + k + "`，所有技能工具的 `${arg}` 都替换不到，命令空跑输出。改为 `"$" + "{" + k + "}"`；回归 `testDeclarativeToolQuotesArguments` 同时验证 `safe; touch …` 保持字面量、带引号模板不多一层引号。
- **声明式工具占位符二次替换**：旧实现按 `argSpecs` 顺序逐个 `replace`，先插入的参数值里若含 `${另一个参数}`，后一次 `replace` 会把它再次展开；展开后的 `shellArgQuote` 单引号被撑破，参数里的 `$(…)` 变成可执行命令。改为 `expandDeclarativeCommand` 单趟扫描原模板：每处占位符只处理一次，插入值不再参与扫描；`"${x}"` / `'${x}'` 吃掉引号的语义保留。回归 `DeclarativeExpandTest`（互含占位符、引号形式、未知/缺失参数）与 `testDeclarativeToolQuotesArguments` 的双 marker 命令执行用例。
- **中断后不再启动后续拓扑组**：原实现只在收集并发结果时检查中断，已中断仍会 spawn 下一组工具，并把结果留空；空 `ToolResult("", false)` 会被模型当成成功空输出。现在组边界直接跳过整组并回填「未执行」错误；DAG 有环未覆盖的调用也报错而非静默成功。回归 `InterruptGuardTest.testInterruptSkipsRemainingGroups`。
- **目录结果不缓存**：`glob` / `list_dir` / `grep <dir>` 以目录路径为键缓存，而目录 mtime 只在直接子项增删时变化，孙文件修改完全不触发失效，长任务会一直看旧列表。`storeToolCache` 现在只缓存常规文件结果。回归 `ToolResultCacheTest.testDirectoryResultsAreNotCached`。
- **重名注册先到先得**：插件/技能/MCP 后加载时不能静默覆盖内置工具（否则审批面可被替换），`ToolRegistry.register` 保留首个注册并告警；回归 `testDuplicateRegistrationKeepsFirst`。
- **explore 轮次可配**：settings 新增 `explore_max_iterations`（默认 8，worker 仍 5），只读调查常在 6–8 轮才收敛；`task` 结果头追加实际模型名，便于确认 explore 快模型路由是否生效。回归 `ExploreConfigTest` 解析/默认值与 `testSubagentConfigInheritsCapabilityAndIsolatesSpill`。
- **门禁**：根包 **871/871**、6 库 **281/281**、TUI PTY **115/115**、`--mock` 端到端 `FINAL-DONE`、`cjpm build` 仅 5 条既有 `--static` 驱动提示。

### 优化(长任务第三轮：只读工具缓存 / DAG 写域重叠 / 工具进度)
- **回合内只读工具结果缓存**：`Agent` 对 `read_file` / `grep` / `glob` / `list_dir` 以「工具名 + 完整参数」为键缓存成功结果，同一回合内重复调用直接回填，省掉重复磁盘读取与正则扫描；错误结果不缓存。缓存条目同时记录解析后路径的 `lastModificationTime`，命中前 stat 一次——用户/外部进程在两轮之间改了文件会按未命中重读；Agent 自己的写工具（`write_file`/`edit`/`bash` 等非只读工具）执行后仍整表失效。缓存严格按回合隔离，`run()` 开头清空，不跨回合复用。
- **DAG 写域按 glob 语义判重叠**：`resourceConflict` 不再只比字符串。字面路径相等即冲突；一方 glob 用 `Capability.globMatch` 判另一方是否落在域内；双方 glob 取静态前缀，存在包含关系即视为可能重叠（保守串行）；`**` 写哨兵与所有资源冲突，只读资源之间不冲突。修复 `src/a/*.cj` 与 `src/**` 字符串不等却被并发写同一批文件。
- **状态栏工具/审批进度**：状态行新增本 run 累计工具数、执行中工具名（并发时显示并行数）与排队审批数；长任务轮次不变时也能看出仍在推进，无需展开日志。
- **缓存新鲜度补强**：条目同时比 `size` 与纳秒级 mtime；命中前的 stat 移出全局缓存锁，避免同批并发只读在锁上串行。DAG 依赖只比较 `j < i` 半程，去掉反向重复计算。
- **`--mode json` 缓存指标**：`usage.tool_cache_hits` 输出本回合缓存命中数，脚本/CI 可直接核对去重是否生效。
- **回归**：`ToolResultCacheTest` 覆盖重复命中、写后失效、不同参数不共享、外部改文件按 mtime 失效、错误不缓存；DAG 重叠/不相交/哨兵用例与状态栏纯函数用例同批更新。真实模型 A/B：同一「四文件各读两遍」任务，新二进制命中 4 次（`usage.tool_cache_hits=4`），旧二进制无该指标。
- **真实长任务**：审查 `registry.cj` + `loop.cj` 的工具执行/缓存/并发，**7:52.72 / 50 轮 / 81 工具 / prompt 2,022,609 / 最大 RSS 150 MB**，产出 81 行报告；工具执行合计仅 11.96s（2.53% 墙钟），瓶颈在模型与上下文。该任务 0 次工具缓存命中（37 次 grep、36 次 read 参数各不相同），说明去重只对同参数重复读有效。
- **门禁**：根包 **857/857**、6 库 **281/281**（cjcfg 39 / cjconfig 7 / cjllm 57 / cjlog 1 / cjterm 152 / cjutil 25）、TUI PTY **115/115**、`--mock` 端到端 `FINAL-DONE`、`cjpm build` 仅 5 条既有 `--static` 驱动提示。

### 优化(路径契约 P0 + explore 快模型路由 P1-5)
- **文件工具锚定工作区根**：新增 `resolveFilePath()`（相对路径拼根 + 词法 `..` 归一化，不解析 symlink），read/write/edit/append/hashline/grep/glob/list_dir 全部走它并在结果回显绝对路径；bash 会话的 `cd` 不再改变文件工具解释基准。修长任务里 `bash cd src` 后 `read_file main.cj` 读到根目录、模型反复换路径重试。
- **Windows 路径匹配**：`capability.normalizePath/globMatch` 统一 `/` 分隔符，`C:\proj\src\*.cj` 可命中模型给的 `src/main.cj`。
- **写域 scope 解析**：task 的相对 `scope`（如 `src/agent/*.cj`）先按工作区根解析再与绝对路径比较；DAG 资源键同样归一，`./src/a/*.cj` 与 `src/a/*.cj` 不再被当成两个写域；显式 `scope="**"` 保留全仓库哨兵语义（与所有 writer 串行）。此前相对 scope 与绝对路径永不相等，会把合法写全部判成越界。回归 `testWriteScopeGlobResolvesAgainstRoot`、`testDagScopePathFormsNormalizeToSameResource`、`testExtractTaskScopeResources`、`testResolveFilePathIsLexicalAndRooted` 及绝对路径回显用例。
- **explore 快模型路由**：settings 新增 `explore_model` / `explore_base_url` / `explore_api_key`，只对 `subagent_type=explore` 生效；全空复用主 provider，`worker` 仍用主模型。独立于 `summary_model`（摘要模型可能不支持 `tool_call`），provider 统一走 `makeProviderFor`，OpenAI 兼容 / Anthropic / Ollama 均生效。
- **门禁**：根包 **848/848**、6 库 **281/281**（cjcfg 39 / cjconfig 7 / cjllm 57 / cjlog 1 / cjterm 152 / cjutil 25）、`--mock` 端到端 `FINAL-DONE`、`cjpm build` 仅 5 条既有 `--static` 驱动提示。

### 修复(收尾命令必须有界，避免坏 shell 拖死超时)
- **问题**：`BashSession` 超时后调用 `killProcessTree` / `cleanupPgFile`，这两处用 `executeWithOutput` 启动外部 shell（Git Bash / `taskkill`）且 `wait()` 无超时。shell 本身卡住时，收尾永远不返回，**超时提示也回不到模型**。Wine 实测：Cygwin 版 Git Bash 启动即挂，bash 工具设 10s 超时，整条命令却挂到外层 120s 被杀。
- **修复**：新增 `runBounded(exe, args, timeout)`，`launch` 后 `wait(timeout)`，超时 `terminate(force)` 并短回收；Windows 组杀/`taskkill`、POSIX 组杀、pid 文件清理全部改走它（各 2s 上限）。回归 `BashSessionBoundedTest`：`/bin/sleep 30` 在 1s 上限内返回、缺失可执行文件直接吞掉。
- **边界**：Wine 9.0 实测 `--version`/`--help`/`--mock`（`FINAL-DONE`）与真实模型 `write_file` 写 `Z:\tmp\cjh-wine-real\note.txt` 均通过；Git Bash 在 Wine 下 Cygwin 初始化失败，且无可用 `powershell.exe`，命令执行无法验证。真机 `bash`/`taskkill` 仍以 `scripts/test_win.ps1` 为准。
- **产物**：根包 **838/838**、6 库 **277/277**、TUI PTY **115/115**、`cjpm build` 5 条 `--static` 提示、`glibc_compat.sh --check` = `GLIBC_2.34`、`verify_dist.sh` 5/5。新产物：`cjh-linux-x64` 19,288,232 B（`8797ad6fa2bc…`）、Linux tar 6,556,227 B（`c62685969b40…`）、Windows exe 14,420,992 B（`ece8bd64c07a…`）、Windows zip 5,387,226 B（`97c436ee8eba…`）、selfcontained 8,469,721 B（`04824ee8be4e…`）；SHA 文件与官网前缀已同步。

### 修复(Windows: Alt+Enter 被终端全屏占用)
- **Windows 改用 Ctrl+Enter 提交/立即发送**:Windows Terminal 与 conhost 默认把 Alt+Enter 绑定为全屏切换,按键在终端层被消费,`ReadConsoleInputW` 收不到——cjh 的"忙时 Alt+Enter 中断并立即发送"在 Windows 上从未触发。Windows 后端现将 `Ctrl+Enter` 映射为同一 `ESC+CR` 序列;判定抽为平台无关 `winIsCtrlEnter` 并有回归 `testCtrlEnterDetected`。Windows 帮助/欢迎/入队提示与中英 README 同步,说明 Alt+Enter 被全屏占用;POSIX 行为不变。
### 优化(长任务第二轮:轮询升级 / TUI 角标 / 基准 / 提示去噪)
- **连续立即 poll 第 3 次自动提示 `wait_ms`**:`wait_ms` 已存在但模型可能不照做。`BackgroundTask` 只统计"明确没传 `wait_ms` 且任务未终态"的连续 poll,同一任务第 3 次在工具结果尾部追加一次 `wait_ms=60000`;改用等待或任务收尾即清零,不重复提示。回归 `testRepeatedImmediatePollsHintWaitMs`。
- **状态栏常驻后台角标**:`StatusBar.setBadge` + `fmtBgBadge` 新增独立分段 `后台 2/8`(上限 0 只显示用量),TUI 每帧按槽位账刷新。任务在后台跑、agent 不忙时也能看到;空角标不占位。cjterm 回归 `testFmtBgBadge`、`testStatusBarBadgeVisibleWithReadyStatus`。
- **capability 宽松提示去噪**:只有 commands/tools/fs/net/proc/approval 至少一段真非空才提示;空对象、仅 `identifier`、仅 `enabled:false` 不再误报。**不改变默认宽松语义**。cjcfg 回归补 3 种无规则形态。
- **可复现长任务基准** `scripts/bench_long_tasks.py`:wait(30s 日志,要求一次 `bash_poll(wait_ms)`)/ sqlite(测试红转绿且测试文件哈希不变)/ tui(完整 PTY);`--check` 不调模型,重跑先清夹具。真实模型实测:wait **5 轮 / 6 工具 / 39.6s**(`polls=1 wait_ms=yes`),sqlite **5 轮 / 6 工具 / 10.5s**(unittest 通过、测试文件未改)。
- **门禁**：根包 **834/834**、6 库 **273/273**（cjcfg 35 / cjterm 148）、TUI PTY **115/115**、`--mock` 端到端通过；`cjpm build` 仅 5 条既有 `--static` 驱动提示。

## [v1.6.23] - 2026-11-24

### 重新打包（2026-11-25，版本号不变）

#### 优化(TUI 消息块留白：连续工具轮次不再贴成一片)
- **问题**：连续工具调用/结果与下一条调用、助手回复之间没有空行；长任务里 `▶ 调用 → ↳ 结果 [+N 行] → ▶ 下一条` 首尾相接，实测 120 行输出看不出轮次边界（用户反馈：Linux 字体大小正常，但几轮显示没有空行、观感密集）。
- **修复**：`OutputView.ensureBlankLine()` 幂等保证内容以 `\n\n` 结尾（空输出不凭空造行、已有空行不叠加、未收尾行补两个换行）；TUI 在**工具调用块、流式回复首个增量、非流式回复落笔前**调用 `TuiBridge.sectionGap()`。工具块内部（`▶`/`●` 调用行与其结果）仍紧邻成组，只在块与块之间留白。
- **一致性**：工具结果摘要复用调用行的显示名（`BashPoll` 而非 `bash_poll`），同一块内不再大小写混排。
- **测试**：根包 **828/828**（新增 `testEnsureBlankLineIdempotentAndUnterminated`、`testBlankLineSeparatesToolBlocks`）；6 库 **271/271**（cjterm 146）；TUI PTY **114/114**；`--mock` 端到端 exit 0（命中 `FINAL-DONE`）；`cjpm build` 仅 5 条 `--static` 驱动提示。
- **重打包**：Linux 与 Windows 产物均包含同一修复（消息块留白）：`cjh-linux-x64` / `cjh-v1.6.23-linux-x64.tar.gz`、`cjh-windows-x64.exe` / `cjh-v1.6.23-windows-x64.zip` / `cjh-v1.6.23-windows-x64-selfcontained.zip` 及校验文件全部替换；tag `v1.6.23` 与 release `target_commitish` 同步到本提交。

### 优化(长任务：范围纪律 / 验证一次 / 管道口径)
- **最小范围写入系统提示**：小工具任务实测模型额外创建 `pyproject.toml`、`LICENSE`、`.gitignore` 并折腾 venv/`pip install -e .`，白烧 3 轮、6.8 秒工具时间。`## Work loop` 第 2 条新增：用户未要求且仓库未使用时，不添加打包、CI、许可证文件或虚拟环境。同题单次对照：**13 轮 / 20 工具 / 67.7s → 10 轮 / 15 工具 / 45.0s**，产物只含请求的包、测试与 README（单次运行，模型探索量仍有波动，不宣称普遍提速）。
- **验证只跑一次**：第 3 条明确“绿测之后仅源码/测试/配置变更才重跑，纯文档编辑不使结果失效；输出不全就重定向到日志再读，不要换包装重跑同一命令”。修正长任务里同一套 pytest 被反复重跑、或 `| tail` 后再重定向读取的浪费。
- **`| tail` 口径修正**：bash 工具描述不再一刀切禁止管道，改为“有限命令（测试/构建）可管道；服务器/后台任务因后代进程握着管道会挂起，必须重定向到日志”。
- **回归**：`DefaultSystemPromptTest` 锁死三条新纪律；cjcfg **35/35**、根包 **826/826**、6 库 **271/271**、PTY **114/114**、`--mock` `FINAL-DONE`。

### 优化(长任务：批量编辑 / 管道失败可见 / JSON 工具指标 / 失败详情展开)
- **`edit` 支持同文件多段替换**：新增 `edits=[{old_string,new_string,replace_all?}, ...]`，按顺序在内存中逐段应用，**任一段匹配失败/不唯一则整次不写盘**；与顶层 `old_string/new_string` 互斥。单段与多段共用同一条原子路径，返回每段替换摘要；`replace_all` schema 由字符串改为布尔，并兼容模型传 `"true"`/`"1"`。系统提示同步要求“同一文件 2 处以上改动一次调用完成”，减少一轮一 hunk 的往返。
- **bash 暴露管道中段失败**：会话包装先捕获 `PIPESTATUS` 再取末段退出码（赋值会刷新 PIPESTATUS），`PS/CODE` 均走独立 fd 3；最终命令 `code==0` 但前序段失败时，在结果尾部追加 `⚠ pipeline stage(s) failed…`。`false | true` 不再被误判为整体成功。回归用例 `BashPipelineStatusTest` 2 例（左段失败可见、全成功不提示）。
- **`--mode json` 每工具指标**：`tool_calls[]` 新增 `duration_ms` / `is_error` / `bytes`；耗时由 `Agent.onToolResultTimed` 按原始调用索引精确回传，替代调用方 `DateTime` 配对——并行同名工具不再错位。`onToolResult` 保留给既有回调。
- **TUI 失败工具自动展开**：`OutputView.appendFoldable(..., expanded)` 对 `isError` 明细强制可见，即使全局 `Ctrl+O` 处于折叠态；用户显式按 `Ctrl+O` 后强制展开清空。失败现场的报错/堆栈不用再手动展开。
- **降低提示噪音**：`write_file` 软警告阈值由 4000 字符/150 行提高到 12000 字符/300 行，4–10KB 的正常模板不再被误报截断风险；capability 宽松模式提示改为**按配置目录只显示一次**（marker `.capability-notice-shown`），并提示删除 marker 可重新查看。`Directory.create` 前先判存在，避免非幂等异常吞掉 marker 写入。
- **门禁**：根包 **826/826**、6 库 **271/271**、TUI PTY **114/114**、`--mock` 端到端 `FINAL-DONE`、`cjpm build` 仅 5 条 `--static` 驱动提示；`--mode json` 实跑确认 `duration_ms/is_error/bytes` 三个字段落盘。

## [v1.6.22] - 2026-11-24

### 新增(技能渐进披露：提示词只放索引，正文按需读取)
- **动机**：旧实现把启用技能的完整正文塞进 system prompt，再由 `prompt_skills_max_bytes` 裁剪。技能越多/越长，常驻上下文越大，多份大技能还会互相挤占；技能本质是"任务匹配后才需要的说明书"，不应全程占用 token。
- **索引注入**：`buildSystemPrompt` 现在只注入 `- **<name>**: <description>` 索引（含预算与启用状态），正文完全不进提示词。索引仍按名称升序、整条装或整条跳过，`prompt_skills_max_bytes` 改为约束索引段。
- **按需读取**：新增内置工具 `skill_load`，按名称返回技能正文与声明工具。只接受索引内**已启用**的技能；未知名称、禁用技能、路径分隔符/`..` 越界均明确报错。工具在所有入口（CLI/JSON/TUI/Web/子代理）注册，即使技能目录缺失也注册，由调用时给出可执行错误。`skill_load` 结果**豁免 6000 字符工具结果截断**——执行说明书被腰斩会直接丢步骤/禁止项；`read_file` 同理。
- **可观测**：`GET /api/skills` 保留 `injected`/`reason`，并将 `bytes` 明确为正文体积、新增 `index_bytes`（索引整行体积）；`over_budget` 只表示索引放不下，正文仍可被 `skill_load` 读取。
- **测试**：`SkillBudgetPlanTest` 4 例、`SkillListJsonTest` 2 例、根包 `CoreSkillsTest` 16 例（索引无正文、正文读取、未知/禁用/越界拒绝、目录缺失仍注册加载器、`/skills` 状态可见性）、`ScannedSkill` 构造与工具注册测试；另跑 `*Skill*` 过滤 25 例全绿。

### 修复(/skills 只显示「启用」，看不到索引为何未注入)
- **旧实现**：`/skills` 直接读 `c.enabled`，未启用显示「○ 禁用」，启用一律显示「● 启用」；`over_budget`（索引放不下）与正文为空的技能仍显示「启用」，用户看不出「列出来 ≠ 进提示词」。
- **同源状态**：`listSkills` 改为调用与 `buildSystemPrompt` 相同的 `planSkillIndex`，逐项显示「● 已注入索引 / ○ 禁用 / ○ 正文为空 / ⚠ 索引超预算（未注入）」，预算随 `prompt_skills_max_bytes` 一起显示。
- **可执行提示**：超预算行在**描述之前**给出「（正文 N B，仍可 skill_load）」——长描述会把尾部说明挤出 80 列终端；页脚缩短为「超预算只影响索引注入；正文仍可 skill_load。开关：settings.json 的 enabled_skills」。
- **测试**：根包 `testListSkillsShowsWhyNotInjected`（注入/超预算/禁用三态 + 预算与提示）+ TUI PTY 场景 `/skills` 超预算可见性；根包 **817/817**、libs **270/270**、PTY **114/114**。

### 修复(Web 会话看不到技能/AGENTS.md，issue #16)
- **根因**：`cjh web` 的会话由 `ChannelGateway.buildAgent` 创建，提示词取 `config.systemPrompt` 原值；CLI/JSON/TUI 走的 `buildSystemPrompt`（技能正文 + `AGENTS.md` + 项目记忆）在 Web 入口一次都没调用。`GET /api/skills` 只证明文件在磁盘上，模型上下文里没有。
- **修复**：`WebServer.promptBuilder` → `WebDistributor.enablePromptReload` → `ChannelGateway.promptBuilder`，每个 Web 会话建会话时现算组装提示词；`runWeb` 注入与其它入口同一个 `buildSystemPrompt`。
- **技能热加载**：新增 `POST /api/skills/reload`，返回 `{ok, refreshed, promptChars}`；`Agent.refreshSystemPrompt` 对空闲会话立即换装 system 消息，**回合运行中只记 pending、下回合 `beginRound` 前换装**（避免 provider 正在读 messages 时并发改写，也避免同一回合上下文前后不一致）。改技能不必重启进程。
- **验证**：真实进程 `cjh web`，仅加一条 `demo.md`（正文 `SKILL-BODY-MARKER-9F71`）后 `promptChars` 3969 → 4519，`POST /api/skills/reload` 正常、`GET` 明确回 `use POST`；`/api/capabilities` 已列出新路由。
- **测试**：`WebPromptInjectionTest` 5 例——组装提示词进 Web 会话、未注入时回退 base、空闲会话热刷新（含新建会话）、未注入时明确报不可用、回合运行中刷新延到下一回合。

### 修复(技能超预算静默丢弃，issue #16 补充评论)
- **旧实现**：`loadSkills` 先把所有技能拼成一个字符串，再由 `clipPromptSection` 按 `prompt_skills_max_bytes` 从末尾截断——超预算时最后几份技能整份消失、末尾一份还可能被切成半截，且没有日志或 API 状态。
- **新口径**：按**技能名升序**逐个尝试，把 `### Skill: <name>\n` 头部 + 正文 + 技能间空行计入预算；每份技能**整份装入或整份跳过**，跳过后面仍会继续尝试更小的技能；frontmatter 不计入。
- **可观测**：`buildSystemPrompt` 对 `over_budget` 技能打 `Log.warn`（含名称与字节数）；`GET /api/skills` 每项新增 `injected` / `reason`（`""` / `disabled` / `empty` / `over_budget`）/ `bytes`，`reason` 由与注入完全相同的规划器计算。
- **测试**：`SkillBudgetPlanTest` 4 例（确定性排序、整份跳过且后续小技能可注入、0 预算、头部/分隔符计费）+ `SkillListJsonTest` 2 例（API 字段、禁用技能）+ 根包 2 例文件级预算/禁用回归。

## [v1.6.21] - 2026-11-23

### 优化(长任务：64K 压缩阈值 / 并行提醒加码 / 无人值守测试审批)
- **压缩阈值默认 32000 → 64000**：128K 上下文模型下给长任务留出完整工作区；同题实测 64K 臂 prompt 179.0K、未触发压缩，32K 臂 203.7K/143s。`compact_token_threshold` 仍可配（0=禁用），用户 settings 显式值优先。
- **单工具提醒从"每回合一次"改为"第 2 / 第 5 轮各一次"**：只提醒一次时模型常忽略；第二次提高措辞强度（`必须在同一响应里批量发起`），仍只进模型上下文（`hiddenFromUser`），不污染用户对话/会话/压缩。
- **新增 `unattended_approval` 配置（默认 `deny`，只认 `tests`）**：无人值守（headless/长任务）下改测试断言仍默认拒绝；显式设 `tests` 后所有入口自动批准该写入，并在工具结果开头写入 `[无人值守审批] …` 审计说明，要求最终答复解释改了哪条断言。**只覆盖测试契约门禁，不绕过 capability 的 Deny 规则**；子代理继承父回合策略，避免同一任务中途卡审批。
**同题三臂实测**（post1 prompt，单次运行，模型探索量有波动）：

| 配置 | 轮次 | 工具 | 墙钟 | prompt/cache | pytest |
|---|---|---|---|---|---|
| 32K + 旧提醒 | 14 | 18 | 143.4s | 203,717 / 90.7% | 29 过 1 败 |
| 64K + 旧提醒 | 14 | 13 | 77.1s | 178,984 / 91.5% | **30 全过** |
| 64K + 新提醒 | 12 | 16 | 83.0s | 163,801 / 89.8% | **41 全过** |

64K 臂未触发 compaction；新提醒臂工具/轮次比 1.33（旧 0.93–1.29），并行度提升但总轮次仍受模型决策影响，不宣称单次必然提速。
- **无人值守端到端**：`tests/test_calc.py` 断言冲突场景，`unattended_approval=tests` 下 `edit` 被自动批准（结果带审计前缀）并 `pytest` 全绿；`deny` 下同一请求被拒、文件未改、模型明确报告"需用户批准"。

### 优化(长任务轮次效率与缓存可观测)
- **并行工具调用提示**：默认提示词新增 "Parallel calls" 纪律，并在 `read_file`/`grep`/`glob`/`list_dir`/`bash` 工具描述里明确"独立调用同一响应批量发"。实测长任务常一轮只调一个工具（读 5 个文件花 5 轮），把探索轮次浪费在串行上。
- **`--mode json` 工具心跳补耗时/体积**：`tool done` 行从只有工具名变为 `tool done: bash 2.3s 1.5KB (error)`。长任务里可直接区分"工具慢"还是"结果太大"，无需再猜。
- **提示词前缀稳定**：当前环境块移到 system prompt 末尾，日期只到天（`YYYY-MM-DD`）。此前后端日期带时分秒且环境块在最前，跨会话前缀从第一段就分叉，provider 前缀缓存命中率被无谓拉低。
- **TUI 状态行显示缓存命中率**：本 run 累计 `prompt`/`cached` 计算百分比，显示 `· 缓存 N%`（0% 不显示）；新一轮归零。长任务持续 0% 时能立刻看出提示词前缀不稳定。
- **轮次预算提前提示**：长预算（段上限 ≥20 轮）在剩余 5 轮时注入一次收束提示，要求完成当前步骤、优先产出可验证结果，不再开新探索；有未完成待办时不提示（段末会续段，避免两条指令打架）。`max_iterations` 仍是唯一配置项。
- **一次工具调用只确认一次**：`capability.approval` 命中工具名（如 `bash`）时，工具域确认后命令域/文件域不再重复弹窗；实测一次 bash 要按两次 `y`，用户以为陷入审批循环。**Deny 仍逐层生效**——已确认的是“允许该工具”，不是放弃命令黑名单/路径排除。新增 `ApprovalGateTest` 3 例（单次确认、拒绝不执行、审批后仍拦危险命令）与 Web 通道同类用例。
- **工具描述瘦身**：`bash`/`read_file`/`write_file`/`append_file`/`grep`/`edit`/`hashline_edit`/`todo_write`/`bash_start|poll|kill`/`task` 的 spec 去掉重复解释，保留全部硬约束（`| tail` 会挂、read_file 优先、write_file 一次写完整、测试是契约等）。固定 system prompt 从 **6,846 → 6,218 字符（-628，-9.2%）**，每轮少付约 160 token；工具 schema 合计 14,015 字符。
- **TUI 缓存显示回归**：`CJH_MOCK_USAGE=prompt:cached` 让 mock 响应带 usage，PTY 场景断言状态行真实显示 `缓存 50%` 与 `第 2 轮`，避免只测纯函数。
- **审批拒绝端到端**：mock 新增 `CJH_MOCK_DANGER=1`，第 2 轮发 `rm -rf`、第 3 轮改发安全只读命令；PTY 场景验证用户拒绝删除后 agent 继续执行安全方案并完成回合，而不是卡死或重复请求同一危险操作。

### 修复(会话恢复丢失工具调用)
- **恢复会话必须还原 `assistant.tool_calls`**：`SessionStore.parseMessage` 过去只解析 `role`/`content`/`tool_call_id`，把 assistant 的 `tool_calls` 静默丢掉；恢复后 tool 结果成了孤儿，发上游前只能丢弃，模型重启后完全不知道上一轮读过哪个文件、跑过哪条命令。现按 OpenAI 形状还原 `id`/`name`/`arguments`（参数已损坏时保留调用名、参数按空对象恢复），并新增 `SessionStoreTest.testAssistantToolCallsRoundTrip` 锁住配对。

### 测试
- 新增/更新：`CorePromptAssemblyTest`（环境块置底、日期稳定到天）、`JsonHeartbeatTest`（耗时/体积/错误标记）、`TuiAppKeyTest`（缓存命中率与新一轮归零）、`CapActionTest`（提前提示窗口与小预算静默）、`DefaultPrompt`（并行列纪律）、`ApprovalGateTest` 3 例（单次确认、拒绝不执行、审批后仍拦危险命令）、`ApprovalChannelTest.testToolAndPathApprovalAskedOnce`（Web 通道单次审批）、`SessionStoreTest.testAssistantToolCallsRoundTrip`、PTY 场景 1b（状态行缓存率/第 N 轮）+ 5b（危险命令拒绝→安全替代）。
- **长任务实测**：同题 6 次（基线 3 / 当前 3）墙钟 **44–231s**、轮次 **8–36**、缓存命中 **82–96%**；两臂各 2/3 次 pytest 首轮全绿，差异主要来自模型自行决定探索轮次，不能据此宣称提速。最终二进制单跑：**26 轮 / 37 次工具 / 188.5s / 缓存 94.6%**，模型自写 30 个 pytest 全绿。
- **compaction 恢复**：36 轮任务（prompt 806,113 / completion 36,799 / cached 771,456，命中 95.7%）第 32 轮触发后台摘要；会话落盘 40 条/17.8 KB，`--resume` 后 prompt **7,794**、2.0s 返回 `RESUME-OK`。
- 门禁：根包 **798/798**、libs **266/266**、TUI PTY **112/112**、`--mock` 通过、`cjpm build` 告警仅 `--static` 驱动提示 5 条。

## [v1.6.20] - 2026-11-23

### 修复(长任务恢复与无头模式可观测性)
- **恢复会话提示工作区偏差**:会话记录保存时的 `cwd`,恢复时若与当前进程 `cwd` 不同,CLI/JSON/TUI 三条入口都会打印原工作区与当前工作区,并提示 `cd <原目录>` 后重新 `--resume`。**不自动 chdir**:自动切换会让相对路径、权限边界和用户预期静默漂移。覆盖 `--resume`、TUI 欢迎页恢复、TUI `/resume` 三处。
- **`write_file` 自动建父目录**:LLM 直接写 `src/pkg/foo.cj` 而父目录不存在时,旧实现抛异常、整轮工具链白跑;现写前递归创建缺失的父目录。父路径已存在时跳过(`Directory.create` 不幂等),创建失败返回明确错误而不是继续写。
- **`--mode json` 长任务心跳**:stdout 仍只有最终 JSON;stderr 每 5 秒输出 `[cjh] json mode: running Ns`,并在工具开始/结束时输出 `tool start` / `tool done`(失败带 `(error)`)。心跳线程用 200ms 切片轮询,回合结束后最多 200ms 即可回收,不给短任务增加一个心跳周期的尾延迟。
- **测试**:`FileWriteToolsTest.testWriteCreatesMissingParentDirs`、`JsonHeartbeatTest` 2 例、`ResumeCwdWarningTest` 2 例。

### 修复(内部提效提醒污染会话/压缩/Web 历史)
- **消息增加 `hiddenFromUser`**:单工具串行提醒、续段/收尾指令、空响应重试、SSE 空闲超时续跑、推理为空续写、截断续写等内部提醒统一标记 `internal`。
- **持久化剔除**:`SessionStore.save*` 跳过内部提醒,不再把 `[System Notice]` 当成用户消息写进会话;恢复旧会话时按内容前缀识别并剔除(兼容没有 `internal` 字段的旧文件)。
- **摘要/压缩剔除**:会话标题不再取内部提醒;压缩候选、保留用户消息、压缩后重建都跳过内部提醒,避免长任务里提醒越压越多、永久占上下文。
- **Web 历史剔除**:网关序列化历史消息时跳过内部提醒。
- **测试**:`cjllm` 新增 `InternalNoticeTest`;`CompactThresholdTest` 覆盖压缩剔除;`SessionStoreTest.testLoadHonorsInternalFlagAndLegacyPrefix` 覆盖新旧格式与标题。

### 修复(Web 会话列表 890 条全量渲染)
- **`/api/sessions` 分页**:新增可选 `limit` / `offset`(不传 `limit` 仍返回全部,兼容旧客户端);响应增加 `total` 与 `has_more`。`sessionPageOf` 对非法/负数参数归一化。
- **Web 侧边栏每页 50 条**:首屏只渲染 50 条,底部「加载更多(已显示 N/总数)」按需追加;切换范围时用序号丢弃过期响应,并阻止连点重复追加同一页。
- **测试**:`sessionPageOf` 边界 6 组;真实浏览器验证 50 → 100 → 130 条追加、末页按钮消失、控制台零错误。

### 测试
- 根包 **786/786**、libs **266/266**、TUI PTY **105/105**、`--mock` 端到端通过。
- `--mode json` 实测:`CJH_MOCK=1 CJH_MOCK_DELAY_MS=6000` 下 stderr 出现 0/5/10/15/20s 心跳与工具进度,stdout 可被 `jq` 解析。
- 恢复实测:在 `/tmp` 恢复记录于 `/root/test/cj/cjh` 的会话,stderr 打印两条工作区路径,保存后会话 `cwd` 仍为原值。

## [v1.6.19] - 2026-11-23

### 修复(测试契约护栏：禁止模型改写断言让测试变绿)
- **新增写入门禁**：`edit`/`hashline_edit`/对已有测试文件的 `write_file`/`append_file` 命中测试断言时，必须走审批链（TUI 弹窗、Web `approval_request`、无头模式默认拒绝）。测试失败优先修实现；确需改测试契约须用户显式同意。
- **识别范围保守**：路径含 `tests/test/spec/__tests__` 或 `*_test.*`/`test_*`/`*.test.*`/`*.spec.*`；断言关键字含 `assert`/`@Assert`/`@Expect`/`expect(`/`should.`/`pytest.raises`。宁可多问，不静默放行。
- **提示词约束**：默认系统提示词新增 “Tests are contracts…”，明确不得重写已有断言让失败测试变绿。
- 回归：`TestGuardTest` 8 例（路径/断言识别、edit 拒绝与批准、非断言编辑放行、write_file 改测试断言识别）；`default_prompt_test` 锁提示词新规则。

### 修复(会话恢复重复 / 按工作区隔离 / 用量持久化)
- **恢复会话不再新建重复历史**:`--resume`、TUI 恢复、Web 断连保存原先都调 `SessionStore.save()`，每次生成新 ID；现统一走 `saveWithId/saveWithIdUsage` 覆盖原文件（保留 `created/cwd/title/parent`），恢复+保存后会话数不变。
- **会话列表按工作区过滤**:`--list` 默认只看当前 cwd（旧会话无 `cwd` 仍可见），`--list --all` 查看全部；TUI 欢迎页与 `/resume` 的树形列表同口径。Web `/api/sessions?scope=project` 继续使用 `listScoped`。
- **草稿按工作区隔离**:`draftFilePath(configDir, cwd)` 用 cwd 的 SHA-256 作文件名，`~/.cjh/drafts/<hash>.draft`；旧实现用 `String.replace("history","draft")`，多个项目共用一份草稿，且配置目录名含 `history` 会被改坏。
- **用量随会话落盘**:`SessionUsage`（prompt/completion/cached/rounds/tools/duration_ms）累加写入会话根 `usage`；TUI/CLI/JSON/Web 网关断连保存都会带上。Web `/api/sessions` 与 `/api/sessions/{id}` 回可选 `usage` 键（旧会话缺键 = 未记录，不伪报 0）。
- **JSON 模式输出契约**:`--mode json` 的 stdout 只有最终 JSON 文档，能力配置提示等改走 stderr；失败带 `error_code/retryable` 且退出码非零。

### 修复(Web 首屏离线可用：第三方前端依赖自托管)
- **去掉 CDN 依赖**：`marked` / `DOMPurify` / `highlight.js` / `github-dark` 主题从 `cdn.jsdelivr.net` 改为随二进制提供，版本固定为 marked 12.0.2、DOMPurify 3.4.17、highlight.js 11.9.0；内网、断网或 CDN 被墙时首屏不再裸奔。
- **新增 `/assets/vendor/<file>` 路由**：内容不可变，带 `Cache-Control: public, max-age=31536000, immutable`；索引页不再引用任何外域资源。
- **修复代码高亮静默失效**：marked v5 起移除了 `highlight` 选项，旧代码传了也不生效。改为清洗后用 `hljs.highlightElement` 给真实 `<pre><code>` 节点上色，并保持先清洗后上色的 XSS 边界。
- 回归：`WebVendorSelfHostTest` 3 例校验索引无 CDN、四个资源已嵌入且版本正确、高亮走 `hljs.highlightElement`；`scripts/web_smoke_test.py` 真起服务核对 4 个 vendor 的路径、Content-Type、`immutable` 缓存头与版本标识（顺带把过期的 protocol=5 断言更到 7）。

### 测试
- 根包新增：会话覆盖保存/用量累计、草稿路径隔离、Web 会话 ID 复用、网关断连用量落盘、测试契约护栏 8 例；Web vendor 自托管 3 例。
- 全量门禁：根包 **777/777**、libs **261/261**、TUI PTY **105/105**、`--mock` 端到端通过。
- Web 冒烟：4 个 vendor 路径/Content-Type/immutable 缓存头/版本校验通过；真实浏览器零外域资源、清洗后高亮正常。

## [v1.6.18] - 2026-11-21

### 修复(忙时斜杠命令被当成消息 / 中文输入法全角斜杠)
- **忙时命令不再进 steer 队列**：模型执行期间提交 `/theme` 等命令，旧实现按普通消息入队（`steer=true`），在工具批次边界被注入当前回合，变成对话内容。现命令单独入队（`steer=false`），当前回合结束后由 `entries.cj` 统一分发；命令后紧跟的普通消息会继续出队执行，不会卡死。
- **命令输入归一化**：全角斜杠 `／`（U+FF0F）、行首 ASCII/全角空格与 NBSP 统一按命令识别；TUI 候选补全与提交分发使用同一判据。未归一化时这些输入会走 `agent.run()`。
- 回归：根包 3 例归一化 + `TuiAppKeyTest` 忙时命令队列 + `QueueHintTest` 命令提示；PTY 场景 2b/2c 真实终端覆盖全角/行首空格/忙时命令与排队消息续跑。

### 修复(TUI 中途输入不丢：立即发送 / 新任务排队 / 轮次预算)
- **忙时 Alt+Enter 立即发送**：输入直接排到队首并请求中断当前回合，当前回合停止后立即作为新 turn 发送；多行编辑器里的 Alt+Enter 走同一路径（旧实现忙时直接 `onSubmit`，绕过队列）。Ctrl+Enter（Kitty 协议）等价。
- **Ctrl+N 下一条作为新任务排队**：`steer=false` 标记，不并入当前回合、不被后续普通消息插队；当前回合结束（或被中断）后才作为新 turn 发送，再按一次取消。状态行显示「下条新任务」。
- **队列区分 steer 语义**：`QueuedInput{text, steer}`；回合内边界注入只取 steer=true 的队首，遇到 steer=false 立即停止，避免新任务污染当前上下文；回合结束路径仍取任意队首。
- **收尾硬顶从实际收尾点起算**：旧算法 `maxIterations × 3 + 10` 在第二段就收尾时把窗口放大到 60 轮；现注入收尾指令时钉为「当前轮 + 10 轮」。
- **续段续跑额度按本段累计预算**：`iterations < maxIterations × segmentsDone`，修正第 2/3 段前 50 轮内即使有待办也不续跑的问题。
- 回归：`ContinuationGuardTest` 新增 `testHardCapTiedToWrapUp` / `testNudgeWorksInsideExtendedSegment`；`TuiAppKeyTest` 新增 Alt+Enter（单行/多行）、Ctrl+N、队首阻塞、立即插队 5 例；PTY 新增场景 11b/11c 驱动真实终端按键。

### 调整(TUI 对齐 oh-my-pi：默认 omp-dark / 工具与思考去整行背景)
- **默认主题改为 `omp-dark`**（对齐 oh-my-pi dark）：品牌蓝 `#178fb9`、琥珀 accent `#febc38`、成功绿 `#89d281`、错误红 `#fc3a4b`、链接蓝 `#0088fa`；`starfrost` 保留为可选主题。空主题名与未知主题名统一回退 `omp-dark`，`settings.json` 模板同步。
- **去掉工具行/思考块的整行背景**：全宽色块与内容不贴合，改为前景色 + 加粗/斜体（工具名强调、参数次要灰；思考灰斜体），对齐 omp 内置工具行与 thinkingText。用户回显与状态栏仍保留整行卡片（`userBg=235` / `statusBg=233`）。
- 回归：cjterm 新增 `theme_test`（3 例：空/未知名回退、omp-dark 调色、主题表包含）与输出思考无背景断言；根包新增工具行/结果无整行背景断言。

## [v1.6.17] - 2026-11-21

### 修复(单工具提效提醒污染对话)
- **内部提醒不再上屏**:`[System] 连续 N 轮单工具调用,已提示并行批量化` 原先经 `onAssistantText` 当助手正文渲染,TUI/CLI 用户会反复看到;现只注入模型上下文,用户侧仅留日志。
- **同一回合只提醒一次**:新增 `singleToolReminded` 闸门,长任务持续串行也不会每 3 轮重复刷提醒、浪费上下文。
- 回归:`AgentFlowTest` 新增 7 轮单工具端到端用例,断言提醒只出现 1 次且 `onAssistantText` 不含 `[System]`。

## [v1.6.16] - 2026-11-21

### 修复(子代理墙钟 / Web 会话能力对齐)
- **排队也计入墙钟**:子代理的 `timeoutMs` 原先只包住 `agent.run()`,排队等并发槽可把父回合拖长数倍;新增原子 `admitSpawn(isInterrupted, timeoutMs)`,排队超时直接返回 `timeout`,已消耗时间从子代理本体预算扣除。
- **并发 token 预占**:按 `tokenBudget / maxConcurrent` 预占,并发派发不会在首批 token 回来前全部通过预算闸门;收尾释放预占并计入实际用量。
- **超时后禁止新副作用**:`Agent.abandon()` + `executeGuarded` 关掉新工具入口,避免父回合收场后子代理继续写文件/起进程;已在执行的进程无法撤销(仓颉线程不可 kill),文档已注明。
- **竞态修复**:`runSubagentWithTimeout` 的 `out`/`errs` 改为 `Mutex` 保护,主线程轮询与 runner 写入不再数据竞争。
- **Web 会话对齐 TUI**:每个 Web 会话独立 `SubagentScheduler` + `todo_write` + `TaskTool`;工具表浅拷贝,`bash` 会话/后台任务/MCP 仍进程级共享。
- **Web tasks 帧**:`onTodosChanged` 接到渠道,新增 `tasks` 帧(`pending|doing|done`),Web 面板能看到任务清单变化。
- **agents 槽位真实计数**:Web 的 `bg_task` agents 上限/占用改由网关 `activeSubagentCount()` 提供,不再恒为 0。
- **版本脚本修复**:`scripts/set_version.sh` 兼容 `cjpm.toml` 的缩进 `version` 行(旧脚本只匹配行首,实际漏改),本次 1.6.15→1.6.16 已验证三处一致。
- 回归:根包新增排队超时/token 预占/工具表隔离/Web 装配/tasks 帧等 6 例。

## [v1.6.15] - 2026-11-21

### 改进(TUI 折叠与语义色/提示词预算/运行时提效)
- **工具结果折叠**:结果首行摘要常显,明细默认收起;`Ctrl+O` 全局展开/折叠,摘要尾部提示 `[+N 行 · Ctrl+O 切换]`(写「切换」而非「展开」,展开后同一摘要行不会误导)。完整内容仍进 `content()` 与会话存档。修复折叠起点取行缓存末尾空行导致的空范围。
- **思考块配色**:改为正文灰白 + 斜体,与用户「灰白色、不亮眼」偏好一致。
- **欢迎页**:无历史会话时隐藏 Recent sessions 整块(分隔线/标题/暂无),Tips 不再被挤掉。
- **提示词预算可配**:`settings.json` 新增 `prompt_agents_max_bytes` / `prompt_skills_max_bytes` / `prompt_memory_max_bytes`(默认 6000/6000/4000);`AGENTS.md` 超限改为按小节压缩,优先保留规则/安全/测试/命令类小节,末尾标注省略段数与源文件。
- **运行时提效提醒**:连续 3 个单工具调用轮次后,下一轮注入一次「可并行就并行」提醒。
- **版本单一来源**:根 `VERSION` + `scripts/set_version.sh` 同步 `cjpm.toml` / `Logo.VERSION`;Web `/api/version`、MCP User-Agent 编译期派生。新增一致性测试。
- 回归:cjterm 新增 `outputview_fold_test` / `welcome_test`(4 例),根包新增提示词压缩/预算/版本/提效提醒用例。

### 重构(默认提示词英文化/紧凑化/环境注入/项目上下文限额)
- **七段式英文提示词**:角色、环境、工具、工作循环、安全与优先级、输出契约、截断说明;删除事故故事与重复叮嘱,基准提示词约 3.5 KB。
- **环境块**:自动注入 cwd / 平台 / shell / 日期,模型不再用 `pwd`、`uname` 等工具探测首轮环境。
- **项目上下文限额**:`AGENTS.md` 6 KB、技能 6 KB、项目记忆 4 KB;超限保留头部并附源路径,提示模型用 `read_file` 读全文。cjh 自身 14 KB 的 `AGENTS.md` 不再全量塞入。
- **项目记忆标记为过期上下文**:放在 `stale context` 段,避免与用户当前指令冲突时被优先执行。
- 回归:`libs/cjcfg/src/default_prompt_test.cj` 锁七段结构与工具契约;`src/core_funcs_test.cj` 新增环境块、三段限额、截断来源提示测试。

### 修复(TUI 长任务实测:压缩空转、切会话残留、长行/表格溢出)
- **Compaction 空转**:可压缩区间无 assistant 文本时 no-op;旧摘要并入新摘要不再累积;摘要无 token 收益时回滚,防止"压缩成功却越压越大"反复触发。
- **会话摘要**:`SessionStore.summary` 按 Rune 安全截断 40 字符,避免中文 UTF-8 字节边界截断。
- **切会话**:`/new`、`/resume`、`/fork` 复位状态栏/轮次/计时/token/Tasks/队列并全量重绘;`/new` 增加 `[已开始新会话]` 回执。
- **欢迎面板**:修正两栏宽度公式与超宽截断,窄终端不再丢右边框;首次启动显示 `Welcome!`,有历史显示 `Welcome back!`。
- **长行/表格**:正文按 `TuiCanvas.wrapAnsi` 折行;Markdown 表格封顶终端宽度,超宽单元格截断;帮助页可滚动。
- **状态栏**:输出区上滚时右侧显示 `↕ ↑N行`,左侧内容不再挤掉提示。
- **Tasks 面板**:全部完成后收成一行摘要,不再常驻占屏。

### 修复(同批 todo_write 并发竞态)
- **任务列表丢项/串号**:同一轮并行多个 `todo_write add` 时,`todo_write` 无文件路径,DAG 视为无资源依赖而并发执行,`nextTodoId` 自增与列表追加竞态,导致任务丢失、id 撞号、后续 `done` 标错项。现返回进程内哨兵 `#tool:todo_write`(写访问),同批 todo 写按 LLM 顺序串行,与文件读/命令仍可并发;哨兵不入 `touchedFiles` 简报。
- 回归:`testTodoWritesSerializeWithinBatch` / `testTodoWriteDoesNotSerializeIndependentReads`。

### 调整(压缩阈值默认 32000 / 网关透传)
- **默认阈值 8000 → 32000**:v1.6.15 注入 AGENTS/技能/记忆后静态提示词变大,8000 会在短任务里频繁压缩并稀释目标;`AgentConfig` 兜底构造同步改为 32000。
- **Web/网关透传**:`WebSessionManager` 与 `ChannelGateway` 构建 agent 时漏传 `compactTokenThreshold`,只能落回构造函数默认值;现按 `settings.json` 透传。回归:`testAgentHonorsConfiguredCompactTokenThreshold` / `testWebSessionAgentHonorsConfiguredCompactTokenThreshold`。

### 修复(MCP stdio 实测不可用:多行帧/环境丢失/单服务器挂死)
- **多行帧**:`send` 用 `toJsonString()`(pretty 多行)写 stdio,服务器按行读取只能拿到半截 JSON,`initialize` 永远无响应;改用 `toString()`(紧凑单行)。这意味着**此前的 stdio MCP 实际完全不可用**。
- **环境继承**:`launch` 的 `environment` 是完整替换,旧实现只传 `config.env`,子进程没有 `PATH`/`HOME`,Python/Node 型服务器启动即失败;改为父进程全量环境 + `config.env` 覆盖。
- **故障隔离与超时**:每个服务器独立 `try/catch`;stdio `initialize` / `tools/list` 增加 30s 上限,超时杀子进程;`disconnect` 的 `wait` 也带超时。一个挂死服务器不再让后面的服务器整组消失。
- 回归:`src/tools/mcp_connect_test.cj`(环境继承与覆盖、合成 stdio 服务器握手/列工具、挂死服务器不阻塞后续服务器)。

cjh 版本变更记录。依据 git tag 史 + 提交史整理；版本号规则：重大更新递增中间位（v1.2.0→v1.3.0），小更新递增最后位（v1.3.14→v1.3.15）。

> 注：v1.0.0 / v1.1.0（首个 tag 前）/ v1.2.2 / v1.3.0 / v1.3.5 等版本未打 tag，日期与内容按提交史还原，以「无 tag」标注。

## [v1.6.13] - 2026-11-20

### 新增（MCP 客户端支持 Streamable HTTP 传输，PR #13 / issue #11）

- MCP 客户端新增 `http` 传输：单次 POST JSON-RPC（无状态，不回传 Mcp-Session-Id），
  可对接远程 HTTP 型 MCP 服务器（如华为鸿蒙开发者知识库）
- `McpServerConfig.transport` 支持 `"stdio" | "http"`，http 配置须提供 `url`
- 响应解析 `parseMcpHttpRpcBody` 兼容纯 JSON 与 SSE `data:` 帧两种形态；单次超时 30s、
  响应体上限 1 MiB
- 新增单测 `mcp_http_test.cj`（纯 JSON / SSE 帧 / 非法输入三例）

## [v1.6.12] - 2026-11-07

### 修复（斜杠命令回显不跟随选中项 / 后台任务残留 rc 造成假终态 / 出站帧清单漏列）

- **提交回显与历史跟随下拉选中项**：敲 `/` 后用 ↓ 挑任意命令回车，**执行本来就是对的**，
  但输出区回显读的是 `InputBox.lastEchoText()`（输入框原文 `/`），屏幕上就是「无论选哪条
  都只看到默认 `/`」，历史里也留不下这次选择。新增
  `InputBox.overrideLastSubmission(from, to)`：`lastEcho` 换成真正提交的文本，原文进了历史
  就地改写末项、没进历史（裸 `/`，`setHistory` 本就剔除）则按实际提交补记。回归用例
  `testPickerSubmitEchoesPickedCommand`。
- **后台任务启动前清残留 rc/日志**：`bg-N` 按进程重编号，而 `/tmp/cjh_bg/` 跨进程共享——
  遗留的 `bg-N.rc` 让新任务被 `readExitCodeFile` 读到上一世的退出码、直接判终态，随后
  `p.wait()` 回收僵尸阻塞主循环 30s（回合从 0.2s 拖成 30s）；`bg-N.log` 因 Append 也会混入
  旧输出。`start()` 在 launch 前调 `clearStaleBgFiles`。回归用例
  `testStaleRcFileDoesNotFakeTerminal`。
- **出站帧清单补 `bg_slots`**：`capabilityProtocolVersion()` 已到 7，`outboundEventNames()`
  却仍缺该帧；新增 `testOutboundListCoversVersionedFrames` 守住「版本递增即补清单」。

### 门禁

`./scripts/test.sh` **696/696**、`./scripts/test_libs.sh` **235/235**（cjterm 130）、
`python3 scripts/tui_pty_test.py` **83 通过 / 0 失败**、`cjpm build` 告警 **5**（仅 `--static`）、
`--mock` 端到端 exit 0。产物：Linux tar.gz 6,143,193 B（GLIBC ≤ 2.34）/ Windows 单 exe zip
5,161,063 B / 自包含 zip 8,222,226 B；`SHA256SUMS` 5/5 OK，`verify_dist.sh` 结论「产物一致」。

## [v1.6.11] - 2026-11-07

### 变更（后台任务并入会话流条目）

- 三件套 `bash_start` / `bash_poll` / `bash_kill` 新增可选 `intent`（仅 schema，执行路径不看），
  标题按 `intent` → `label`/命令首行 → 模板逐级回退
- 调用输出改双行树形：`● 标题` + `└ BashStart(...)`；其余工具仍是单行卡片
- 删除 `BgTaskPanel`（616 行）与 `bgH` 布局、淡出/心跳/渲染；槽位账与纯函数迁至
  `libs/cjterm/src/bgslots.cj`，状态行只留 `bg N/8  agents M/4`
- 任务转终态自动补一条 `✔ 完成 · 42s` / `✘ 失败（exit N） · 8s` / `⏱ 超时` / `⊘ 已取消`

### 门禁

`./scripts/test.sh` **693/693**、`./scripts/test_libs.sh` **235/235**、pty **83/0**、
`cjpm build` 告警 5（仅 `--static`）、`--mock` 端到端通过。

## [Unreleased]

### 修复（bash 会话超时收尾：pid 文件会漏清，POSIX 本不需要它）

- **清理从 `killProcessTree` 提到 `killSession`**：`rm -f` 原先埋在收尾命令里，只有走
  超时 / 中断 / `close` 才执行；命令带 `exit N` 的 EOF 路径只把 `proc` 置 `None`，于是每
  重建一次会话就在 `/tmp` 留一个 `cjh-sess-*.pid`（本机实测积了 8 个）。现在
  `cleanupPgFile()` 由 `killSession`（含 `proc == None` 分支）、EOF 路径、重建会话前统一调用。
- **POSIX 不再依赖 pid 文件**：setsid 之后 `p.pid` 就是会话 shell 的 pid、且已是组长
  （`pgid == pid`），`kill -9 -<pid>` 直接命中整组；文件只在 Windows 生成
  （`sessionNeedsPgFile()`）。顺带消掉一个时序窗口：`echo $$ > file` 是异步排队的，收尾
  抢在它前面就会 `cat` 到上一次的同名旧内容 → `kill -9 -<旧组>` 打到无关进程组。
- **文件名加熵 + 写前先删**：`cjh-sess-<launcherPid>-<nonce>.pid`（nonce = 启动毫秒 +
  计数器），写之前先 `rm -f` 同名文件，堵住 pid 复用读到陈旧组号。
- 回归用例：`BashSessionPosixTest.testExitCommandLeavesNoPgFileAndRebuilds`、
  `testPosixSessionDoesNotCreatePgFile`；Windows 侧同步 `sessionPgFile(pid, nonce)` 签名。

### 修复（后台任务把线程池吃满，界面整体卡死 100+ 秒）

现象：连起几个 `bash_start` 长任务后再打字，整屏停帧几十秒到两分钟，随后又「自己好了」。
gdb 坐实根因：主线程栈停在 `BackgroundTask.readerLoop → ProcessInputStream.read →
__libc_read`——每个后台任务都 `spawn` 一个**阻塞读管道**的线程，而仓颉线程池按核数调度
（本机 `nproc=2`），几个任务就把池子占满，TUI 主循环与 agent 调度一起饿死；`sleep 120`
退出后管道 EOF、线程释放、积压按键一次性回放，这就是「卡一阵又能动」的由来。

- **输出改为子进程直写日志**：`launchBgProcess` 的 `stdOut/stdErr` 由 `Pipe` 换成
  `ProcessRedirect.FromFile(logFile)`，读线程整体消失；`takeOutput` 本就按偏移读日志文件，
  交付语义（增量、UTF-8/行完整切点、上限截断）不变。
- **退出码改由 shell 写旁路文件**：父进程侧没有可靠的非阻塞判死手段——实测 `isAlive()`
  在子进程退出后仍返回 `true`（僵尸未回收），而 `wait(timeout)` 第一次超时抛异常后，
  **第二次会忽略超时直接阻塞到进程结束**（实测请求 2ms、实际阻塞 1992ms）。故包装器改为
  `( … ) ; echo $? > <id>.rc`：命令体放子 shell 里，自带 `exit` 也写得到退出码；父进程只
  `stat` 那个几十字节的小文件，零阻塞、零线程、跨平台一致。
- **超时与取消的收场不再靠线程**：超时判定、kill 兜底都挪到收割点；被 SIGKILL 的 shell
  写不出退出码，故发信号后超过 2s 宽限即按下达的原因（killed / timeout）定终态，
  任务不会永远停在 `running` 空占槽位。
- **收割点**：`BackgroundTaskRegistry.harvestAll()`，由启动抢跑窗口、`bash_poll`、
  `bash_kill` 与 TUI 每秒节拍（`TuiApp.bgHarvest`）调用。
- 回归用例 `testRunningTasksDoNotStarveThreadPool`（起满 8 个 60s 任务后，标记任务必须
  立刻跑到）、`testHarvestDetectsExitAndCode`（收割能拿到退出码）；`testBuildWrapper`
  补子 shell 与退出码文件的断言。

### 修复（输入框「打字没反应」三条根因：粘贴吞键 / 压缩状态永挂 / 面板不褪）

三起现象都像「界面卡死」，根因各不相同，逐个坐实：

- **未闭合括号粘贴把后续按键全吞掉**（`libs/cjterm`）：旧逻辑只在「连续 600ms 无数据」时结束
  粘贴读取，而用户一边等一边继续打字时 `waitInput` 每次都有数据 → `idleStreak` 恒归零 →
  **永不退出**，连回车也被当粘贴内容收走（pty 实证：`ESC[200~` 不闭合 + `HELLO` + `WORLD\r`
  → 输入框全程空白，最后攒成一条 `HELLOWORLD` 一次性提交）。新增总时长兜底
  `PASTE_MAX_MS = 3000`，闭合标记 `ESC[201~` 优先判定；触顶时已收内容仍按粘贴插入，不丢字。
  再加**人为打字判据**：粘贴是批量到达（读完一字节缓冲里还堆着），人打字是单个到达
  （两键之间缓冲为空），连续 `PASTE_TYPING_STREAK = 6` 个孤立字节即判定为人在打字、立刻
  让位——否则用户仍要先干等满 3 秒才看到字。pty 实测：不闭合 + 逐键打字，第 6 键起输入行
  开始响应，17/17 字符全部可见（约 180ms）。判据抽成纯函数
  `pasteReadStop(elapsedMs, idleStreak, closed, isolatedBytes)`，`PasteReadStopTest` 7 例。
- **`Compacting…` 永不复位**（`Agent.run`）：状态复位原先只挂在回合内每轮请求前的
  `checkPendingCompact`，后台摘要没完成就收尾时会一直停在 `Compacting…`。改为 `run()` 的
  `finally` 无条件 `onCompact(false)`；另加 `compactPendingSince` + 纯函数
  `compactPendingStale`（120s 超时），后台摘要永挂时放弃本次并允许重新触发。
  `AsyncCompactionTest` 增 2 例。
- **后台面板终态永不淡出、状态行随面板上下跳**（`TuiApp` 主循环 + 布局）：心跳分支先
  `lastTick = now`，面板分支紧接着又用同一锚点判秒 → 恒得 0 秒 → `bgPanel.tick()` 一次都不
  执行（终态任务永不淡出）。改为每秒**只判一次**秒（纯函数 `secondElapsed`）、同一分支内驱动
  心跳与面板；面板改画在状态行**上方**（`agentRow` 不再计入 `bgH`），状态行位置固定不抖。
  `SecondTickTest` 4 例 + 布局断言 2 例。

### 修复（后台任务面板：大框改紧凑条，终态不再谎称「done」）

用户报两件事：面板那一整圈框压在 todo 上面观感重；更要紧的是 bg-1 被 kill 之后标题写
`1 done`——**被杀的任务被算成完成**，看着像跑完了。

- 面板去掉边框与标题，改**无边框紧凑条**：一行一条（`▶ bg-3  npm install  running 42s  12.4KB`），
  高度 `min(条数, 2)`（原 `min(条数+2, 4)`），超过两行时末行让位 `+N more`。省下的 2~3 行还给输出区。
- 终态**按状态分类报数**（`fmtBgStateSummary`，顺序 running → failed → killed → timeout → succeeded），
  不再把 killed/failed/timeout 合并成 "done"；`1 killed` 就是 1 killed。
- 标题没了，标题上的两本槽位账（`bg 3/8  agents 2/4`）与计数改挂**状态行心跳**：
  `bg 0/8  agents 0/4  1 running  1 killed`。账是"后台起不动"时唯一的诊断线索（两个上限来自
  两个不同配置键），不能随手丢。
- 终态 8 秒自动收起的淡出行为不变。

测试：`BgTaskPanelTest` 先红 3 例（高度/渲染两处断言）后绿；cjterm **143/143**。
注意状态行心跳只在 `agentRow >= 8` 时渲染，验证观感要用 ≥8 行余量的终端。

### 改进（忙时入队给回执：收下第几条 + Esc 可立即发送）

用户连发 9 条同一句话才意识到「发了没反应」。查日志：按键一条没丢，9 次 `submit` 全部正常
入队；卡的是那个回合——`Agent.run` 记着 `2 rounds, 1 tools, 115103ms`，115 秒全耗在一次模型
流式请求上（上一次同样卡在 ~115 秒，像网关侧固定超时）。而排队消息只在「工具批次跑完 /
下一轮请求前」注入，整段请求期间没有任何注入点，于是 9 条排队消息一条也进不去，屏幕上只有
状态行一行小字。

- 提交入队后输出区回一行回执：`已入队 第 N 条  ·  Esc 立即中断并发送`（只进输出区，不进
  会话存档；文案写"已入队"，不承诺"即将发送"，避免回合结束后的残留误导）。
- 状态行排队片段补操作指引：`· 📥 排队 N 条待并入  Esc 立即发送`。
- 判据抽成纯函数 `queueNoticeText` / `queueStatusText`，`QueueHintTest` 4 例。

顺带修一处**门禁假红**：`tui_pty_test.py` 场景 10 原以「FINAL-DONE 出现 1 次」判"没有另起
新回合"，而差分渲染在输出区滚动时会把已有行原样重画——基线实测 8 次里 3 次被计成 2 次，
同一次运行里回合总结条却恒为 1（说明是同一行被重画，不是第二个回合）。判据改为数回合总结条
（`rounds · ` 恰 1 条）：第二个回合必然多写一条总结条，既准确又不受重绘影响。

### 改进（排队消息改为「回合内边界并入」——v1.3.22 steer 的安全版）

用户实测痛点：忙时连发几条消息，状态行一直是「排队 N 条待发送」，要等**整回合**（多轮 LLM 请求 +
工具 + 收尾，实测 300s 以上）跑完才发出，"信息晚了很多步"。v1.6.9 之所以整段关掉回合内注入，
是因为 v1.3.22 的旧 steer 在**每轮请求前把队列排空**、连第 1 轮（还没做任何工具调用）也注入——
连发两条时后一条以裸 user 消息混进先发的任务里，模型按后者作答，先发任务被吞掉
（用户实测：先发「生成 h5 小游戏」+ 紧接「郑州天气」，只跑了天气）。

现在是它的安全版：注入点在 `loop.cj` 工具批次回填历史之后、`continue` 回下一轮请求之前，
判据与正文收在 `SteerPolicy`：

- **一次边界只取一条**，不排空队列；多条按 FIFO 逐条并入。
- **首轮保护**：本轮工具调用数 > 0 才构成边界——还没跑过工具时绝不注入。
- **中断优先**：已请求中断就不注入，消息原样留给下一回合（Esc 的"中断并立即发送"语义不变）。
- **防吞框架**：注入正文带 `[System Notice] …（排队消息）` 抬头 + 三条处理原则（别丢弃/别重启原任务、
  相关就并入、独立任务先收尾再说明），模型不会把它当替换指令。
- 消费有两条路径、共用同一 FIFO 队列：回合内边界（上面）+ 回合结束后 `entries.cj` 出队作新回合（兜底），
  不会重复发送。`Agent.queuedInputSource` 默认 `{ => None }`，子代理等不接队列的实例零开销。

TUI 文案跟着改：状态行 `📥 排队 N 条待并入`（原"待发送"）；Esc 提示按队列是否非空说话
（`⏸ 已中断当前回合…` / `⏸ 已中断当前回合，队列里的消息将作为新回合发送…`）。

测试：`PendingInputDeferTest` 重写为 9 例——边界注入（原始任务仍在最前、注入排在 tool 结果之后、
抬头只出现一次）、首轮不注入、一次边界只注入一条、跨边界 FIFO、中断跳过注入、
纯函数 `shouldInject`/`injectNotice`、回合结束出队作新回合、空队列不额外起回合；
实现前 3 例红（`FAILED: 3`）。pty 场景 10 改为「整轮只应有一次作答」（旧断言要的
"第二回合 summary `1 round`"正是被修掉的行为）。

### 改进（`todo_write` 的 `done` 也认待办内容，不再逼模型来回补 id）

真实运行（2026-11-06 端到端）暴露的摩擦：模型把待办**文本**当 `content` 传给 `done`，旧实现只认 `id`、
直接回 `done 操作缺少参数: id`，模型只能再 `list` 一轮把 id 抄回来——63 次 `todo_write` 里有一堆耗在补账上。

- `done` 现在：给 `id` 走老路径；只给 `content` 时按**内容子串**匹配（大小写不敏感、两端空白裁掉），
  唯一命中才置完成，并回显命中的 `#id + 原文`。
- 多命中**不猜**（猜错会把没做完的待办标成完成，比报错更糟）：回 `done 命中 N 项待办，请改用 id 指定: #1 … / #2 …`。
- 零命中给明确文案 `done 未找到内容包含「…」的待办；用 action=list 查看现有待办`。
- 待办引用走新的 `TodoRef` 投影回调（id+content），**不去反解析** `list` 渲染给人看的表格；
  注入点收成 `entries.cj::makeTodoWriteTool(agent)`，主链路与子代理共用一份。

测试：`TodoWriteToolTest` 新增 4 例（子串命中 / 多命中报候选 / 零命中 / 给了 id 时不与 content 混用），
修复前 3 例红（`FAILED: 3`）。

### 修复（回合收尾被面板盖住；轮次预算被"探索"吃光）

用户实测（2026-11-06 16:30，十平台发文任务）：任务跑完"界面没滚到下面"，末尾那几行要连按
PageDown 才看见（日志里 `PG6×94`）；所谓"异常结束"其实是 `max_iterations=50` 软顶按设计收尾，
不是崩溃/看门狗/中断——`[WARN] Agent.run 正常结束: 51 rounds, 69 tools, 331052ms`。

- **面板覆盖输出（真 bug）**：`TuiApp.render` 先画输出区、**后**画 Tasks/Agents/bg 面板，但空闲时
  `outBottom = statusRow - 1` 没扣面板带 → 最后 `panelsH` 行被面板盖掉，而那正是最新输出
  （`scrollOffset=0` 时窗口底沿即视口底沿，PageDown 到 0 被钳住，按 94 次也无反应）。
  抽出纯判据 `outputAreaBottom(statusRow, agentBusy, agentRow, panelsH)`：空闲时返回
  `statusRow - 2 - panelsH`，有面板就不再铺到面板带底下；无面板行为不变。
- **回合开始视口回底**：新增 `OutputView.scrollToBottom()`，`setAgentRunning(true)` 时复位。
  只在回合**开始**复位——回合结束不动，那一刻用户可能正在回看历史，别抢阅读位置。
- **轮次预算分段（有界自动续段）**：撞软顶时若还有未完成待办且段数没用尽，就续一段预算接着做，
  而不是让模型交一份「任务中止 · 任务未完成」。判据收在 `ContinuationPolicy.capAction()`，
  上限 `MAX_SEGMENTS = 3`（默认 50×3 = 150 轮 + 10 轮收尾窗口），段数用尽照旧收尾。
  续段提示会逐条点名未完成待办、禁重读已读文件、禁重列计划。
- **读文件口径**：默认提示词新增 2b/2c 两条——禁止对仓库源码逐片 `sed -n 'A,Bp'`
  （每片烧一整轮，实测 59 次吃光 50 轮预算），一次 `read_file` 搞定（必要时带 `ranges`）；
  同时写明**例外边界**：管道过滤（`git log | sed -n`）、超大日志/巨型单行文件切片、
  字段提取、脚本内部，sed/head/tail 仍是正确工具——禁令只针对"读文件"。

测试：`tui_app_test.cj::OutputAreaBottomTest`（5 例，修复前 3 例红）、
`continuation_guard_test.cj::CapActionTest`（6 例）、
`cjcfg::DefaultSystemPromptTest::testDefaultPromptBansSliceReadingButKeepsSedExceptions`。

### 修复（看着像"模型卡住"，其实是工具在跑；而中断又打不断工具）

用户实测：一句"读项目 + 生成文章 + 发布"发下去，界面停在 `▶ bash …` / `▶ glob …` 两行，
181 秒后弹出 `⚠ 模型 181s 无响应（可能停滞），已请求中断。`，随后**回合再没结束**——
`~/.cjh/tui.log` 在 `Agent.interrupt 已请求` 那一行之后完全空白，用户只能强退。

两处独立缺陷叠在一起：

- **看门狗把"等工具"当成"等模型"**：活动锚点只由 `onDelta/onReasoning/onThinking` 刷新，
  工具执行期间本来就没有流式帧 —— 于是"工具跑了 181s"被报成"模型停滞 181s"，甩锅给模型，
  还请求了一个对工具**注定无效**的中断（`interrupt()` 只置 `interruptFlag` + `provider.abort()`，
  两者都不碰已经在跑的子进程）。
- **工具执行期间中断打不进去**：`BashSession` 的等待循环只轮询"完成标记"和"超时"，从不查中断
  → Ctrl+C / 看门狗请求中断后命令照跑，回合无限挂着，只有强退能收场。

修法：

- `src/tui/app.cj`：新增 `WatchdogAction`（`Cool` / `InterruptModel` / `ToolBusy`）与纯判据
  `watchdogAction(idleSecs, timeoutSecs, toolsInFlight)`；`toolStarted()/toolFinished()`
  维护在跑工具计数并刷新活动锚点；工具在跑时只如实提示
  `⏳ <工具> 已执行 Ns 未返回（等待工具，非模型停滞）。Ctrl+C 可立即中断。`，不再请求中断
- `src/entries.cj`：`onToolStart/onToolResult` 接上计数（TUI 主链路），
  `onSubagentEvent` 的 `tool_start/tool_result` 同样计入 —— 子代理跑长工具时父级一样收不到流式帧，
  不补这条就会把"子代理在跑工具"重新报成"模型停滞"
- `src/tools/interrupt_gate.cj`（新增）：跨线程中断门，`Agent.interrupt()` 置位、`beginRound()` 清零
- `src/tools/bash_session.cj`：等待循环每 50ms 轮询中断门，命中即 `killSession()` 并即刻返回
- `src/agent/loop.cj`：并行工具组收集结果前先查 `isInterrupted()`，中断后不再死等
  （`glob` 的 `find` 快速路径没有超时，是已知无界点）
- 测试：`WatchdogDecisionTest`（5 例）+ `BashSessionTest.testInterruptGateStopsRunningCommand`
  —— 先红：旧实现要等 `sleep 30` 自然结束才返回（30.0s），修后秒级返回

### 修复（TUI：↑↓ 翻历史却冒出 `/` 并弹出整屏命令候选）

用户实测反馈："我在输入框按上下按键查看历史输入，结果出来了个 / 杠内容，导致出来了选择项的内容。"
不是按键映射错，是**历史里存了不该存的输入** + **回吸被当成"用户在敲字"**两处叠加：

- `InputBox.addToHistory()` 只挡空串，**没挡"光秃秃的 `/`"** —— 而 `/` 只是命令菜单的开关键，
  用户打 `/` 看菜单、随后提交时它就进了历史（本机 `~/.cjh/history` 末尾实测躺着两条裸 `/`）；
- ↑ 回吸走的是 `onChange`，而上层拿 `onChange` 刷新 `/` 命令候选 —— 回吸一条 `/` 等于把菜单
  开关键**重打一遍**，`refreshCandidates()` 立刻把全部命令列出来，随后的 ↑↓ 又被下拉框抢去做
  选项导航（`app.cj` 中 picker 可见时方向键优先给 `picker.prev/next`），于是"想翻上一条输入"
  彻底失效。

- `libs/cjterm/src/input.cj`：`addToHistory()` 不记空串与裸 `/`；`setHistory()` 载入时同样剔除
  （存量文件里旧版本存的裸 `/` 下次落盘自然清掉）；新增 `onHistoryRecall` 回调，`historyUp()`/
  `historyDown()` 改走它 —— 语义是"文本被整体替换，不是逐字编辑"
- `src/tui/app.cj`：`onHistoryRecall` 只 `picker.hide()` + `markDirty()`，不调 `refreshCandidates()`
- 新增 `src/tests/tui_test.cj::testAddToHistorySkipsBareSlash`（先红后绿）、
  `testSetHistoryDropsBareSlash`、`testHistoryRecallDoesNotFireOnChange`；
  `scripts/tui_pty_test.py` 新增**场景17**（真实 history 文件预置裸 `/` → ↑ 回吸到普通输入、
  不再弹整屏候选）
- 门禁：主包 643/643、`libs/cjterm` 142/142、`cjpm build` 仅 `--static` ×5、`--mock` 通过、
  pty 83/0（17 场景）

### 修复（TUI：Ctrl+T 展开后思考落在视口外，看着像"思考界面直接消失"）

用户实测反馈："按 Ctrl+T，思考的界面直接隐藏了。"根因不是渲染坏掉，而是**展开从不定位视口**：

- 折叠摘要在消息流末尾（`grpAnchor = lineCache.size`，贴视口），折叠态永远看得见那 1 行；
- 展开内容按 `roundAnchor` 钉在本轮起点（消息流靠前，见段表交织）；
- 视口贴末尾（`startIdx = totalV - height - scrollOffset`）。

于是展开瞬间摘要那行消失、正文全在窗口上方 → 观感就是"界面没了"；思考越长、回复越多越必然。
此前单测全绿，是因为用例的窗口都比内容大。

- `libs/cjterm/src/outputview.cj`：`toggleThinking()` 登记 `revealThinkingPending`，`render()`
  在段表与 `maxOffset` 算出后、`startIdx` 之前消费——展开走 `thinkingRevealOffset()`
  （思考整体装得下 → 对齐首段顶部，历史一眼可见；装不下 → 对齐最后一轮顶部，更早的用
  `Ctrl+U`/`PageUp` 回看）；折叠则 `scrollOffset = 0` 回末尾看摘要；`clearThinking()` 丢弃未生效请求
- 新增 `src/tests/thinking_history_test.cj::testExpandScrollsThinkingIntoView`（先红后绿：
  思考在流前部 + 其后 60 行回复，展开后必须看得见思考正文）；
  `src/tests/outputview_weave_test.cj::testWeaveScrollBackReachesWovenThinking` 原先锁的正是
  这个旧观感（展开后断言内容不可见、要靠 `scrollUp(30)` 才摸到），按新契约改写为
  "展开即可见 + 视口已离底 + 继续上滚仍能回到更早消息"
- 门禁：主包 640/640、`libs/cjterm` 142/142、`cjpm build` 仅 `--static` ×5、`--mock` 通过、pty 79/0

### 修复（会话循环：只输出思考被判成"空响应"，白烧 158s）

真实 E2E（`glm-5.3-flash` 思考模式）日志里记了两次 `LLM 返回空响应，重试 1/3`、
`重试 2/3`（间隔 79s），而同轮埋点给出 `deltas=17480 chars=63909` —— 响应里**有**增量，
只是全在**思维链**里，正文空、也没有 `tool_calls`。旧判定只认 `text` 和 `toolCalls` 两样，
于是把整轮当空响应重跑：模型把同一段长思考又交了一遍卷（590s 回合里约 158s 空转），
还被"你上一条回复为空"这种不准确的措辞质问。

- `src/agent/loop.cj` 每轮用 `AtomicInt64 roundReasoning` 统计推理增量字符数
  （`var` 不行：仓颉不允许闭包捕获可变的局部变量）
- 空正文分支一分为二：**推理有增量** → 不算空响应、不消耗 `emptyRetries`，改注入
  `ContinuationPolicy.reasoningOnlyNotice`（"思考不会被执行，需要动手就直接调工具，
  不需要动手就直接给正文，别复述思考过程"），预算与续跑共用 `MAX_NUDGES`，用满即收场；
  **连推理都没有** → 仍是真·空响应，走原重试
- `continuation_guard_test.cj` 9 → 11 例：`testReasoningOnlyIsNotEmptyResponse`
  （只吐思考 → 注入的是针对性指令，不是 `previous response was empty`）+
  `testTrulyEmptyStillRetried`（真·空响应的老路径没被改坏）

> **同日真实 E2E 复核（重要修正）**：`CJH_TRACE_STREAM` 的 `deltas`/`chars`/`stalls` 是
> **进程内累计值**——`StreamTrace.beginRequest()` 只加 `reqs`、重置 `lastDeltaUs`，不清零总量。
> 所以上一轮那句 `deltas=17480 chars=63909` **证明不了**当次空响应里有推理增量。
> 第七十五轮修复后立刻跑的真实长任务（`glm-5.3-flash`，610s、16 次请求）复现了同样的
> `LLM 返回空响应，重试 1/3`、`2/3`，而按请求拆开的埋点显示那两次请求**零增量**
> （`reqs=4/8/15` 全无增量行）→ 上游返回的是**真·空响应**，本修复分支压根没触发（这是对的）。
> 该修复仍然保留（思考吃满 `max_tokens` 导致正文空是真会发生的场景，两种路径已分开且有例锁定），
> 但「空响应为什么发生」仍未定位，因此同轮补上了诊断（见下条）。

### 可观测性（空响应的重试与放弃都带全诊断，零行为变更）

`LLM 返回空响应，重试 N/3` 原先只有一句"重试"。真实复盘时既不知 token 用量、也不知
是否被截断——那一轮 92s 的空转，事后完全查不出上游干了什么。现在重试与放弃两条日志
都带：`第 N 轮 耗时 Xms | prompt/completion/cached | 推理增量 N 字符 | textLen/toolCalls |
truncated/timedOut`。判读口径（同时写进代码注释）：

- `completionTokens` 远大于 0、正文与推理却都空 ⇒ 输出预算被上游思考吃掉
  （下一步该调小 `max_tokens` 或关思考，而不是无脑重试）
- `usage` 全 0 ⇒ 代理层空返回（请求根本没真正推理）
- `promptTokens` 畸高 ⇒ 上下文过长，检查压缩是不是该更早触发

只改日志文案：判定分支、重试预算、续跑闸门一字未动，故不新增单测用例。
门禁（2026-11-06）：主包 **639/639**、库包 **246/246**、`cjpm build` 告警去重后仅
`--static` 驱动提示 ×5、`--mock` 端到端通过、pty **79 通过 / 0 失败**。

### 修复（会话循环：任务没做完就收场——纯文本收束加续跑闸门）

用户实测：让模型生成 h5 小游戏，跑到一半忽然停下，待办还挂在 `in_progress`，
追问"结束了吗"才继续。根因不是模型偷懒：`runLoop` 把**只有文本、没有 tool_calls**
的答复当作回合正常完成（日志 `Agent.run 正常结束: 2 rounds, 1 tools`），而模型回的是
「测试已重写，现在运行验证：」这种**承接句**——它在报进度，agent 以为它交卷了。

- `src/agent/loop.cj` 新增 `ContinuationPolicy`（纯函数 + 指令正文，可单测）：
  需要续跑 = **有待办 InProgress**（模型自己声明"正在做"）**或文本是承接句**
  （以冒号收尾且 ≤400 字符）
- `runLoop` 纯文本收束分支加闸门：命中则注入 `nudgeNotice`（列出未完成待办 +
  "说明性回复不等于完成，也不会被执行"）并继续下一轮，不算回合结束
- 预算硬上限 `MAX_NUDGES = 2`（一直交承接句也必须收场，防自旋）；`iterations <
  maxIterations` 顺带排除轮次软顶——"要求收尾"与"要求继续"两条指令不能打架
- 判据刻意收窄：**不**把"本轮新增的 Pending 待办"算未收尾（`--mock` 先 `todo_write`
  三条 Pending 再派子代理，若 Pending 也算未完成，每回合多续跑两次，pty 断言的
  `4 rounds` 全部失真；遗留 Pending 还会把用户新问的无关问题拽回旧任务）
- 新增 `src/agent/continuation_guard_test.cj`（7 例）：InProgress 用满预算才收场 /
  全部 Completed 立刻结束 / 冒号承接句续跑 / 预算有界 / 遗留 Pending 不续跑 /
  软顶不续跑 / Pending-only 不续跑

### 修复（会话循环：工具刚失败就纯文本收场——补第三条结构性判据）

真实 provider 长任务实测（2026-11-06，`glm-5.3-flash`，贪吃蛇 + 自测）：模型跑自测拿到
`exit code: 1`（`❌ spawnWalls 段数 6~9 got=4`，14 通过 1 失败），随后只回一句
「发现真实 bug：…修复 `spawnWalls`，要求整段有效才计入并重试。」就收场——工具没再调、
bug 没修、既没给用户最终答复，也没说"卡住了"。会话证据：`s1793943403.418.2.json`
第 [15] 条 `exit code: 1` → 第 [16] 条纯文本承诺句 → 回合结束（`8 rounds, 6 tools, 590245ms`）。

两条旧判据全漏，且漏法很典型：本轮模型**从未建待办**（推理型模型常态），那句承诺句又以
**句号**收尾而非冒号。判据只能靠**结构**，不能靠措辞：

- `src/agent/loop.cj`：`ContinuationPolicy.needsContinuation(text, hasInProgress, lastToolFailed)`
  新增第三条判据——**上一批工具结果里有失败（isError / 非零退出码）、其后模型只回文本**
  → 视为未收尾，必须续跑；与模型是否用 `todo_write` 无关
- `runLoop` 回填工具结果时记录 `lastToolFailed`（本批任一条 `isError` 即置真，下一批工具轮
  覆盖重置）；`nudgeNotice(open, round, toolFailed)` 在工具失败时额外点明
  「上一批工具调用返回了失败（结果标记 isError / 非零退出码），问题还没有解决，不要就此收束」
- 预算不变（`MAX_NUDGES = 2`）：模型若反复只回文本，用满两次即收场，不会自旋
- `src/agent/continuation_guard_test.cj` +2 例（共 9 例）：**工具失败 + 纯文本 → 必续跑**
  （1 工具轮 + 1 收尾 + 2 续跑 = 4 次请求，且注入的指令含"还没有完成"/"工具"）、
  **工具成功 + 纯文本 → 照旧结束**（2 次请求，专防"无条件续跑"作弊把 `--mock`/pty 轮数搞失真）

### 修复（MCP：`_` 前缀的示例键被当成真实服务器去连接）

启动即 4 条 WARN：`_example_stdio initialize 无响应` ×2、`连接服务器 _example_stdio 失败，跳过` ×2。
`settings.json` 模板里的 `_example_stdio` / `_example_sse` 本意是**文档示例**，解析循环却把它们
当成真实服务器，每次都真去跑一遍 `npx -y …`。

- `libs/cjcfg/src/config.cj`：`mcp_servers` 段解析跳过名称以 `_` 开头的键（示例即示例，不连接）
- `libs/cjcfg/src/mcp_servers_test.cj`（新建，2 例）：示例键（哪怕 command/url 齐全）一律不出现；
  正常键的 `transport` / `command` / `args` / `url` / `env` 照旧解析（防跳过逻辑误伤）

### 未修记录（P1：空响应误判，留待后续）

本轮实测 `LLM 返回空响应，重试 1/3` ×2（间隔 79s），而埋点显示
`deltas=17480 chars=63909`——响应里确有增量，是**只有推理增量、正文为空**的响应被误判成
"空响应"，590s 里约 158s 纯空转。后续应把判定放宽为"本次请求已收到推理/正文增量即不算空"。

### 修复（会话循环：忙时输入只入队，回合结束后作新回合——连发两条不再丢任务）

用户实测：先发「生成个 h5 小游戏」，紧接着发「郑州天气怎么样」——只跑了后者，
前者**从未被处理**。根因不是模型不听话，而是 v1.3.22 引入的 steer 中途注入：

- 旧实现 `Agent.onRequestPendingInput` 在 runLoop **每轮 LLM 请求前**排空 TUI 队列，
  以**裸 user 消息**注入当前回合。第 1 轮（还没做任何工具调用）也会排空，所以忙时
  补发的第二条会混进第一条任务的回合里，模型按后一条作答，先发任务的语言语义被覆盖；
  注入时只给用户打了一行 `[收到排队输入，将在本轮响应中处理]`，模型侧**无任何标注**
- 回合结束时 `entries.cj` 再取队列——此时已被排空 → 两条消息只剩一条真正执行

修复（回退到 v1.3.22 之前的语义，与 atomcode 的"忙时入队、`Ctrl+X` 中断后逐条发送"一致）：

- `src/agent/loop.cj`：删除 runLoop 每轮开头的排空注入块与 `onRequestPendingInput` 回调
  （**回合内不再消费排队输入**）
- `src/entries.cj`：删除 `agent.onRequestPendingInput = { => tui.dequeueInput() }` 接线；
  保留回合结束后的 `dequeueInput()` → `setAgentRunning(true)` → `onSubmit(next)`，即排队
  消息**逐条作为新回合**发送（先置忙堵住调度窗口）
- 交互不变的部分：忙时 Enter 只入队（不打断当前回合）、状态行 `排队 N 条待发送`、
  Esc 中断当前回合并保留队列、Ctrl+C 两级中断；并行仍走子代理/后台任务槽位，不靠注入

测试同步（旧契约的 steer 用例整体改写）：

- `src/agent/pending_input_test.cj` 重写 5 例：回合内**不注入**（每次模型请求与每次工具
  执行时 user 消息恒为 1 条）、连发两条**留在队列且 FIFO 顺序不变**、回合结束后逐条作
  新回合（先发任务仍在历史最前、各自恰好一次）、中断后队列原样保留、空队列不产生额外回合
- `src/tests/tui_app_test.cj`：忙时入队用例注释改为新语义，新增 `testQueuedMessagesDequeueInFifoOrder`
  （忙时连发两条 → 回合结束后按 FIFO 逐条出队）
- `scripts/tui_pty_test.py` 场景 10/11 改断言：不再等 `收到排队输入`；改为断言"回合内无注入
  标记 + 第一回合跑完（4 rounds）+ 随后排队消息自己开新回合（总结条 `1 round`，因 mock
  的 callCount 跨回合累计）"；场景 11 保留"Esc 中断 → 队列消息作新 turn"，并加无注入断言

## [Unreleased]（历史）
### 新增（后台任务层：bash 不再阻塞回合 + 三处统一观测面，版本 1.6.5 → 1.6.8）

借鉴 AtomCode 的执行模型：agent 循环不该被一条长命令卡住，回合内可以并发跑多条命令。
原实现里 `bash` 一次调用要把命令跑完才返回，一条 30 分钟的 `npm install` 就把整个回合顶住。
分三批落地。

**B-1 任务层三件套 `bash_start` / `bash_poll` / `bash_kill`**（`src/tools/background_task.cj`）

- **独立进程组**：`setsid` 起进程，超时/取消用 `kill -9 -pgid` 连根带走——只杀父进程会留下
  握管道的后代，读线程永远等不到 EOF（这正是 `cmd | tail` 卡死那条坑的同一根因）。
- **短命令不退化**：≤200ms 抢跑窗口，命令当场跑完就直接交出结果，不必"起了再轮询"。
- **增量收割**：按字节游标只交付新增输出；非终态只交完整行 + UTF-8 边界回退（中文不会
  半字乱码）。落盘超上限**停写但继续抽管道**——否则子进程写满管道阻塞，任务永远不结束。
- **8 槽位上限**（`max_background_tasks`）：满了直接拒绝并给出「在跑什么 + 怎么腾」，不排队。
- **并入 bash 单一授权面**：三件套经 `capabilityToolAlias` 归到 bash，`bash_start` 的 command
  同等受命令白名单/黑名单约束，不是绕过审批的后门。
- 四键配置：`max_background_tasks` / `background_task_timeout_ms` /
  `background_output_max_kb` / `background_poll_max_chars`（模板 + 解析 + 序列化齐改）。
- 退出回收：TUI `finally`、CLI/JSON 尾部统一 `killAll`，退出不留孤儿进程。

**B-2 可观测面：TUI 面板行 + Web 面板**

- 新增 `libs/cjterm/src/bgtaskpanel.cj`（独立面板，不并入 Agents 面板：`AgentRow` 的
  iterations/tokens/currentTool 语义对 bash 任务完全不适用），全宽独占一行带叠在
  Tasks/Agents 之上，超 3 条折 `+N more`，窄于 40 列不渲染。
- **耗时按秒实时递增**：变更签名**故意不计**运行中耗时（否则每秒都"有变化"），渲染时用
  `now - startedAt` 现算；主循环只在真有可见变化时 `markDirty`（`scheduler.cj:225` 那次
  "高频回调淹没主循环"的同款教训）。
- **状态行兜底**：面板不渲染时（窄终端 / 高度不足）仍报 `2 bg (2 running)`——不至于
  "起了长命令，界面上一点反馈都没有"。
- **全终态自动收起**：无运行中任务后等 `fadeAfterSecs`（默认 8 秒）再淡出，`height()` 一并
  归零（只不画却仍占位，会在底部留一块洗不掉的空白）。终态行有回看价值（`bash_poll` 读
  结果、看退出码与耗时），但一个 3 秒跑完的任务常驻底部直到进程退出，观感就是"框赖着
  不走"；新任务推送（或表被清空）立即复位，`fadeAfterSecs <= 0` 关闭该行为，时钟可注入
  （`setClock`）所以单测不依赖真实时间。
- **Web 侧协议 v5 → v7**：v6 加 `bg_task` 帧（服务端→浏览器，按 `task_id` upsert 单行，
  终态留最近 32 条，与后端 `BackgroundTaskRegistry.keepFinished = 32` 同值），前端并列
  `#bg-panel`；v7 加 `bg_slots` 帧承载**两本槽位账**的全局快照，只在账变化时推，新连接
  握手后补推一次（否则重连要等下一次任务事件才看得到）。

**B-3 收敛为"只统一账，不统一表与名"**

- **表不合并**：`BgTaskState` 是「一次进程的生死」（进程组 kill + 读线程 wait），`AgentNode`
  是「父回合要等的阶段」（iterations / DAG barrier / token 预算）——硬并会把一个状态机撑成
  两种语义。
- **名不改**：`bash_start` 对模型零样本自解释；改名要动提示词、能力清单、
  `capability.cj:433` 授权映射、6 库测试与用户 skill 白名单，收益远小于代价。
- **面板不合并**：Agents 面板承担 Ctrl+G 焦点切换与「Tasks 左 / Agents 右、底沿对齐」，
  pty 有真实断言；焦点切的是"看哪个子代理的转录"，与"后台进程还活着"不是一回事。
- **真正落地的是统一观测面**：TUI 面板标题 `bg 2/8  agents 1/4`、回合总结条 `N/4 agents`、
  Web `bg_slots` 段三处同一口径——上限/用量为 0 表示不限（只写用量）；某入口不启用子代理
  （Web 模式不建 `SubagentScheduler`，上限传 0）时整段省略，**不画一个永远不变的假账**。
  标题按显示宽度三级降级：带账 → 只留任务计数 → `bg 1r/0d`。

**测试 +49**：根包 23（任务层纯函数 7 + 真进程 10 + 事件源 4 + `bg_slots` 帧 2）、cjcfg 四键 3、
capability 三例（含 `bash_start` 走 bash 授权面）、cjterm 面板 17（格式化边界、签名忽略运行中
耗时但跟踪输出量与终态、渲染状态词、折叠、ASCII 降级、槽位账两种口径、自动收起 5 例）、
根包 UI 3（回合总结条存活提示 0 / 负数 / 正数）。

**门禁**：`test.sh` **627 例全绿**、`test_libs.sh` **237 例全绿**（cjterm 142）、`cjpm build`
零代码告警（`--static` 驱动提示 ×5 例外照旧）、`cjh --mock` 端到端通过、`tui_pty_test.py`
77 通过 0 失败。

### 修复（WS 断开不再"无条件打断本轮"：加 `web.keep_running_on_disconnect`）

上一轮给 WS 写失败加了容错（`WsSendGuard`），但端到端复跑发现**还有一层**：
cjh 的断连处理本身就会打断 agent 回合 ——

```
[2026-10-31T23:54:12] [WARN] Agent.interrupt 已请求：interruptFlag=true + abort() 已调用
[2026-10-31T23:56:21] [WARN] WebChannel 发送失败，连接判定为断开，后续帧跳过（guard 生效）
[2026-10-31T23:56:21] [WARN] Agent.run 被用户中断（24 轮后）
```

触发点 `gateway/channel.cj` 的 `interruptSession()`（WS 断连时调用，原注释：
"连接已断：本轮按 cancelled 收尾（不是故障，是用户那头没了）"）。
对交互式使用这是合理的；对**无人值守的长任务**是灾难：灵渠迁移台实测 WebView 只重连一次，
整轮 AI 迁移（40 次工具调用、已经把交叉编译跑到 `exitCode=0`）当场作废。

- `settings.json` 新增 `web.keep_running_on_disconnect`（默认 `false`，**保持老行为**）：
  打开后断开只记一条日志，本轮**继续跑完**、结果落会话文件，客户端重连靠
  `history_messages` 补看；待审批的请求仍然立刻按拒绝收场（避免空等到超时）。
- 新增纯函数 `disconnectAction(running, keepRunning)` → `none` / `keep` / `cancel`，
  测试 `src/tests/disconnect_policy_test.cj`（3 例：空闲不动 / 默认打断 / opted-in 不打断）。
- `cjcfg` 的 `CjhConfig` 增加 `webKeepRunningOnDisconnect`，`web` 段解析与序列化同步。

**给调用方的建议**：驱动长任务（迁移/批处理）时把它设为 `true`；纯交互式前端保持默认。

**实机验证**（灵渠迁移台 0.39.7，`~/.cjh/settings.json` 置 `web.keep_running_on_disconnect=true`）：

```
[00:08:53] 客户端断开，本轮继续执行（web.keep_running_on_disconnect=true）
[00:11:01] build 落档 exitCode=0
[00:13:03] Agent.run 正常结束: 41 rounds, 49 tools, 328028ms
页面侧：wsReconnects=13（断连 13 次）  回合照常跑完
```

对照：上一轮没有这个开关，同样的重连下 `Agent.run 被用户中断（24 轮后）`，整轮作废。

### 修复（WS 写失败不再打死整轮 run）

灵渠迁移台 0.39.7 端到端实测（`m3u8dl-tauri` 全自动迁移，Windows + Git Bash）：
WebView 侧断开并重连两次后，cjh 仍往**旧连接**写帧，抛出

```
23:18:32 [ERROR] Agent.run 顶层异常: SocketException: Failed to write data 10053 …
     at web_channel.cj:142（WS 写） ← agent/loop.cj:723
```

后果不是"少收几帧"：**整轮 agent run 当场结束**，正在跑的 build 工具的 `tool_result`
永久丢失，页面永远停在 `tool_start:24 / tool_result:23`，落档监管随后误报"AI 在绕圈"。
一次网络抖动就把整轮迁移打水漂。

- `WebChannel.sendWs` 现在自己吃掉写异常：记一次日志 + 把连接判死，后续帧直接跳过，
  **不再抛穿调用栈**；agent 照常把这一轮跑完（结果仍落会话文件与 `.lingqu/` 落档），
  客户端重连后靠 `history_messages` 补看。
- 新增 `src/web/ws_send_guard.cj`（`WsSendGuard`，纯状态机，可单测）：
  `allowsSend` / `onSent` / `onFailed`（**只有第一次失败回报 true**，据此只打一条日志，
  不刷屏）/ `summary`（`ws sent=N failed=M dead=… err=…`，排障一眼可用）。
- 测试 `src/tests/ws_send_guard_test.cj`：初始可写、失败后跳过、重复失败只上报一次、
  摘要带计数、无失败时不带 `err=`。socket 本身的行为不造假（按 AGENTS 门禁第 5 条，
  网络/进程行为以实机为准）。

### 修复（heredoc 回归持久会话 + 会话 shell 补 PATH）

**1. heredoc 不必再分流。** 0.39.4 曾把它判成"会话装不下"而分流到非会话路径
（`bash -c` + base64），代价是不共享 cwd/env。真因是包装把收尾 `}` 与 heredoc 终止符
挤在同一行（`… EOF; } 2>&1; echo …`），终止符不独占一行 → bash 继续从 stdin 读正文 →
标记永不出现 → 卡到超时。把收尾 `}` 挪到**独占一行**（`{ <cmd>\n} 2>&1; …`）后，
heredoc 在会话里就能正常跑（探针：同一条 heredoc，旧包装卡住、新包装输出齐全），
`needsFreshShell` 整段删除。

- 回归用例 `BashHeredocInSessionTest`：① heredoc 在会话里跑通（旧包装实测 5.1 s 超时 FAIL）；
  ② heredoc 里的 `$(pwd)` 读到的是**会话 cwd**（旧分流读到 cjh 进程 cwd，FAIL）。
- 非会话路径（`BashTool(secs, useSession: false)`）保留：语义是 stderr 分离 + 不共享会话状态，
  由显式构造使用，不再当"某种命令的逃生口"。
- 已知残留：命令以续行 `\` 结尾时，收尾的 `}` 会被拼进续行（极端罕见）。

**2. 会话 shell 的 PATH 补齐**（新文件 `src/tools/shell_path.cj` + `src/tests/shell_path_test.cj`）。
cjh 用**绝对路径**找到 Git Bash，但那个 bash 的 `/usr/bin` 未必在继承来的 PATH 上 ——
此时 agent 跑 `cat`/`sed`/`grep` 全是 `command not found`（退出码 127），
看起来像"命令写错了"，其实是 shell 环境缺件。实测现场（隔离测试暴露）：

```
会话内 PATH = …/cangjie-stdx/…:…/Cangjie/bin:…   ← 一个 Git/MSYS 目录都没有
/usr/bin/bash: line 3: cat: command not found
```

修法：命令前追加一次（幂等，`__CJH_PATH_FIXED` 守位）`<shell 目录>`、
`<shell 上级>/usr/bin`、`<shell 上级>/mingw64/bin`；**追加不覆盖**，不改变用户已装同名命令的
优先级；非会话路径同样补。回归用例 `testSessionShellHasCoreutilsOnPath`
（`command -v cat` / `command -v grep`，`command` 本身是内建，所以不依赖 coreutils）。

实测：Windows + Git Bash 下 `export PATH="/c/Windows/system32:/c/Windows"` →
`command -v cat` MISSING；补丁后 → `/D/Program Files/Git/usr/bin/cat`（GNU coreutils 8.32）。

### 修复（bash 会话完成判据：标记走 fd 3 + 修正分流误判）

灵渠迁移台 0.39.5 全自动迁移实测：agent 跑 `main.exe build --path . 2>&1 | tail -50`，
命令 **27 秒就跑完**、落档也写了，但 **tool_done 永远不来**，回合挂到超时。

- **根因（两族，探针实测区分）**
  1. **标记被命令改道吞掉**：会话靠 stdout 上的标记行判结束
     （`{ cmd; } 2>&1; echo CODE; echo marker`）。命令若把 shell 的 fd1 永久改掉
     （`{ exec 1>/dev/null; echo hi; }`），CODE 与 marker 会一起被带走 → 读线程永远等不到。
     实测该形态下 stdout 只剩 `hi`，CODE/marker 全在目标文件里。
  2. **右端等 EOF、左端后代握着写端**：`cmd | tail` 的 `tail` 要等 stdin EOF 才输出，
     命令留下的后代进程握着同一个写端就不退（实测：6 秒的 `sleep` 让 `tail` 多等 6 秒）→
     `}` 不返回 → 排在后面的 marker 永不到来。这一族**与走会话还是走新进程无关**，分流治不了。
- **修 1（fd 3）**：退出码与标记改写到**独立 fd 3**
  （`exec 3>&1; { cmd; } 2>&1; echo CODE 1>&3; echo marker 1>&3; exec 1>&3`），
  命令怎么折腾 fd1 都影响不到结束信号；命令之后再把 fd1 复位回管道，
  避免"一条命令把会话输出永久改道"污染后续所有命令。回归用例 `BashMarkerFdTest`
  （`{ exec 1>/dev/null; echo hi; }`，老包装必红；Windows+Git Bash 与 Linux 均可跑）。
- **修 2（回退错误分流 + 口径）**：0.39.5 曾把"含 `|` 或 `>`"也判为需走非会话路径。
  实测证明 marker 本来就在管道外面、吞不掉（`> file` 更是 0s 返回），
  该分流**没有收益、只白丢 cwd/env**，已回退为**仅 heredoc（`<<`）**分流。
  真正的治法写进工具描述与超时提示：长命令用 `<cmd> > build.log 2>&1` 再 `read_file` 看日志，
  不要 `| tail`。
- **超时当场存证**：新增 `src/tools/shell_diag.cj`（`procSnapshotOf` / `clipProcSnapshot`，含单测），
  在杀会话**之前**抓一份进程快照（去 ps 表头、逐行裁长、15 行 / 900 字符封顶）塞进超时 ToolResult。
  它会随 tool_done 进灵渠的 `<工程>/.lingqu/agent/trace.jsonl`，下次不必靠推理猜"谁握着管道"。
- **PowerShell 非会话路径不再静默丢命令**：历史实现算了 base64 却没用，`effective` 被换成
  `cmd /c timeout /t N & taskkill & echo __CJH_TIMEOUT__`，命令本体被丢掉、调用方只能"静默等到超时"。
  现改为明确失败并给出改法（装 Git Bash / 去掉 heredoc）。
- **未验证**：Linux 侧门禁（`scripts/test.sh`）与 PowerShell 模式下的快照采集本机无法执行；
  fd 3 与分流回归已在 Windows + Git Bash 跑通。

### 破坏性变更：工具链迁移到 Cangjie 1.2.0

- **目标 SDK：Cangjie 1.0.5 + stdx 1.0.5.1 → Cangjie 1.2.0 + stdx 1.2.0.1**。7 个 `cjpm.toml` 的 `cjc-version` 全部改为 `1.2.0`；代码已实质依赖 1.2.0 的 stdx 路径，**Linux 开发机/CI 必须同步升级 SDK 与 stdx**（`cjpm.toml` 的 Linux target 段 `path-option` 仍指向 `cangjie-stdx-linux-x64-1.0.5.1`，升级时一并改）。
- **stdx 公共 API 三处变更已适配**：`DerBlob` 从 `stdx.crypto.x509` 迁到 `stdx.crypto.common`；`TlsClientConfig.domain` 改名 `serverName`；`CertificateVerifyMode` 只在 `stdx.net.tls.common` 导出且 `CustomCA()` 改收 `Array<stdx.crypto.common.Certificate>`（`systemRootCerts()` 的返回需逐元素上转）。原在 cjutil + cjllm 三处重复，现收敛为 `cjutil.buildTlsClientConfig(host)`。

### Windows 原生门禁（`scripts/test_win.ps1`）

- **一条命令跑完 Windows 侧**：stdx 自动探测（`-Stdx` / `CJH_WINDOWS_STDX` / `CJH_STDX_ROOT` / `~/.cangjie/stdx` / `<盘>:\cangjie-stdx\...`）→ 先给"源码 import stdx 的 libs"临时补 `[target.x86_64-w64-mingw32.bin-dependencies]`（cjpm 的 bin-dependencies 不向依赖包传播）→ 根包派生 Windows 配置（清 `--static`、`link-option = "-lcrypt32 -lws2_32"`）→ `cjpm build` + `cjpm test` → 逐包 `libs/*` → 结束恢复全部基线。结果分 `FAIL` / `ENV`（工具链版本不匹配）/ `SKIP`（缺 stdx），后两者退出码 2。
- **`cjpm test -j 1` 串行跑**：Cangjie 1.2.0 的 `cjpm test` 默认并行，而本仓库测试大量共享全局态（Theme/Ansi、`CJH_CONFIG_DIR`、临时目录）→ 并行下同一份代码两次跑失败集合都不同。串行后结果确定。
- **实测**：Windows 11 + Cangjie 1.2.0 / mingw32 + stdx 1.2.0.1 → **7 个目标全 PASS、0 FAIL、0 SKIP、构建 0 告警**；用例数 根包 **539** + cjcfg 14 + cjconfig 7 + cjllm 49 + cjlog 1 + cjterm 83 + cjutil 13 = **706 例全绿**；`--mock` 端到端通过（4 段工具链 + FINAL-DONE）。

### 修复（Windows 原生跑通暴露的真问题）

- **GlobTool 在 Windows 上 `*` 跨目录**：`Directory.walk` 的 `fi.path` 用 `\`、glob 模式一律 `/`，未归一导致 `makeRelative` 前缀全部落空、退回绝对路径，`*.txt` 匹配到 `sub\c.txt`、输出也变绝对路径。`considerGlobFile` 前置 `toSlashPath` 归一，输出统一 `/` 风格。
- **子代理简报在 Windows 丢上下文**：`summarizeFrom` 提取路径只认 `/`（byte 47），Windows 路径一个都提不到。改为同时认 `\` 并回溯 token 边界、补上盘符（`C:`），子代理 briefing 恢复携带"涉及文件"。
- **`ast_grep` 降级路径依赖外部 `grep` 二进制**：Windows 无该命令 → 整个降级直接报错。改为进程内复用 `GrepTool`（同一套 walk + Regex），跨平台可用。
- **转录路径 / 语料清单路径混排**：`writeSubagentTranscript` 与 `refManifestPath` 用 `\` 的 base 拼 `/` 会得到 `C:\x/y.md`；统一归一为 `/` 风格输出。
- **cjterm 平台守卫收口**：`term_posix.cj` 的 termios 声明与常量、`term_windows.cj` 的 Win32 常量、`term_util.safeFromUtf8`、POSIX 专属 import 全部补 `@When`；顺手删 6 个纯死常量（`ENABLE_WINDOW_INPUT`/`WAIT_TIMEOUT` 等）。**Windows 构建告警 32 → 0**。
- **死代码清理**：删掉无调用方的 `TuiBridge.requestApproval(prompt)` 单参重载（1.2.0 会对未使用的 public static 报 unused function）。

### 测试（跨平台化）

- **临时目录全部跨平台**：新增 `cjutil.tmpDir()/tmpPath(name)`（POSIX `/tmp`、Windows `%TEMP%`、`CJH_TMP` 可覆盖）；16 个测试文件约 95 处 `/tmp` 字面量改为 `tmpPath(...)`（断言里的期望路径同步），`--mock`/`--startup-log`/ref 临时克隆等**非测试默认落点**一并改。
- **清理不再 shell 出去调 bash**：`removeTree`/`removeTreeForTest` 改 `std.fs.removeIfExists(recursive: true)`——原实现 Windows 上抛异常被吞、目录残留，导致 skills/trust/ast_grep 六例 `path is already exists`。
- **颜色断言不再受 `NO_COLOR` 影响**：8 个断言 ANSI 色的用例开头显式 `Ansi.noColor = false`（Linux CI 通常不设、本机设了 `NO_COLOR=1`）。
- **POSIX 专有用例显式守卫**：bash 工具/会话 16 例、grep-glob 快慢路径与 symlink 6 例、示例 shell 插件 3 例、bracketed paste 解码 1 类；单个依赖 bash 管道的用例用文件级 `posixShellAvailable()` 运行时跳过（`@When` 不能加在 `@TestCase` 方法上）。
- **cjllm mock HTTP server**：Windows 上「带未读入站数据 close」会发 RST（10054），内核丢弃已写响应 → chunked 3 例失败、连接关闭定界读到空。改为回写前先 drain 客户端请求（`KeepAliveServer` 自己会读，跳过）。

### 变更
- **开源许可证明确为 MIT**：新增 [LICENSE](./LICENSE)（Copyright (c) 2026 yangyongzhen）、`cjpm.toml` 补 `license = "MIT"` 字段、双语 README 徽章与 License 段落指向该文件。
- **README 补齐生态价值的两条实证**：①「工程踩坑经验」由一句话概括改为量化描述（**51 条 / 1000+ 行**，每条含现象 + 排查铁证 + 可复用配方）；② 新增「向上游反馈的问题」小节，列出提交给 `Cangjie/UsersForum` 的 **12 条（#3473–#3484）**缺陷与提案，其中静态链接下 `cjpm test` 崩溃、Windows 目标 `--static*` 静默无效两条带 issue 直链与 A/B 实测对照，并记录复核中推翻自身 3 条旧结论的经过（中英双语同步）。

### 新增（Windows 原生测试门禁）

- **`scripts/test_win.ps1`**：一条命令对齐 Linux 的 `test.sh` + `test_libs.sh`——先给"源码 import stdx 的 libs"临时补 `[target.x86_64-w64-mingw32.bin-dependencies]`（cjpm 的 bin-dependencies 不向依赖包传播），再把根包 `cjpm.toml` 派生为 Windows 版（清 `--static`、`link-option = "-lcrypt32 -lws2_32"`）→ `cjpm build` + `cjpm test` → 逐包 `libs/*` → 结束恢复全部基线（含强杀兜底、派生态自检）。windows stdx 自动探测（`-Stdx` / `CJH_WINDOWS_STDX` / `CJH_STDX_ROOT` / `~/.cangjie/stdx` / `<盘>:\cangjie-stdx\...`）。区分 `FAIL`（真红）/`ENV`（工具链版本不匹配）/`SKIP`（缺 stdx），后两者 exit 2。实测：cjterm 83/83、cjconfig 7/7、cjlog 1/1 全过（共 91 例），0 告警。
- **cjconfig 的 Windows 可跑化**：`test_env_helper.cj` 的 `foreign func setenv` 加 `@When[os != "Windows"]`（Windows 链接期 `undefined symbol: setenv`）；`testEnvOverrides` 的 env 段挪到文件级 `env_override_helper.cj`（`@When` 不能加在 `@TestCase` 方法上，Test 宏会报 `unexpected conditional compilation directive`）；测试目录改用跨平台 `testTmpPath`（POSIX `/tmp`，Windows `%TEMP%`）。
- **cjterm 解除对 cjutil 的依赖**（`safeFromUtf8` 内联进 `term_util.cj`）：此前终端库只为一处 POSIX 代码的 UTF-8 辅助就依赖带 stdx 的 cjutil，Windows 原生 `cjpm build` 直接编不过。现 cjterm 对 stdx 零依赖，可独立构建/测试。
- **补齐 POSIX 侧 `@When` 守卫**：`term_posix.cj` 的 `tcgetattr/tcsetattr/ioctl` 文件级 foreign 声明、`tty_out_test.cj` 的 `pipe` 与测试类、`trace_test.cj` 的测试类——此前守卫只挡住类，mingw 缺这些符号导致链接期 undefined symbol。
- **测试临时目录跨平台**：新增 `libs/cjterm/src/test_tmp_test.cj`；Windows 落 `%TEMP%`（`/tmp` 在 Windows 会解析到盘根 `C:\tmp`，普通用户无权限），清理改用 `std.fs.removeIfExists(recursive: true)` 取代 `bash rm -rf`。

### 修复（S3 阶段复审收口）

- **`max_subagents: 0` 让进程起不来**（P1）：`Semaphore(0)` / `Semaphore(-1)` 会抛 `IllegalArgumentException`（实测 `Invalid amount to acquire.` / `Negative count.`），而设置文档语义是「四键 0 = 对应项不限」——用户按文档配 0 后 `runTui` 在构造 scheduler 时抛异常，直接「启动失败」退出。现 `SubagentScheduler` 用 `Option<Semaphore>`：并发上限 ≤ 0 = 不限（`acquire` 恒成功、`release` 空操作），另三键 0 的语义不变。
- **派生闸门 TOCTOU**：旧用法 `allowSpawn() → acquire() → recordSpawn()` 三步分离，而 DAG 会把同批多个 `task` 调用**并发**执行（explore 无写边、不建依赖），多线程可同时通过判定而越过 `max_tasks_per_turn`。新增原子 `tryBeginSpawn()`（判定+计数同锁）、`undoSpawn()`（排队被中断时退回名额），`spawnSubagent` 改走新路径。
- **超时丢弃已产出结论**：方案C §6 要求超时回父文本带「已产出部分：<最后文本>」，实现只回一句「已中断并回收引用」——子代理跑出来的半截结论被丢（白烧 token）。现超时路径导出子代理最后一条 assistant 文本（≤800 字符），并把已完成轮次归账到面板（此前恒 0）。
- **Agents 面板在非 UTF-8 终端混排**：`TuiApp.run` 统一重设 8 个组件的 `setUtf8` 时漏了 `agentsPanel`（构造默认 `utf8=true`），其它面板降级成 `+-|` 后它仍画 `╭─╮│` 与 `▶ ✓ ✗`。补上接线。
- **Agents 面板窄终端右边框被裁**：`labelBudget` 钳到 2 且工具列永不丢弃，行内容超 `panelW-2` → `Canvas.truncate` 从右侧裁掉边框（实测 75/80/90 列 + 当前工具非空必现：`│ ▶ explore*  并  2/5  ↑1.2k  re`）。改为按显示宽度预算、预算不足时**逐级丢列**（先当前工具列、再 ↑token 列，宽度让给 label）。`height()` 同时新增 cols 版重载，与 `render` 共用「太窄不渲染」判据——此前窄终端上面板不画却照占布局行（cols=60 实测 height=4、渲染 0 行）。
- **限流退避期间不可中断**：`sleep(2s/5s/10s)` 退避窗口内 Ctrl+C / 子代理墙钟超时最长 17s 无响应（像死机）。新增可中断 `backoffWait`（200ms 切片轮询 `isCancelled`），取消时抛 `StreamInterruptedException` 走中断路径；顺手修正「最多 2 次：1s/3s」的过期注释（实现是 3 次 2/5/10s）。
- **pty 场景 4c 假绿**：断言 `expect("│")` 会命中 Agents 面板自身的左右边框，Ctrl+G 完全失效也是绿的。改断焦点切换的即时反馈行 `── 焦点: explore·并发审批一号 ──`，并覆盖「子1 → 子2 → 父」完整循环。

### 测试（本次收口）

- `libs/cjterm` `agentspanel_test` 6 → **9 例**：新增窄宽度右边框（75/80/90 列）、非 UTF-8 降级、`height(outH, cols)` 判据；`cjllm` 新增 `backoff_test` **4 例**（立即取消/走满/中途取消/0ms 边界）；`subagent_support_test` 新增 **5 例**（并发 ≤0 = 不限、`tryBeginSpawn` 8 线程抢 2 名额精确限流、`undoSpawn` 回退、变更检测不重复通知、`resetTurn` 清节点）；`core_funcs_test` 新增超时携带「已产出部分」e2e 1 例。
- 面板行为在临时工程实跑验证（`cjpm test` 9/9 绿）；scheduler 与 `backoffWait` 用隔离探针编译执行验证（16 项 / 8 项断言全过）。


## [v1.5.1] - 2026-10-17

### 新增
- **Web 通道对外契约补齐（面向桌面客户端集成）**：WS 控制帧真正生效并被前端消费——`switch_model` / `compact` 必回 `ack`，`cancel` / `abort` 必回 `cancelled`（`was_running` 如实反映帧到达时是否有回合在跑），**不再静默**（渠道未注册才忽略）；新增 `capabilities` 能力自述（`src/web/capabilities.cj`，如实枚举入站 7 种 / 出站 9 种帧面，含 `structured_errors` / `diff_in_tool_result`）、消息身份 `FrameMeta{session_id, turn_id, message_id}` 随帧贯穿、**WS 审批通道**（`approval_request` / `approval_response`）与工具结果**结构化 diff**（`src/tools/textdiff.cj` 纯函数 + `ToolResult` 携带 `DiffInfo`）。
- **Web 侧设置与工作区**：`GET/PUT /api/mcp`（MCP 设置读写）、`POST /api/workspace`（工作区创建）。
- **回合失败信号**：上游失败不再只回一个空 `done`——新增失败分类器 `src/agent/failure.cj`（4 码 + `retryable` 语义），网关先发结构化 `error` 帧再发 `done`（`cancelled` 优先不误报），前端按错误码给文案。
- **截断信号**：done 帧新增**可选布尔** `truncated`（仅 true 时序列化，缺键即"未截断"）——上游 `max_tokens` 截断时客户端不再把不完整答案当成"说完了"；`finish_reason` 保持封闭三值 `stop/cancelled/error` 不变（加第四个取值对老客户端是破坏性扩展）。
- **TUI 输出与 fd 1 解耦** + 端到端 WARN 探针（`scripts/e2e_warn_harness.py`）。

### 修复
- **stdx `readTimer` WARN 污染 TUI 根治**：推翻"连接预热"旧结论，统一 cjutil 单一 HTTP 客户端并落地"包装超时 < `readTimeout` + 全路径 close"配方（`web_fetch` / `web_search`（三引擎）/ firecrawl 全部收敛），`libs/cjutil` 侧再加超时钳制。

### 测试
- `./scripts/test.sh` → **PASSED 517 / SKIPPED 0 / ERROR 0 / FAILED 0，exit 0**（441 → 517：失败分类 14 例 + 控制帧 / 能力自述 / WS 审批 / 结构化 diff / 截断信号等）；`cjpm build` 零代码告警（仅工具链 `--static` 提示）；`scripts/web_smoke_test.py` → **0 失败**（自起停 mock，含能力自述、审批、截断断言）。

### 说明
- **二进制体积**：Linux 单文件 **17,080,696 B**；Windows exe **14,095,360 B**（仅依赖系统库 + `libboundscheck` / `libcangjie-runtime` 两个 runtime DLL，openssl 由运行时 `dlopen`，故随包附带）。
- **不静默降级**：`chat` 帧指定模型但解析失败 → `error(code=model_unavailable, retryable=false)` 并终止本回合（新契约下同时补发终帧 `done`），不做静默降级。

## [v1.5.0] - 2026-09-13

### 新增
- **仓颉内置知识层（三期）**：新增 `cjh ref status / verify / rebuild / update` 子命令（`src/tools/ref_cli.cj` + 新建 `src/tools/ref_update.cj` + `src/main.cj` 子命令分发）。`status`（语料概况）、`verify`（按清单逐文件重算 SHA-256，报缺失 / 被改 / 多余）、`rebuild`（人工增删改语料后重扫重建清单）**全部纯本地**；`update` 是**唯一联网入口**（`git clone --depth 1`，默认 AtomGit `Cangjie-SIG/CangjieSkills` @ `cangjie-1.0.5`），`--source <目录>` 离线刷新、`--repo` / `--branch` 换源、`--dry-run` 只预演、`--restore` 从覆盖前快照回滚。
- **`cjh ref search <关键词>`**：命令行直接复用二期只读检索工具 `cangjie_ref`，与工具同一实现、同一输出。
- **TUI `/ref` 面板**：`/ref [status|verify|rebuild|search <词>|update]` —— 纯本地子命令直接出结果（与 `cjh ref` 同实现）；`update` 不带 `--yes` 时**只打印计划**（语料目录 / 来源 / 分支 / 流程），带 `--yes` 才真正执行；Tab 补全与 `/help` 同步收录。
- **安全设计**：覆盖前快照落 `~/.cjh/cangjie-ref.prev`（**刻意放在语料目录之外**，否则回滚时的"删现网"会连快照一起删）；覆盖流程 = 暂存 → 非空确认 → 换位（仓颉无跨目录 rename、`Directory.create` 又不幂等）；覆盖后重扫清单 + SHA-256 自检，任一环失败自动回滚。

### 修复
- **同名技能刷新会清掉上游非 md 资产**：`refApplyStaging` 原为"整树删除现网技能目录、再只复制 `.md`"，导致 `cangjie-coding` 的 23 个 `.py` + `knowledge.sqlite3`（8.93 MB）被删掉，而 `verify` 全程通过不报警（清单只覆盖 md）。改为**只对齐 `.md`**：删同名技能目录内的旧 md、保留非 md 资产、来源里没有的技能目录不动，并在输出中加对账行（清理旧 md / 保留非 md 个数）。先写复现该缺陷的测试（红）再修复（绿）。

### 测试
- `./scripts/test.sh` → **PASSED 441 / SKIPPED 0 / ERROR 0 / FAILED 0，exit 0**（418 → 441：三期 `ref_update_test.cj` 16 例 + `/ref` 面板纯函数 5 例 + 同名技能覆盖语义 2 例）；`cjpm build` 通过；`--mock` 端到端通过（工具调用链完整）；TUI 侧改动另跑 `python3 scripts/tui_pty_test.py` → **67 通过 / 0 失败**（含新增 `[场景16] /ref 面板：联网闸门`，只测闸门、永不触发 `git clone`）。

### 说明
- **二进制体积硬约束**：技能与语料仍全部作运行时数据（`~/.cjh/`），全仓 `cjpm.toml` 无 `resource` / `embed`；二进制 16,740,216 → 16,834,240 B（纯代码）。
- **离线承诺**：模型触发路径永不联网；`ref update` 是本项目唯一会联网的动作，只能由人显式触发（TUI 里还需 `--yes`）。

## [v1.4.0] - 2026-09-12

### 新增
- **仓颉内置知识层（一期）**：仓内 `skills/` 六篇自研技能 + `scripts/install-cangjie-knowledge.sh` 投影安装。**入口 / 全文分离**——`~/.cjh/skills/<name>.md` 只留描述 + 全文绝对路径（9 篇常驻 6,588 B，此前 20,086 B），全文落 `~/.cjh/cangjie-ref/skills/<name>/SKILL.md` 按需 `read_file` / `grep`；`--with-cangjie-skills` 从 CangjieSkills 分级收录（两个纯 Markdown 技能 + 需 Python 3.11+ 的 `cangjie-coding`，缺 Python 则跳过并提示）；安装幂等，旧版整篇入口自动备份后迁移（`~/.cjh/skills/.backup/`）。
- **仓颉内置知识层（二期）**：只读内置工具 `cangjie_ref`（`src/tools/cangjie_ref.cj`）——对 `~/.cjh/cangjie-ref/` 语料做**纯离线**检索（CJK 2-gram + ASCII 词混合分词、行级打分、命中带绝对 `路径:行号` + 最近小节标题，模型一次调用即可定位后再精读）。语料目录不存在则**不注册该工具**，工具描述常驻 334 B。

### 说明
- **二进制体积硬约束**：技能与语料一律作运行时数据（`~/.cjh/`），全仓 `cjpm.toml` 无 `resource` / `embed`；本次二进制 16,638,088 → 16,694,504 B（+56,416 B，纯代码）。
- 单元测试 379 → **397**（新增 `src/tests/cangjie_ref_test.cj` 18 例），`./scripts/test.sh` 全绿、`--mock` 端到端通过。

## [v1.3.28] - 2026-09-12

### Changed
- **展开态思考块与其后回复之间留一行空行间隔**（`libs/cjterm/src/outputview.cj`）：交织段表在每个段边界预留 1 个虚拟行（`segGap = 1`），并**计入滚动总行数**（`gapTotal` 进 `totalV`，滚动上限 `maxOffset`、可见窗口起点与行号记账同步改用 `totalV`，上滚范围不漂移）；紧邻的上一行本身已空时**跳过**该 gap，不与消息流自带空行叠成两行。实证取自真实 PTY 差分流（非目测）：思考末行 row 20、空行 row 21、回复 row 22。

### Fixed
- **根 `cjpm.toml` 被动态测试态覆盖**（`cjpm.toml`、`scripts/test.sh`、`cjpm.toml.dynamic.bak`）：v1.3.27 发布提交 `b6a11f3` 把动态配置（`compile-option = ""` + `dynamic/stdx`，`version` 一步退回陈旧的 `1.3.4`）带进了仓库——`git show b6a11f3~1:cjpm.toml` 仍是静态 + `version = "1.3.26"`，该提交对 cjpm.toml 的 5 行改动正是"静态 → 动态"。根因：`./scripts/test.sh` 只 `trap restore EXIT`，一次被强杀（超时/中断）的运行把 `cjpm.toml.dynamic.bak` 留在仓库中并随后被提交，此后每次构建产的都是**动态**二进制（README"静态单文件、零运行时依赖"失效，与踩坑 §3.7 / §3.33 同源）。修复：`cjpm.toml` 恢复静态基线（`--static --static-std --static-libs` + `static/stdx`）并升 `version = "1.3.28"`；`test.sh` 的 trap 扩为 `EXIT INT TERM HUP`，并在入口检测到动态态时告警提示先恢复基线；`dynamic.bak` 的 `version` 同步 1.3.28，避免下次意外覆盖再退版本。复验：`ldd` 仅 6 项系统库（linux-vdso / libstdc++ / libm / libc / ld-linux / libgcc_s），产物内 `v1.3.28` 命中 1 次。

### Docs
- `README.md` / `README.en.md` 版本历史补 v1.3.28 行、功能清单指针同步；`docs/cjh功能清单.md` 思考行补齐交织 / 两格缩进 / 空行间隔 / 中间截断描述；`docs/进度记录.md` 补本轮记录。

### Tests
- 本轮是小改动（间距 + 构建配置修复），按用户要求不新增用例，门禁沿用既有全部用例并全绿：`./scripts/test.sh` **379/379**（PASSED 379、SKIPPED 0、ERROR 0、FAILED 0，exit 0）、`libs/cjterm` 包测试 **93/93**（`cd libs/cjterm && cjpm test`，exit 0）、PTY 集成 **61 通过 / 0 失败**（exit 0）、`--mock` 端到端 exit 0（32 行、命中 `FINAL-DONE`）、`cjpm build` success（42 warnings）。
- 空行间隔的验收证据取自真实 PTY 流（差分渲染流解析，非目测）：展开态下思考末行 row 20、空行 row 21、回复 row 22。
- 配置修复的验收证据：`cjpm.toml` 恢复静态后 `ldd` 仅 6 项系统库、产物内 `v1.3.28` 命中 1 次；`./scripts/test.sh` 跑完自动还原静态（`CFG_AFTER=compile-option = "--static --static-std --static-libs"`）。

### Build
- **Linux**：`dist/cjh-linux-x64` = `dist/linux-v1.3.28/cjh-v1.3.28-linux-x64` **16,638,088 B**（静态单文件，`ldd` 仅 6 项系统库；`env -i PATH=/usr/bin:/bin HOME=/tmp` 下 `--mock` exit 0、命中 `FINAL-DONE`）；另出 `dist/cjh-v1.3.28-linux-x64.tar.gz` **5,533,227 B**（内含单一可执行文件，解压即用）。
- **Windows**：`./scripts/winbuild.sh` 交叉编译 → `dist/windows-v1.3.28/cjh-v1.3.28-windows-x64.exe` **13,716,480 B**（同时刷 `dist/cjh-windows-x64.exe`，两者 sha256 前 16 位 `98724a4ed2c0bee1`）+ `dist/cjh-v1.3.28-windows-x64.zip` **4,696,641 B**（单 exe）+ `dist/cjh-v1.3.28-windows-x64-selfcontained.zip` **7,757,804 B**（exe + `libcangjie-runtime.dll` / `libboundscheck.dll` / `libcrypto-3-x64.dll` / `libssl-3-x64.dll`，解压即用）。
- exe 导入表 **7 个 DLL**（CRYPT32 / KERNEL32 / msvcrt / SHELL32 / WS2_32 + libboundscheck + libcangjie-runtime；stdx 静态链接进 exe，无 libstdx DLL）——与 v1.3.22~v1.3.26 一致。
- `dist/SHA256SUMS` 重打 **5 产物**（新增 linux tar.gz）→ `sha256sum -c` **5/5 OK**；zip 内 exe 与 `dist/cjh-windows-x64.exe` 哈希相同；两平台产物均含 `v1.3.28`。
- `dist/windows-v1.3.28/` 暂存目录（exe + 4 DLL）。旧版本产物（`dist/cjh-v1.3.26-*.zip`、`dist/windows-v1.3.25/`、`dist/windows-v1.3.26/`）保留在 dist/ 但不再列入清单——与既往做法一致：`SHA256SUMS` 只覆盖当前版本产物。

## [v1.3.27] - 2026-09-12

### Changed
- **长思考渲染改为「增量折行 + 头段冻结」**（新增 `libs/cjterm/src/thinking_fold.cj`；改 `libs/cjterm/src/outputview.cj`、`libs/cjterm/src/thinking_log.cj`）：`Ctrl+T` 展开的思考块原先每帧对当前轮**从 0 全量重折 + 全量重渲染**——长思考（8192 字符）实测单帧平均 4459µs、峰值 17337µs。现将断行规则抽成共享纯函数模块（渲染表达式仍只在 `OutputView` 一处，避免两份规则漂移），渲染层按 `roundGen`（轮次）/`textEpoch`（文本代数，纯追加不变）/宽度/文本变短判定失效，只重折"尚未写完的最后一行"并推进 `tailStart`，已完成行的渲染结果留在缓存；单轮超限触发中间截断后，头部（前 4096 Rune）内容永久稳定，其折行结果只折一次即冻结（`headText` 快照校验，防文本被整体改写时误用），后续截断只重折"省略标记行 + 尾段"。实测（release 二进制、40×120 终端、8192 字符思考流）：

| 采样 | 改前 avg / maxFoldUs | 改后 avg / maxFoldUs |
|---|---|---|
| renders=240 | 3069 / 10752 | 232 / 4783 |
| renders=360 | 4051 / 17337 | 288 / 4783 |
| renders=480 | 4459 / 17337 | 311 / 4783 |

  典型帧平均 **4459µs → 311µs（约 14 倍）**，峰值 **17337µs → 4783µs（约 3.6 倍）**；峰值只出现在中间截断帧（重折省略标记 + 尾段 ≈150 行，截断会重排尾部 Rune 下标、已渲染行无法按下标复用，属已知上界）。折叠文案、单轮中间截断语义、展开后逐行输出**均不变**。

- **思考块改为「锚点交织」——每轮思考钉在本轮起点、落在自己那条回复之前**（`libs/cjterm/src/thinking_log.cj` 新增 `ThinkingBlock.anchorLines`；`libs/cjterm/src/outputview.cj` 新增 `anchorNewRound()` 并把展开态渲染改为段表交织）：原布局把思考块统一堆在会话末尾（"思考在回复下方"），是早期为流式可见性做的妥协（放消息流上方时滚动后看不见）。思考历史可回看落地后该约束解除，按用户诉求改为**逐轮交织**：每轮开轮时把"下一段内容将要落笔"的行位记为锚点，展开态渲染按锚点把基础行段（`lineCache` 切片）与思考段**交替**输出（段数 ≤ 2×轮数+1，只遍历可见窗口、不做整段拼接拷贝），阅读顺序即 pi transcript 顺序（先看想到什么，再看那条回复）。锚点必须取**末行下标**：`lineCache` 按 `split("\n",-1)` 语义维护、**末行是"当前行"**，而回复是**就地写入**该行，锚点若取 `lineCache.size` 会把思考排到回复之后（退回老布局）。折叠态（默认）**不变**：一行全局摘要贴消息流末尾，作为"有思考可展开"的状态提示始终可见；键位零新增（沿用 `Ctrl+T` / `PageUp` / `Ctrl+U`）。

- **token 计数统一按 k 显示**（`libs/cjterm/src/term_util.cj` 新增 `public func fmtTokenCount`）：实时状态行与思考折叠行此前直接打原始数字（`↑ 123456 tokens` 把状态行挤爆），回合总结条又自己写了一份 k 换算（`1.5K tokens`）——三处格式漂移。现统一入口：< 1000 原样十进制（842）、1000~99999 一位小数（1.2k、99.9k）、≥ 100000 取整 k（128k，省宽度）；整数运算实现（`1.0k` 恰为 `1.0k`，不会出现 `1.10k`），小写 `k` 三处一致（回合总结条 `1.5K tokens` → `1.5k tokens`，并删掉内联换算）。
- **思考内容行去掉逐行 `› ` 前缀**（`libs/cjterm/src/outputview.cj`）：长思考下每行一个 `>` 状符号噪音大、观感差（用户反馈）；块身份已由 `💭` 头部 + 灰斜体（fg 249）+ 背景卡片表达，改为**两格缩进**。缩进宽度与原前缀一致（均为 2 显示列），故折行宽度 `thinkingContentWidth = width - 4` 与全部折行/滚动行为**不变**（零折行风险）。

### Fixed
- **裸控制键泄进输入文本**（`libs/cjterm/src/term.cj`、`libs/cjterm/src/term_util.cj`、`libs/cjterm/src/input.cj`、`libs/cjterm/src/editor.cj`）：`KeyEvent.init(ch)` 无条件把 `Rune(ch)` 写进 `text`，Windows 下 `Ctrl+O`（0x0F）等组合键的字符码因此以"可打印文本"形态泄进输入框（`term_windows.cj` 另有一处 `ch != 0` 分支同源）。现改为控制码不生成 `text`，输入框/编辑器侧再以 `isLoneControlText()` 兜一道；同时保证 Enter/Tab 的 `text` 不被误清（`isPasteCandidate` 依赖 `isEnter && text.size == 1`）。

### Tests
- 新增 `src/tests/outputview_weave_test.cj`（6 例）：单轮"用户消息 < 思考 < 本轮回复"次序、多轮交织序（轮1思考/轮1回复/轮2思考/轮2回复/轮3思考）、进行中轮次贴底流式可见且早期轮随流滚出、折叠态不泄思考正文、上滚回看交织在流中的早期思考、改宽触发冻结缓存重建后交织序不变
- 新增 `libs/cjterm/src/control_key_test.cj`（裸控制键不生成可打印 `text`、Enter/Tab 的 `text` 不受影响）；`src/tests/tui_test.cj` 两例改名并改锁**折叠态**契约（`testCollapsedHintPinnedAtTailWhenDone` / `testCollapsedHintPinnedAtTailWhileStreaming`：折叠摘要钉末尾、不受锚点影响）；`scripts/tui_pty_test.py` 场景15 改为"`Ctrl+T` 展开 → `Ctrl+U` 上滚回看"（新语义下展开后正文不再贴底，视口仍锚会话底部）
- 新增 `libs/cjterm/src/token_fmt_test.cj`（4 例：千以下原样十进制 / 千级一位小数 / 999→1000 与 99999→100000 形态切换 / 负值兜底）；`src/tests/thinking_history_test.cj` 增 `testCollapsedTokenCountInK`（折叠行 `(↑ 1.2k tokens)`、计数为 0 时不显示计数）；`src/tests/tui_test.cj` 增断言「展开态内容行不再带 `› ` 前缀、仅两格缩进」
- 发版门禁：根 `./scripts/test.sh` **379/379**、`libs/cjterm` **93/93**、PTY **61/61**、`cjpm build` 通过、`--mock` 端到端 exit 0
- 新增 `src/tests/thinking_incremental_test.cj`（5 例）：增量性（本帧重折 ≤3 行）、分块渲染与一次性渲染逐行等价、截断态分块等价、进行中与结束后交叉等价、截断后仍保持流式便宜；`ThinkingBlock.headRunes` 由 `applyRoundCap` 写入供渲染层冻结头部。

## [v1.3.26] - 2026-09-12

### Fixed
- **大写字母被当成 Ctrl 组合 → 文本乱码 + 凭空回车/换行**（`libs/cjterm/src/term_windows.cj`）：控制键状态位掩码常量写错——`RIGHT_ALT_PRESSED` 误写 `0x4`、`RIGHT_CTRL_PRESSED` 误写 `0x10`（`0x10` 实为 `SHIFT_PRESSED`），旁附"与 RIGHT_CTRL 同值（Win32 历史怪癖）"的错误注释为其背书。`readKey()` 的 `if (ctrl) { … vk-64 … }` 分支由此把带 SHIFT 位的记录判成 Ctrl，`A..Z` 走 `vk-64`：`M`(0x4D)→13=`CR`、`J`(0x4A)→10=`LF`、`B`→2、`R`→18、`T`→20。Windows Terminal 粘贴大写字母（带 SHIFT 位）→ `Broker`→`\x02roker`、`Rust`→`\x12ust`，且 `M`/`J` 凭空造出回车/换行。修复：按 Win32 规范（wincon.h）改正位掩码（右 Alt `0x1`、左 Alt `0x2`、右 Ctrl `0x4`、左 Ctrl `0x8`、Shift `0x10`），并把判别抽到平台无关新文件 `libs/cjterm/src/win_mods.cj`（`WIN_*` 常量 + `winCtrlPressed/winAltPressed/winShiftPressed`），`term_windows.cj` 改为调用（本地错常量删除，留指向 `win_mods.cj` 的注释）
- **粘贴换行绕过守护直达应用 → 粘贴过程中自动提交**（`libs/cjterm/src/term.cj` 第 679 行）：`readRawStreamPaste()` 末尾早退分支原为 `return this.backend.readKey()`，绕过 `readGuardedRawKey()`（第 361 行：无输入返 `None`；命中 `isGuardedPasteEnter` 则记 `TERM GUARD-DROP` 并 continue）。drain 循环遇抬键记录（Windows 后端 `readKey()` 对抬键返回 `None`）即 `break`，此时 `count == 0` 落入该分支；Windows 裸流粘贴按帧投递（每帧 1~3 条、按下/抬起成对），粘贴文本里的 CR 恰紧跟抬键之后 → 被当真实回车直达应用 → 粘贴中多次自动提交。修复：第 679 行改为 `return this.readGuardedRawKey()`（第 304 行同名调用属另一路径，不动）
- **长文本裸流粘贴逐字逐帧爬行 → 单帧吃干**（`libs/cjterm/src/term.cj`）：真机 `cjh_keys.log`（v1.3.26，13:22 那轮）定量——bulk 窗口 `t=11893970→18502849`（≈6.6 秒）仅投递 **414 字符**（≈63 字符/秒）；标记计数 `TERM pending` **2939**、`TERM bulk` **422**、`mark-paste-stream` 183、`burst` 25、`rate-armed` 12、`GUARD-DROP` 1、`GUARD-MISS` 3；窗口内 14 个 CR 中 13 个折进粘贴文本、1 个被守护丢弃（未泄成真实回车）。根因：`readRawStreamPaste()` drain 循环原为 `while (count < BULK_PASTE_MAX)`，遇 `readKey()` 返 `None`（Windows 后端抬键记录）走 `else { break }` → 每次上层 `readKey()` 只吃 1~3 条记录；粘贴期「按下/抬起」成对投递、抬键紧跟字符之后 → 每帧基本只前进一个字。修复：`term.cj:167` 新增 `private let MAX_DRAIN_RECORDS: Int64 = 4096`（Windows 控制台输入缓冲约 64KB、单条 `INPUT_RECORD` 约 16~20B → 一帧记录总数数千条，4096 足以一次吃干；同时作硬预算兜底，病态后端即使 `hasInput()` 恒真且不消费记录也不会死循环）；`term.cj:652` 循环条件改 `while (count < BULK_PASTE_MAX && records < MAX_DRAIN_RECORDS)`、每轮 `records += 1`、**删除 `else { break }`**（`None` 视为已消费的抬键记录继续 drain 至 `hasInput()` 为假或预算耗尽）；仅 `count == 0` 回落 `readGuardedRawKey()`（`term.cj:701`，未动），`readGuardedRawKey()`（375 行）与 bracketed paste 分支（318 行）均未动

### Added
- `libs/cjterm/src/win_mods.cj`：Win32 控制键状态位掩码常量 + `winCtrlPressed/winAltPressed/winShiftPressed` 判定，作为**平台无关纯函数**（置于 `@When[os == "Windows"]` 之外，Linux 门禁方可覆盖）
- `libs/cjterm/src/win_mods_test.cj`（6 例）；`libs/cjterm/src/term_paste_fallback_test.cj`（用例 `TermPasteFallbackTest.testBulkFallbackKeyUpDoesNotLeakPasteCr`）
- `libs/cjterm/src/term_paste_drain_test.cj`（2 例）：`testSingleFramePasteDrainedInFewReads`（一帧投递 200 字符、每 5 字符插 1 抬键；断言文本完整且 `readKey()` 调用 `calls <= 4`）、`testSingleFramePasteFoldsCrWithKeyUps`（断言 `isPaste == true`、`isEnter == false`、CR 折进粘贴文本）
- **思考(thinking) 历史可回看**（`libs/cjterm/src/thinking_log.cj` 新建 + `libs/cjterm/src/outputview.cj` + `src/tui/app.cj` 接入，版本号沿用 v1.3.26）：原实现把思考存在单个 `String` 里，**新一轮思考开始即清空上一轮**、且超 8192 字符**只留尾部**（开头被丢弃）——历史无从回看、回看也看不到开头。现在改为多轮**保序缓冲**（`ThinkingLog`：逐轮 `text/done/tokens/omitted`，单轮超限做「头 + 省略标记 + 尾」**中间截断**（按 Rune 边界切分，中文不截半），轮数上限淘汰最旧、总量上限兜底但**永不淘汰当前轮**）；`OutputView` 折叠态单轮沿用原文案、多轮显示「（N 轮）」，展开态逐轮 `💭 思考 #n` 标题 + `› ` 内容行，**复用既有 `PageUp`/`Ctrl+U`、`PageDown`/`Ctrl+D` 滚动回看**（未加新键位）；已完成轮次行冻结缓存，每帧只重建进行中一轮。`src/tui/app.cj` 增加 `testThinkingRounds()/testThinkingActive()` 观测点，帮助页 `Ctrl+T` 一行补「展开后可上滚回看多轮历史」
- `libs/cjterm/src/thinking_log_test.cj`（8 例：逐轮累积 / 空增量与无轮 `setTokens` 不造轮 / 单轮中间截断（头尾都在、中段确实省略）/ 上限 1 字边界 / 轮数淘汰且编号单调 / 总量淘汰不淘汰当前轮 / `setCurrent` 同轮覆盖与 `clear` 归零 / token 落在当前轮）
- `src/tests/thinking_history_test.cj`（5 例：单轮文案契约不变 / 多轮折叠显示轮数 / 多轮展开逐轮标题与内容 / `scrollUp` 回看到被滚出窗口的更早轮次 / 轮数变化后冻结缓存整体重建）；`src/tests/tui_app_test.cj` 增 `TuiAppReasoningHistoryTest`（3 例：跨轮累积、同轮增量不另开轮、空增量忽略）
- **思考渲染性能优化（第四十二轮追加，版本号沿用 v1.3.26 不升）**：① 单轮截断**摊薄**——`ThinkingLog.applyRoundCap` 由"每次追加超限即重截"改为留 1/4 上限的 slack，攒够才截回上限（截断是 O(上限)，触发频次降为 1/4，语义不变；新不变量：轮长 ≤ 上限 + 上限/4）；② 折行**去逐 rune 拼接**（`foldThinkingBlock` 改 `StringBuilder` + 行尾一次 `toString()`），并给**活跃轮加 Rune 数组缓存**（`ThinkingBlock.runeArray()`，在追加/改文本与轮结束时失效，省掉每帧 8192 Rune ≈32KB 的重切分配）；③ 新增 **opt-in 渲染性能埋点** `libs/cjterm/src/perf.cj`（`CJH_TRACE_PERF=1` 才开，落 `~/.cjh/cjh_perf.log`，每 60 次渲染或 2s 一行 `renders=/folds=/avgFoldUs=/maxFoldUs=/lastFoldUs=/lastLines=/lastActiveRunes=`；**关闭时零开销**——`beginFold()` 连时钟都不读）；④ `libs/cjterm/src/trace.cj` 把 `defaultPathFor` 泛化为 `defaultPathNamed`、`ensureParentDir/writeLine/stampUs` 提升为包内可见，供埋点复用同一套开关解析与落盘原语（不复制 fopen/fputs）
- `libs/cjllm/src/mock.cj` 新增两个 additive、默认关的旋钮：`CJH_MOCK_REASONING_CHARS=N`（把 mock 思考流垫到 ≥N Rune，用于复现长思考的折行与单轮中间截断路径）、`CJH_MOCK_REASONING_DELAY_MS=ms`（块间延迟，让"进行中"的长轮持续多帧，而非被 5ms 主循环合并成一次渲染）——为"先量再改"提供可复现的长思考输入；纯函数 `reasoningPadChunks` 配 `libs/cjllm/src/mock_test.cj`（4 例：默认不垫 / 垫到目标 / 溢出受控 / 多字节不切碎）
- **思考渲染成本实测**（同上端口径）：展开态长思考单帧折行**平均 4.5ms、典型 5~10ms、峰值 17.3ms**（折叠态 `maxFoldUs=3`），每帧折叠最多 **475 行**而可见内容区约 30 行——**约九成折行在屏幕外**；据此判定「头段冻结 + 尾段增量折行」值得做（待实施），详见 §3.34
- `libs/cjterm/src/perf_test.cj`（4 例：默认关闭零副作用 / 虚拟时钟计数与统计串 / 计数到点落盘 / 间隔到点落盘）；`libs/cjterm/src/thinking_log_test.cj` 增 5 例（slack 摊薄阈值语义 + 小上限 Rune 边界；Rune 缓存追加失效 / 轮结束释放 / 截断失效）

### Tests
- 红→绿：改前 `cd libs/cjterm && cjpm test` = **FAILED: 3**（`testShiftIsNotCtrl`、`testLockKeysAndEnhancedNotCtrl`、ABI 钉桩）；改后 **PASSED: 57, SKIPPED: 0, ERROR: 0, FAILED: 0**（exit 0）。根因 A 用例红阶段原文 `Assert Failed: (k.isEnter == false)  left: true`（FAILED: 1）
- 测试保真度局限：现有 `DribbleMockBackend` 对任何事件都返回 `Some`、`hasInput()` 恒等于可见队列长度，无法表达真机"消费抬键记录却返回 `None`"语义；故用组合包装（`PasteFallbackKeyUpBackend`）把抬键哨兵翻译为 `None`，否则第 679 行在纯 mock 下是死代码、构不出红用例
- 定性结论（详见 `docs/开发文档与踩坑记录.md` §3.29）：粘贴合成记录带**真实 scan 码**（粘贴产生的换行是 `vk=0xD scan=0x1C uChar=0xD`，与手按回车完全同构；只有 CJK 才是 `vk=0/scan=0`），故"用 `scan==0` 区分粘贴换行与真实回车"**不可用**，只能靠上下文/时序判据
- 滴灌修复红→绿（`libs/cjterm/src/term_paste_drain_test.cj` 2 例）：改前 `cd libs/cjterm && cjpm test` = `TOTAL: 59, PASSED: 57, FAILED: 2`（exit 1），失败断言原文 `Assert Failed: (k.isPaste == true)`、`Assert Failed: k.text != expected.toString()`；改后 `TOTAL: 59, PASSED: 59, SKIPPED: 0, ERROR: 0, FAILED: 0`（exit 0）
- 门禁：cjterm 59/59；`./scripts/test.sh` = `TOTAL: 359, FAILED: 0`（exit 0）；`cjpm build` exit 0；`--mock` exit 0（命中 6 条工具调用链）；PTY `56 通过 / 0 失败`（exit 0）
- 思考历史门禁（v1.3.26 复打追加）：`cd libs/cjterm && cjpm test` = **PASSED: 67, FAILED: 0**（59→67，新增 `ThinkingLogTest` 8 例）；`./scripts/test.sh` = **TOTAL: 367, FAILED: 0**（359→367，新增 `thinking_history_test.cj` 5 例 + `TuiAppReasoningHistoryTest` 3 例）；`tui_pty_test.py` 新增场景 15「思考历史：`Ctrl+T` 展开 + `Ctrl+U` 回看思考开头」5 项断言全过——展开后上滚能看到**最早的思考增量**，旧实现（8192 截尾只留尾部 + 新一轮清空上一轮）下结构上不可能；多轮轮次标题（`思考 #n` / `（N 轮）`）由单测锁死（mock 的工具轮之间无 content，多轮推理会合并成同一轮思考，PTY 层不断言轮数）
- 思考渲染性能门禁（第四十二轮追加）：`cd libs/cjterm && cjpm test` = **PASSED: 76, FAILED: 0**（67→76，新增 slack 2 例 + Rune 缓存 3 例 + 埋点 4 例）；`./scripts/test.sh` = **TOTAL: 367, FAILED: 0**（exit 0）；`cjpm build` exit 0；`--mock` exit 0（32 行、命中 `FINAL-DONE`）；`tui_pty_test.py` = **61 通过 / 0 失败**；`cd libs/cjllm && cjpm test` = **38/38**（含新增 4 例垫片用例）

### Changed
- **按键追踪（`KeyTrace`）恢复默认关闭（opt-in）**：真机粘贴投递问题已定性闭环（见下方"实测确认"），诊断无需常驻——现在只有显式真值（`CJH_TRACE_KEYS=1`/`on`/`true`/`yes`/`y`/`enable`，大小写不敏感、容忍引号与空白）才记录；不设变量或设 `0`/`off`/`false`/`no`/`n`/`disable` 均不记录、`describe()` 静默，**正式使用零副作用**。无法识别的值按"不开启"处理（安全默认），但 `describe()` 会回显正确写法——既不误开，也不"设了却不生效"
- **实测确认（v1.3.26 复打包，真机 13:41 那次运行轨迹）**：`TERM bulk` 事件 **422 → 8**，每次进入 bulk 路径时队列积压 `pending=862~891`（此前每次 `readKey()` 只吃 1~3 条），单次 drain 即吃干整帧；83 个 CR 全部作为粘贴内容折进（`GUARD-DROP=0`、`GUARD-MISS=1` 为真实回车）；用户在 TUI 中观察到粘贴**折叠为 `[Paste #N]`**——折叠阈值是**单次 paste 事件** ≥400 码点或 ≥5 行，滴灌实现下结构上不可能触发，折叠本身即"整段一次性到达"的证据

### Build
- `dist/` 产物重建（**版本号沿用 v1.3.26，不升**）：`cjh-windows-x64.exe` 13,626,368 B、`cjh-linux-x64` 16,541,736 B、`cjh-v1.3.26-windows-x64.zip` 4,662,469 B、`cjh-v1.3.26-windows-x64-selfcontained.zip` 7,723,424 B；`SHA256SUMS` 4/4 OK；zip 内 exe 与 `dist/cjh-windows-x64.exe` 同哈希（前 16 位 `b79cade062b46490`）；selfcontained 四枚 DLL 取自 `dist/windows-v1.3.25/`（与已交付包逐字节一致）
- `dist/` 产物重建（第四十一轮追加，思考历史特性进入全部产物，**版本号沿用 v1.3.26 不升**）：`cjh-windows-x64.exe` 13,651,968 B（`scripts/winbuild.sh` 交叉构建）、`cjh-linux-x64` 16,571,744 B、`cjh-v1.3.26-windows-x64.zip` 4,671,601 B、`cjh-v1.3.26-windows-x64-selfcontained.zip` 7,732,764 B；`SHA256SUMS` 4/4 OK（exe 前 16 位 `a12d295ae0a8f365`、linux 前 16 位 `d81e695bed193e06`）；zip 内 exe 与 `dist/cjh-windows-x64.exe` 同哈希；`dist/cjh-linux-x64 --mock` exit 0（32 行、命中 `FINAL-DONE`）；**两个产物各 `grep -c "展开后可上滚回看多轮历史"` = 1**（确认改动真的进了产物，排除"改库后产物陈旧"，见 §3.33）；`ldd` 仅 6 项系统库、`cjpm.toml` 保持静态（winbuild 临时改动已还原）

### Known limitations
- 无（本轮已消化第三十九轮的遗留滴灌项，详见 `docs/开发文档与踩坑记录.md` §3.30）

## [v1.3.25] - 2026-09-12

### Changed
- **按键追踪（`KeyTrace`）改为默认开启、免配置**：诊断设施不该依赖"记得设环境变量"——v1.3.24 让用户按指引采集轨迹时只找到 `cjh.log`/`tui.log`，排查被迫先花一轮证明仪器是否启动。现在**每次运行都记录**，仅显式设置关闭值（`CJH_TRACE_KEYS=0`/`off`/`false`/`no`/`n`/`disable`，大小写不敏感、容忍引号与空白）才关。
  - **每次运行重置**：启动时以 `w` 打开并写头行（版本 + 启动时刻 + 实际落点），之后逐行追加——文件只保留最近一次运行、永不无界增长；头行同时让"文件存在"成为"追踪确实在写"的自证
  - 轨迹含键入键码（RAW 行 `uChar` 为十六进制码点），仅用于终端投递诊断；不需要时用上述关闭值关掉

### Fixed
- **按键追踪"设了变量却找不到文件"的两条成因**：
  - 值解析曾苛求字面量 `1`：cmd 的 `set CJH_TRACE_KEYS="1"` 会把**引号写进值里**，尾随空白同样常见 —— 旧实现直接比较必然不等 → 追踪静默不开启、无任何提示。现统一去首尾空白 + 去成对引号 + 大小写不敏感（`1/on/true/yes/y/enable`）；**无法识别的值按默认开启处理**，并由 `describe()` 回显写法——开关不再可能静默失效
  - 默认落点曾跟随**进程当前目录**（双击 exe 时即 exe 目录），与用户已知的 `cjh.log`（`~/.cjh/logs/`）/`tui.log`（`~/.cjh/`）不是一处，按日志位置翻必然落空。现默认落点改为 `${USERPROFILE|HOME}/.cjh/cjh_keys.log`（同目录）；父目录不存在自动创建；落点不可写时回退当前目录并在文件内留痕
- **TUI 启动面包屑**（`src/entries.cj`）：把实际落点写进 `cjh.log`，用户不必猜文件在哪（显式关闭时静默）

### Tests
- `libs/cjterm/src/trace_test.cj` +10 用例（cjterm **50/50** 全绿）：
  - 默认开启：未设任何环境变量 → 仍在记录，且头行落盘
  - 复现用例：带引号的值（`"1"`）→ 仍开启并落头行
  - 显式关闭：`CJH_TRACE_KEYS=0` → `describe()` 为空、`mark` 不落盘
  - 配置有误可自证：无法识别的值 → 按默认开启且 `describe()` 给出提示
  - 纯函数：`normalizeValue`（引号/空白/单字符/引号不配对边界）、`isTruthy`/`isFalsy`（大小写与多种写法）、`isRecognized`（垃圾值）、`defaultPathFor`（有/无家目录，含 Windows 路径）

### Build
- `dist/` 产物重建为 v1.3.25
- ⚠️ v1.3.24 的分帧粘贴修复仍待 Windows Terminal 真机确认；本版让轨迹采集不再受任何书写方式或落点差异影响

## [v1.3.24] - 2026-09-12

### Fixed
- **Windows Terminal 分帧投递的粘贴换行仍被当成真实 Enter 提交**（v1.3.23 守护窗实测未命中，用户复现）：v1.3.21 的 burst（`BURST_PENDING_MS = 4` / `BURST_ACTIVE_MS = 15`）与 v1.3.23 的守护窗 + 成串密度判据，前提都是"粘贴内容短时间**成串**到达"；WT 实测按**帧**分块投递（每帧 1~3 事件、帧间可达数十毫秒）时，每次聚合只看到 1 个候选字符 → `isPasteBurst` 恒假、密度恒不足、守护窗口永不置位 → 尾部/行间 `\r` 与用户手按 Enter 事件层同构（`KeyEvent(13,"\r")`）→ `InputBox` 立即提交。
- **判据从"时间窗口/积压"升级为"到达速率"**（`libs/cjterm/src/term.cj`）：新增 `notePasteCandidate()` 维护 300ms 滚动到达窗口 `(时刻, 是否换行)`，窗口内**非换行候选 ≥ `PASTE_STREAM_RATE_MIN = 12`** 且**换行数 × `PASTE_STREAM_RATE_NL_DIV = 3` < 字符数** → 认定处于粘贴流，持续刷新 `PASTE_ENTER_GUARD_MS = 200` 守护窗口（沿用 v1.3.23 的 `readGuardedRawKey()` 吞键）。不依赖任何单次间隙/瞬时积压。
  - 排除误判：人类打字 ≤10 字符/秒达不到 12/300ms；输入法逐字提交是"字+回车"交替（换行占比 ≈1:1，被换行占比条件排除）；held-key 连发（同字符 <10/300ms）同样达不到。
  - 影响面：仅裸流后端（Windows 控制台）；POSIX 走 bracketed paste 解析（`\r` 不会单独成键），行为不变。

### Added
- **`Clock` 时间源抽象**（`libs/cjterm/src/clock.cj`）：`Term` 新增 `init(injected: TerminalBackend, clock: Clock)` 注入点，粘贴守护窗口与到达速率窗口统一走 `this.clock.now()` —— 时间窗口逻辑可用虚拟时钟确定性验证，不再依赖真实 `sleep` 与机器速度（v1.3.21/23 的"测试全绿但实测复现"结构性成因之一）。
- **`KeyTrace` 按键轨迹诊断**（`libs/cjterm/src/trace.cj`）：`CJH_TRACE_KEYS=1` 时把每个 `INPUT_RECORD` 的 `down/vk/scan/uChar/ctrl` 与 Term 层决策（`pending/path/GUARD-DROP/GUARD-MISS/rate-armed`）逐行追加到 `cjh_keys.log`（`CJH_TRACE_FILE` 可覆盖输出路径），用于只在真机复现的终端投递问题定性；关闭时仅一次 Bool 判断，零开销。

### Tests
- `libs/cjterm/src/term_paste_rate_test.cj` +4 用例（cjterm 39 全绿）：新增 `FakeClock` + `DribbleMockBackend`（按帧投递 mock，帧间由测试 `frame(ms)` 推进、与 Term 共享虚拟时钟）——
  - 分帧粘贴（每帧 1 字符、帧间 16ms）尾部换行必须被吞（`None`），不得提交
  - 分帧粘贴正文含空行：行间换行同样被吞
  - 反例锁：人类打字节奏（400ms/字符）后回车照常提交
  - 反例锁：高频"字+回车"风暴（10ms/事件）回车照常提交（防输入法回归）
- `libs/cjterm/src/trace_test.cj` +3 用例：hex 字段格式化（0xD/0x1C/0xFFFF）/ 开启时逐行追加（含序号）/ 关闭时绝不落盘
- 敏感性验证：临时把 `PASTE_STREAM_RATE_MIN` 置 9999（等价关闭速率判据）→ 2 个复现用例转红；还原后全绿

### Build
- `dist/cjh-v1.3.24-windows-x64.zip`（单 exe）+ `dist/cjh-v1.3.24-windows-x64-selfcontained.zip`（exe + DLL）+ `dist/windows-v1.3.24/` + `SHA256SUMS`；Linux `dist/cjh-linux-x64`
- ⚠️ 真机复测状态：Windows Terminal 实测确认中；若仍复现，用 `CJH_TRACE_KEYS=1` 采集 `cjh_keys.log` 轨迹（含投递节奏与 `scan` 码）再定性

## [v1.3.23] - 2026-09-12

### Fixed
- **Windows 分块投递的粘贴换行仍被当成真实 Enter 提交**（用户实测复现，v1.3.21 burst 修复的残余场景）：conhost/Windows Terminal 把一次粘贴拆成多"波"写入输入缓冲，**波间间隙实测超出 burst 的 PENDING 4ms / ACTIVE 15ms 窗口**——剪贴板末尾换行一旦单独成一波，该波只含 1 个候选字符，`isPasteBurst` 的四条件（≥2 字符 + 含换行 + 含非空白 + 行长平均）必然不成立，旧实现原样返回裸 Enter → `InputBox` 立即提交（用户并未按回车）。该键与"用户手按 Enter"在事件层完全同构（conhost `VK_RETURN` `uChar=0x0D`），单键分类无解。
- **判据从"单键"升级为"上下文"**（`libs/cjterm/src/term.cj`）：新增**粘贴流守护窗口** `PASTE_ENTER_GUARD_MS = 200` —— 处于粘贴流时，紧随其后的裸 Enter 判为终端为粘贴补发的换行，直接吞掉并同帧继续读键，绝不作为提交键返回。
  - **置位条件 ①**：任一路径发出 `isPaste` 事件（`readRawStreamPaste` bulk 合并的两处 return / `tryAggregateBurst` 签名命中——bulk 路径最终 return 分支曾漏置位，测试当场抓出）。
  - **置位条件 ②**：成串输入密度达标（一次聚合内 ≥`PASTE_STREAM_MIN_CHARS = 8` 个非换行候选字符）——覆盖"波界恰好落在换行前、前半段无换行"的分块场景。人类打字/输入法提交不可能在 4/15ms 窗口内凑齐 8 字符，故该密度只对机器成串投递成立。
  - 窗口取 200ms：人手从 Ctrl+V 移到 Enter 通常 ≥300ms，故不长期吞真实 Enter；即便极端手速命中，最坏结果是需要再按一次 Enter（不丢内容、不误发）。
  - 仅作用于裸流后端（Windows 控制台）；POSIX 走 bracketed paste 解析（`\r` 不会单独成键），行为不变。

### Tests
- `libs/cjterm/src/term_paste_burst_test.cj` +5 用例（32 全绿）：新增**分块投递 mock** `ChunkedMockBackend`（虚拟时钟模拟 conhost 分波投递 + 波间延迟，修掉了旧 `MockBackend` "整块一次性可见"导致**测不出分块场景**的保真度缺口）——
  - 用户实测文本短版（burst 路径）+ 尾部补发 Enter 不得提交
  - 用户实测长文本（≥48 事件，bulk 路径）+ 尾部补发 Enter 不得提交
  - 波界恰落在换行前（无换行前半段 + 换行单独成波）不得提交
  - 反例锁：手敲 3 字符后 Enter 照常提交（不误吞）
  - 反例锁：守护窗口过期（真实 sleep 300ms）后 Enter 照常提交
- 修复前 3 个新用例红（复现确认）→ 修复后全绿；门禁：`./scripts/test.sh` 359 + cjterm 32 全绿 + `cjpm build` + `--mock` + PTY 56/56

### Build
- 发布 v1.3.23 双平台产物（同 v1.3.22 布局）：`dist/cjh-linux-x64`（静态，`ldd` 仅 6 系统库）+ `dist/cjh-v1.3.23-windows-x64.zip`（单 exe）+ `dist/cjh-v1.3.23-windows-x64-selfcontained.zip`（exe + runtime/openssl DLL）+ `dist/windows-v1.3.23/`；exe 导入表 7 DLL（stdx 静态链接，无 libstdx DLL），`dist/SHA256SUMS` 三产物校验全 OK

## [v1.3.22] - 2026-09-11

### Changed
- **atomcode 式 steer：忙时 Enter 只入队、不打断当前回合**（旧"强制插入发送"行为回归——commit `2cae3f1` 引入的忙时打断副作用大：当前 LLM 请求被 abort、半截响应丢弃）。新交互语义：
  - 忙时 **Enter** = 只入队（状态行"排队 N 条待发送"，不触发中断回调），Agent 每轮 LLM 请求前拉取队列注入 user 消息（本回合内处理，不产生新 turn）
  - 忙时 **Esc** = 中断当前回合并立即发送（保留队列，run 结束后作为新 turn 自动发送）
  - 忙时 **Ctrl+C** = 两级中断不变（第一次请求中断，第二次强制退出）
- **Agent 轮边界排队输入注入**（`src/agent/loop.cj`）：新增 `onRequestPendingInput: () -> Option<String>` 回调（默认 None=无排队），runLoop 每轮 LLM 请求前（`checkPendingCompact()` 之后，防新指令被 compact 摘要吞掉）while-let 排空队列注入 user 消息 + `[steer] 收到排队输入: …` 标记；轮顶 interrupt 检查在前 = 中断优先于注入（Esc 后 drain 跳过，剩余队列留给 run 后新 turn）。`entries.cj` 接线 `agent.onRequestPendingInput = { => tui.dequeueInput() }`。
- 帮助页快捷键更新：Esc 行补"忙时中断并立即发送排队消息"。

### Tests
- +7 单测：`src/agent/pending_input_test.cj`（drain 4 用例：轮顶注入位置/多条 FIFO 排空/工具完成后边界注入/中断跳过 drain）+ `tui_app_test.cj`（忙时 Enter 不打断回归锁/忙时 Esc 中断且队列保留/空闲 Esc 不误触发中断）
- PTY 场景10 改 steer 断言（入队提示 + "收到排队输入"标记 + 无"已中断" + FINAL-DONE 恰好一次）；新增场景11（Esc 中断 → 排队消息作新 turn 发送），原 11/12/13 顺延为 12/13/14
- 门禁：359 单测全绿 + `cjpm build` + `--mock` + PTY 56/56

### Build
- 发布 v1.3.22 双平台产物：`dist/cjh-linux-x64`（静态）+ `dist/cjh-v1.3.22-windows-x64.zip`（单 exe，4.6MB）+ `dist/cjh-v1.3.22-windows-x64-selfcontained.zip`（exe + `libcangjie-runtime.dll`/`libboundscheck.dll`/`libssl-3-x64.dll`/`libcrypto-3-x64.dll`，解压即用）；`SHA256SUMS` 重打校验。Windows exe 导入表 7 DLL（stdx 静态进 exe），与 v1.3.21 一致

## [v1.3.21] - 2026-09-11

### Fixed
- **Windows 粘贴带换行长文本直接触发提交修复**：根因 = 裸流合并路径遇第一个 `\r`（isEnter）停合并并丢弃 + 短粘贴（<48 事件）无聚合全程单键路径——多行粘贴的换行与用户 Enter 在 conhost 是同一事件（VK_RETURN `uChar=0x0D` → `KeyEvent(13,"\r")`），残留缓冲里的 `\r` 被主循环当真实 Enter 消费。修复对齐 atomcode `input/reader.rs` burst 检测器：长粘贴合并循环吸收裸 Enter 为内容换行 + burst 两级窗口聚合（PENDING 4ms 单键探测 + ACTIVE 15ms 桥接 conhost/WT 分块间隙）+ 粘贴签名四条件（防拼音 IME 逐字提交风暴误判）+ 重放队（非粘贴 burst 按序还回）+ `Term.init(injected:)` 测试注入点。

## [v1.3.20] - 2026-09-10

### Changed
- **输入框长粘贴软换行显示 + [Paste #N] 折叠恢复**：粘贴保留真实换行（CRLF→LF 归一化）并在光标处插入（保留已有前缀）；≥5 行（有效内容行）**或** ≥400 码点折叠为 `[Paste #N]` 原子 marker（多行 `+X lines`/单行 `X chars`，对齐 atomcode `PASTE_FOLD_LINES=5`/`PASTE_FOLD_CHARS=400`；原文存 pasteStore，Enter 展开原文提交、退格整体删、支持前缀+marker 混合展开）；未达阈值原文按显示宽度自动软换行（首行预算 `cols-提示符宽`、续行 `cols-2` 缩进、CJK=2 列），显示区最多 5 行、视口跟随光标；`TuiApp` 输入区改动态高度（`displayHeight()`）。修复粘贴光标错位（`wrappedLines` 截断 5 行后视口滚动读到过期首行段，改为返回全部行段按绝对行号取段）。

## [v1.3.19] - 2026-09-10

### Fixed
- **TUI 粘贴不折叠**：旧阈值按字节计 1000（中文 1 字 3 字节 ≈333 汉字才触发），改码点 200；折叠由整段替换 `text_`（静默丢前缀）改 `insertAtCursor` 追加。
- **Windows 长工作路径状态栏折行**：`StatusBar.render` 从不截断，超行宽终端自动折行挤乱布局。新增 `truncateContent`（ANSI 感知 + CJK=2 列 + 尾部 `…`），超 `width-5` 预算截断。
- **裸流粘贴合并（Windows）**：Windows 控制台不支持 bracketed paste，粘贴以离散 KEY_EVENT 涌入逐键处理卡顿。`TerminalBackend` 加 `supportsBracketedPaste()`（POSIX=true 走自身解析/Windows=false 走 Term 层合并）+ `readPendingBytes()`（POSIX=FIONREAD/Windows=待读事件数），`Term.readKey` 积压超阈值时连续吞读可打印字符合并为单个 `isPaste` 事件（`hasInput` 非阻塞守卫防冻结）。

## [v1.3.18] - 2026-09-09

### Fixed
- **InputBox 中文光标偏移（Windows）**：`render()` 用 rune 计数算光标位置，CJK 占 2 列致显示偏左（输入正确）。改用 `TuiCanvas.displayWidth()` 算显示列数。
- 附带修复 `InputBoxHistoryTest` 编译错误——仓颉 `@Test` 宏不支持 `for(i in 0..N)` 循环，改 `while`（踩坑 §3.22）。

## [v1.3.17] - 2026-09-08

### Fixed
- **Windows bash 工具 /bin/bash 不存在：Shell 降级 + 平台感知缺失**：`BashSession.ensureStarted()` 硬编码 `launch("/bin/bash", ...)`，Windows 上 `/bin/bash` 不存在导致 `ProcessException: Created process failed`；`BashTool` timeout 路径同理硬编码 `bash -c`。新增 `ShellProvider`（`term_util.cj`）平台感知 shell 解析器——Windows 通过 `OS=Windows_NT`/`windir` 环境变量检测，候选 Git Bash 三路径（系统级 ×2 + 用户级 portable）→ Unix 默认 `/bin/bash`；`CJH_SHELL` 环境变量可强制覆盖。`BashSession` 改用 `ShellProvider.shellPath`，`execute()` 命令模板按 `isBash` 分支（bash 保持 `{ cmd; }` 语法，PowerShell 用 `$LASTEXITCODE`）；`BashTool` timeout 路径按 `isBash` 分支（bash `timeout --kill-after=2s`，PowerShell `cmd.exe /c timeout`）。cjterm 包无法 import `std.fs`（构建范围限制），改为 launch 失败时报错提示。

### Tests
- Windows 交叉编译通过（winbuild.sh，PE32+ x86-64 Windows 控制台程序）

## [v1.3.16] - 2026-09-08

### Fixed
- **Windows TUI 框线混排根治**（v1.3.7 起遗留）：`isUtf8()` 旧判据仅 `GetConsoleOutputCP()==65001`，而 Windows Terminal 内部恒按 UTF-8 渲染、根本不读控制台代码页（中文系统 CP 仍 936）→ 误判 false → logo/标题栏/状态栏降级 ASCII，但 InputBox/StatusBar/TabBar/TasksPanel/markdown 表格边框硬编码 UTF-8 → 同屏混排（`╭─╮` 与 `+--` 并存）。修复三件套：
  - **判据补全**：新增 `isModernTerminalEnv()` 纯函数（`WT_SESSION`/`WT_PROFILE_ID`/`ConEmuANSI`/`ConEmuTask`/`CJH_FORCE_UTF8`），`isUtf8()` 改为「代码页 65001 ∪ 现代终端环境」双判据
  - **主动切代码页**：`WindowsTerminalBackend.enableRaw()` VT 开启成功后 `SetConsoleOutputCP(65001)`（能开 VT 的终端必支持 UTF-8，不依赖用户手动 `chcp`），`disableRaw()` 恢复原值——退出后用户控制台会话不受影响
  - **组件降级统一**：新增 `BoxChars` 统一边框字符集（圆角+直角+T 型），InputBox（`╰─ ❯`→`+-- >`、搜索图标 `🔍`→`?`）/StatusBar（`┌─`→`+--`）/TabBar（`│`→`|`）/TasksPanel（`╭╮╰╯`+`✓▶☐`→ASCII）/markdown 表格（`┌┬┐├┼┤└┴┘│`→`+`/`-`/`|`）/`titleBarFull` 全部按 utf8 标志选择；`TuiApp.run()` 在 enableRaw 后统一重设 8 个组件的 utf8 标志（消除 conhost 下「构造早于切代码页」的陈旧值混排）；Spinner/Box/ConfirmDialog/WelcomeView/FormDialog 补 `setUtf8` 接线
  - 新增 `TuiApp.isUtf8()` 透传 + `CJH_FORCE_UTF8` 环境变量（用户侧强制开关/排障手段）

### Tests
- +17 用例（`libs/cjterm/utf8_fallback_test.cj`：BoxChars 双形态、`isModernTerminalEnv` 5 场景、5 组件 UTF-8/ASCII 降级渲染断言——cjterm 首个测试文件）+ +2 用例（`tui_test.cj`：markdown 表格边框双形态）
- 门禁：根包 337 全绿 + cjterm 17 全绿 + `cjpm build` + `--mock` + TUI PTY 15 场景 49 断言全过 + **Windows 交叉编译通过**（winbuild.sh；首次踩坑：POSIX `setenv` FFI 无 `@When[os != "Windows"]` 守卫致 exe 链接失败）

## [v1.3.15] - 2026-09-06

### Fixed
- **回合统计 `0% cached` 统计缺口**：`StreamAccumulator` 只解析 DeepSeek 顶层 `prompt_cache_hit_tokens` 与 Anthropic `cache_read_input_tokens`，未解析 OpenAI 标准 / 智谱 GLM 等 OpenAI 兼容接口的**嵌套字段** `usage.prompt_tokens_details.cached_tokens`——跑 GLM/OpenAI 兼容 provider 时缓存命中恒为 0，状态条永远显示 `0% cached`（实际缓存可能已命中）。现按优先级解析：顶层两字段优先，嵌套字段兜底（仅当缓存值仍为 0 时读取），`prompt_tokens_details` 非对象时容错不抛异常。

### Tests
- +3 用例（`libs/cjllm/llm_test.cj`）：嵌套 `cached_tokens` 解析（GLM 真实形态 5300/12/4988）、命中为 0 与异常形态容错、顶层字段优先级
- 门禁：cjllm 34/34 + 根包 335/335 全绿 + build + --mock

## [v1.3.14] - 2026-09-06

### Added
- **V3 信任链 Step 3：信任管理 CLI**（`~/.cjh/trusted-publishers` + `cjh trust/untrust/trust-list`）：
  - 信任列表文件 `~/.cjh/trusted-publishers`（每行一个 publisher ID 或 SM2 公钥 hex，`#` 注释）
  - **空列表 = 开放模式**（默认，向后兼容）；**非空 = 严格模式**：签名插件 publisher/pubkey 必须命中列表，不匹配拒绝加载并提示 `cjh trust <publisher>`；无签名插件严格模式下同样拒绝
  - 信任列表随 `loadPlugins` 注入 `PluginManager`，与 Step 1 校验和 / Step 2 SM2 验签串联成完整信任链
- **第三方风格插件示例**（`example/plugins/`）：git-status 工具插件 + tool-result-banner 钩子插件，附加载/执行/钩子触发的单测（`example_plugins_test.cj`），锁住 plugin.json 加载契约

### Docs
- `docs/插件签名与贡献指南.md`：Step 2/Step 3 状态更新为已实现，补信任列表语义说明与信任链完整流程
- README（中英）：价值主张正面化 + 按受众价值总结表（源码注释完备、可读可学习）

### Tests
- +7 信任用例（`core_funcs_test.cj`：解析/增删/匹配/端到端强制加载——真实 SM2 签名插件在开放/严格×匹配/不匹配下行为）
- +3 插件示例用例（`example_plugins_test.cj`）
- 门禁 335 单测全绿 + `--mock` 端到端通过 + 信任 CLI 三命令实测

## [v1.3.13] - 2026-09-06

### Added
- **P2 OutputView 增量行缓存（优化提速方案 G4）**：render 每帧对全量缓冲 `split("\n",-1)`（O(总量)，长会话卡主循环）改 `lineCache` 增量维护——`append`/`appendDelta`/`ensureNewline` 走 O(本帧文本) 增量，`endStream` 全量重建；渲染输出逐位不变
- **P2b TUI 视觉层次美化**：状态栏边框 `+--` → Unicode `┌┐─` 实线；状态栏 bg234 / 用户回显 bg237 / 工具调用行 bg236 / 思考块 bg233 整行背景卡片（`padBg` 统一补 `cols-1`）；行内代码芯片（fg250+bg236）
- **`NO_COLOR` 支持**：设置后 TUI 全部颜色/样式转义返回空串（无障碍/管道场景）
- **TUI 主题扩至 10 套**：新增 dracula / nord / gruvbox / tokyo-night（v1.3.0 批次加入），`/theme` 实时切换
- 双平台发布包：`dist/linux/cjh-v1.3.13-linux-x64` + `dist/cjh-v1.3.13-windows-x64.zip` + SHA256SUMS

### Fixed
- **TUI 边框恒灰根治**：`Theme.apply()` 早已写回 `Ansi.THEME_BORDER = p.border`，但主题表无一处赋值 `.border` → 10 主题全部静默回退默认 244。修复：每个主题显式设 `.border`（同色系醒目色，如 starfrost 73 / dracula 177 / gruvbox 208），`/theme` 切换边框即时变色
- 整行背景卡片内 `Ansi.reset()` 断裂问题（`Logo.badge` 嵌入点改 `fg()` 重设）

### Changed
- 性能：流式长会话渲染 CPU 成本从 O(总量) 降至 O(本帧新增文本)

### Tests
- +12 用例（`outputview_linecache_test.cj`，行缓存与 `content().split` 逐位等价，含首/尾空串边界）；门禁 325 单测 + PTY 15 场景 49 断言全绿

## [v1.3.12] - 2026-09-04

### Fixed
- **粘贴中文乱码根治**：复制中文粘贴进 TUI 输入框变 `å¥½` 类 Latin-1 乱码。根因 = `readBracketedPaste` 逐字节 `Rune(Int32(byte))` 拼接（与 bash 输出乱码同款，bracketed paste 独立路径漏网）。修复：字节累积到 `ArrayList<Byte>` + 字节层结束标记匹配 + 整段 `safeFromUtf8` 解码（cjterm 新增 cjutil 依赖）

### Tests
- +8 单测（`TermPasteDecodeTest`）+ PTY 场景13（真实粘贴中文/emoji 进输入框）；290 单测全绿

## [v1.3.11] - 2026-09-04

### Fixed
- **长会话 TUI 主协程停摆 + 泄漏 bash/僵尸根治**：51 轮 43 分钟重 bash 会话后 TUI 停摆（按键无响应、画面冻结、终端停留 raw）。根因两条叠加：① 9 处裸 `Mutex.lock()` 未 `try/finally` 守护，持锁临界区抛异常即锁泄漏 → 主循环与流式回调双双 park → 仓颉"无可运行协程"stop 路径；② 退出路径不清理子进程 + `killSession` 只 terminate 不 wait → 僵尸 + 泄漏会话 bash
- 修复：全部裸 `lock()` 加 `try/finally` 守锁 + `run()` 每帧 try/catch 兜底 + `finally→restoreTerminal`；`killSession` 加 `wait(5s)` 回收；退出清理（close bash / disconnect MCP / `Log.shutdown`）；mock 加 `CJH_MOCK_BASH` 门控驱动真实会话

### Tests
- +3 回归用例 + 退出路径 PTY（无残留子进程、终端 raw=False）；282 单测全绿

## [v1.3.10] - 2026-09-03

### Fixed
- **TUI 假死/无法输入根治**：画面冻结无法输入但进程存活 CPU 100%。根因 = `cjlog.LogSink` 异步日志的空闲节流 `sleepMs` 写成纯整数忙等（`while (i < ms*1000)` 自增不耗时），sink 协程在仓颉主 worker 上满速自旋，饿死 TUI 渲染/输入主循环。修复：改真实 `sleep(Duration.millisecond * ms)`

### Tests
- +1 回归用例（耗时断言先红后绿，78µs 空转→真实 ~80ms）；280 单测全绿

## [v1.3.9] - 2026-09-03

### Fixed
- **工具输出中文乱码根治**：bash 会话 stdout 显示 `éè¯»...`（中文 UTF-8 字节被逐字节当 Latin-1 码点）。根因两处同类 bug：① `bash_session.readUntilMarker` 逐字节 `String(Rune(byte))` 拼 stdout；② `web_search.urlDecode` 的 `%XX` 逐字节转字符。修复：整段/字符边界 `safeFromUtf8` 解码（bash 路径维护跨块 pending 字节）

### Tests
- +4 回归用例（bash 中文跨 4096 读取边界先红后绿 + urlDecode 3 组）；279 单测全绿

## [v1.3.8] - 2026-09-03

### Fixed
- **"连续几轮会话总被打断"根治**：空闲看门狗误杀推理模型"前思考期"——用户反馈几乎没法用，连续对话被"模型 Ns 无响应"反复中断。curl 直连铁证：模型没停滞（300s 发 12269 帧全是 reasoning）。根因全在客户端：① `agentLastActivity` 跨 run 不重置（上轮旧帧污染新轮判定）② 空闲预算默认 60s 过激进（doc 写 180s）③ token 估算跨轮残留（0.0K 显示）。修复：run 启动 + onThinking 每轮重置锚点、默认 60→180s、`resetAgentTokens` 每轮清零

### Tests
- +3 回归用例 + 真实模型 PTY 连续 3 轮全通过（看门狗/强制插入 0 条）；275 单测全绿

## [v1.3.7] - 2026-09-02

### Fixed
- **双平台发布包修复**：打包时发现 HEAD 的 cjpm.toml 静态链接配置早被连带清空（README 声称默认静态，实际产动态二进制，v1.3.5~v1.3.7 连续 3 版无人察觉）；winbuild.sh 的 stdx 路径指向 dynamic/ 致 Windows exe 动态挂 12 个 libstdx DLL。修复：恢复 `--static --static-std --static-libs` + static/stdx 路径

### Changed
- **预算竞速下沉传输层**：`runWithBudget` 从 openai.cj 调用点下沉进 `HttpStreamClient.connect()/request()` 内部——anthropic/ollama/**未来任何复用传输层的新协议零改动自动获得保护**（connect 预算=idleTimeout 且重试一次、request 预算=writeTimeout 30s）

### Tests
- +1 黑洞地址回归用例（TEST-NET 实测裸 connect 8s+ 挂起 → 预算 1s 时 ~2s 抛 BudgetTimeoutException）；272 单测全绿

## [v1.3.6] - 2026-09-02

### Fixed
- **首个 LLM 请求 442s 卡死 + 8 次中断全部失效根治**：根因 = 仓颉裸 `TcpSocket.connect`（DNS/TCP/TLS）无超时参数 × `HttpStreamClient.abort()` 只 close 已建的 socket、connect 挂死期间 socket==None 空转。修复：新增 `cjutil.runWithBudget` 预算竞速原语（spawn + Future.get 轮询 + cancelChecker + 预算），openai.cj 四处窗口（connect×2 / request×2）全部包上

### Tests
- +5 cjutil 用例；272 单测全绿

## [v1.3.5] - 2026-09-02（无 tag）

### Fixed
- **TUI 僵尸忙态根治**（"Streaming… 永不结束 + 排队永不发送"事故）：根因 = 仓颉 `String[0..N]` 字节切片校验 UTF-8 边界 × spawn 未捕获异常静默杀任务线程——`summarizeForMemory()` 的 `task[0..60]` 在中文摘要上必炸，且调用点在 spawn 收尾块 try 之外 → `setAgentRunning(false)` 永不执行。修复：切片改 `truncateUtf8` + 收尾块独立 try/catch 兜底。**技术债"偶发 UTF-8 异常"正式闭环**

### Tests
- +3 回归测试（事故真实数据）；269 单测全绿

## [v1.3.4] - 2026-09-01

### Fixed
- **Streaming 卡死根治**：空闲预算 180→60s + timedOut 内容保留不重试（代理 keep-alive 不发完成标记时的"卡→重试→又卡"死循环）；事件级空闲预算（内容不再增长 + 时间流逝即结束回合）
- **粘贴自动发送修复**：启用 bracketed paste（`ESC[?2004h`）+ `readBracketedPaste` 连续空闲判定（原 1.5s 总超时漏闭合标记）
- 连按方向键残留字母（AAAA/BBBB）：CSI 序列 next 已是终结字母仍多读吞序列
- Windows 方向键识别加固（vkToKeyEvent 改 if-else——交叉编译 match 常量比较异常）
- markdown 表格底边框后另起一行

### Added
- 忙时 Enter 强制插入发送（打断当前回合 + 排队，对齐 omp followup）
- 帮助页补全（/provider /skills /compact /tree /fork /task /theme + 输入技巧 + 快捷键）且超屏可滚动
- 看门狗回归测试（keep-alive 空帧停滞场景）

### Tests
- 269 单测 + 46 PTY 全绿

## [v1.3.3] - 2026-08-31

### Fixed
- **流式传输根治**：finish_reason / 短读轮询 / 响应头轮询全阶段可中断（此前只包了部分阶段，中断在轮询窗口全失效）；大 chunk 越界修复
- markdown 渲染对齐 omp：ATX 标题主题色 / 表格完整边框 / python 内置函数高亮；思考块配色对齐 omp

### Added
- 轮次软顶（默认 100 + 收尾指令）
- 两级 Ctrl+C 兜底（任务中打断/强退，空闲一次退出）

### Tests
- 261 单测 + 41 PTY 全绿

## [v1.3.2] - 2026-08-29

### Added
- **bash 超时 + Ctrl+C 中断当前轮** + 持久 bash 会话（`BashSession` 跨轮复用）
- **跨会话项目记忆**（AGENTS.md 注入 + 会话存档）
- **摘要快模型路由**（compaction 走快模型，实测主模型摘要 10-100s → 快模型数秒）
- **429 备用 key 轮换**（`fallbackKeys` 自动切换）
- compaction 保留工具结果；read_file SQLite 支持；提示词优化

### Changed
- **静态链接单文件发布**：cjpm.toml 默认 `--static --static-std --static-libs`，Linux 产物单文件零依赖（含仓颉运行时+stdx）

### Tests
- 228 单测 + 36 PTY 全绿

## [v1.3.1] - 2026-08-29

### Fixed
- **LLM 效率三连修复**：① compaction 检查从 run() 开头移入每轮循环（原实现单次任务几十轮内从不复查）② 触发信号用真实 `usage.promptTokens`（字符估算实测 7x 低估）③ `compactKeep` 12→6（否则压缩删不掉足够消息）——prompt 峰值 42.9K→9.4K
- **10 个潜伏 bug 修复**：edit 替换毁文件（Byte 当十进制输出）、hashline FNV-1a 溢出、grep/glob 目录搜索不递归、append_file 静默创建、capability 资源检查缺口、会话 ID 毫秒碰撞、tool 消息丢 name、glob/list_dir 静态状态竞态等

### Added
- **单测纳入 CI 门禁**（AGENTS.md 项目指令：`cjpm test` 全绿为唯一交付凭证）
- 每轮过程日志（cjlog 独立异步日志库，双文件落盘）
- build.cj 产物改名 cjh（cjpm 固定输出 main，post-build 复制）

### Tests
- 单测扩至 182 全绿

## [v1.3.0] - 2026-08-28（无 tag）

### Added
- **Web 支持**：内置 HTTP Server + WebSocket 流式对话（`ChatRequest`→`tool_start`→`tool_result`→流式 `delta`→`done`）+ REST API（sessions/models/tasks/health）+ 前端 SPA（原生 JS + marked.js + DOMPurify + highlight.js）+ auth_token 鉴权中间件 + 启动安全审计日志
- **插件信任链**：SHA256 校验和（Step 1）+ SM2 国密签名验证（Step 2，仓颉 `stdx.crypto` 原生）+ `require_signature` 配置
- V2e IM 网关 Channel 抽象（Web 渠道重构）
- **4 套经典主题**：dracula / nord / gruvbox / tokyo-night（TUI 主题 6→10）
- Web 前端 skills/mcp 侧边栏 + settings 配置页 + 流式 Markdown 渲染优化

### Tests
- Web 协议端到端验证（python WS 客户端实测 28 帧流式）

## [v1.2.3] - 2026-08-24

### Added
- **OMP 风格写入架构**：write_file 整段写入 + append_file 续写 + hashline 行锚点编辑三件套，英文 prompt 引导工具选择
- **cjutil 底层包抽离**（通用工具独立：UTF-8 安全解码 / 字节安全截断）

### Fixed
- JSON 截断容错（repairTruncatedJson）+ write_file 工具描述改进
- UTF-8 安全解码防 TUI 崩（非法字节容错 U+FFFD）

## [v1.2.2] - 2026-08-24（无 tag）

### Added
- **回合总结条**：每轮结束 `✓ N rounds · M tools · Xs · Y tokens · Z% cached`（`ModelResponse.usage` 新增 `TokenUsage`，三协议 usage 解析）
- **/compact + /tree + /fork**：手动压缩 + 树形会话列示/分支
- **星霜青主题系统** + `/theme` 交互式选择器（方向键选择）

### Fixed
- 回复左右留白 + 空行分隔；状态栏边框输入框可见性

## [v1.2.1] - 2026-08-24

### Added
- 星霜青主题（品牌色 73）落地 + `/theme` 切换命令
- 功能清单文档（cjh功能清单.md）

## [v1.2.0] - 2026-08-23

### Added
- **V2d 并发执行引擎**：DAG 依赖分析（资源访问 `(path, isWrite)` 提取）+ 拓扑分组调度（同组 spawn 并发，组间串行）+ 性能基线三维统计（parallelBatches/parallelSavedMs/maxParallelism）
- **工具效率 P0-P2**：hashline 重设计（行号锚点 `@@N` + 内容验证编辑，借鉴 OMP）
- **V2c 记忆分层**：Compaction 摘要压缩 + AGENTS.md 项目指令加载
- **V2b 插件系统**：Skills 即文件（frontmatter + 声明式工具）+ plugin.json shell 工具插件
- **树形会话 + `--mode json`**：saveFork/parentOf/listTree 树形分支 + 无头 JSON 模式
- **V3b Ollama 本地模型**：复用 OpenAI SSE 协议，本地 HTTP 无 TLS
- Tasks 面板（Agent 任务列表 TUI 实时展示）

### Tests
- 单测扩至 152 全绿（read 边界/grep/glob/hashline/agent DAG+截断端到端/session/skills/utf8 等）

## [v1.1.0] - 2026-08-23

### Added
- 版本徽章 + 标题重命名（"Agent made by Cangjie"）
- TUI 组件补齐：Spinner / ConfirmDialog / MultiLineEditor / TabBar / Box
- compaction 初版 + AGENTS.md 加载 + provider 配置对话框

### Fixed
- 终端尺寸读取（C helper 绕过 FFI ioctl 问题 + stderr/stdin 兜底）
- TUI 审批结束后按键卡死（pendingApproval 残留吞按键）
- truncate CSI 序列处理

## [v1.0.0] - 2026-08-21（无 tag，首个提交）

### Added
- **P0 MVP**：Agent 核心（消息状态机 + 工具调用协议 + 迭代）
- **5 个内置工具**：bash / read_file / write_file / grep / list_dir
- 全屏 TUI（差分渲染 + ANSI + termios 原始模式，纯 libc FFI 自实现）
- OpenAI / Anthropic 双协议 SSE 流式 + 流式累加器
- 配置系统 + 会话持久化（首跑自动生成 auth.json/settings.json 模板）
- cjterm / cjllm / cjcfg 独立库拆分
- 静态编译 + DT_RPATH 内嵌（`./main` 无需 LD_LIBRARY_PATH）
- 非 UTF-8 终端 UI 自动降级 ASCII
