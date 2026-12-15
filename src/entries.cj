package cjh

/**
 * 入口编排：各运行模式（Web/CLI/JSON/TUI）的装配与主循环
 *
 * 从 main.cj 抽出。main.cj 只保留 main() 入口分发与共享状态类。
 * 每个入口函数职责单一：构造 ToolRegistry → 加载配置 → 建 Provider/Agent
 * → 绑定事件回调 → 进入模式主循环。
 */

import std.collection.*
import cjlog.*
import std.env.*
import std.fs.*
import std.convert.Parsable
import std.time.*
import std.sync.*
import stdx.encoding.json.*
import cjllm.*
import cjh.agent.*
import cjh.tools.*
import cjllm.*
import cjh.tui.*
import cjh.web.*
import cjh.gateway.*
import cjterm.*
import cjcfg.*
import cjutil.*

/**
 * 恢复会话时的工作区偏差提示（纯函数，便于单测）。
 *
 * 会话历史绑定保存时的 cwd，但进程当前 cwd 可能不同。cjh 不自动 chdir：
 * 自动切换会让相对路径、权限边界和用户预期全部漂移（实测恢复后 write_file
 * 落到错误项目）。这里只提示，由用户决定是否在原工作区重跑。
 */
func resumeCwdWarning(recorded: String, current: String): String {
    if (recorded.size == 0 || current.size == 0 || recorded == current) {
        return ""
    }
    return "[cjh] 会话记录的工作区: ${recorded}\n" +
        "[cjh] 当前工作区: ${current}\n" +
        "[cjh] 继续使用当前工作区；如需在原工作区恢复: cd \"${recorded}\" 后重新 --resume。"
}

/**
 * ProviderFactory 实现（装配层）
 *
 * 为什么由根包实现而不是网关自己建 provider：provider 选择（OpenAI/Anthropic/Ollama/Mock）、
 * 协议判定、环境变量与配置解析都是**装配知识**，属于根包；网关只经 ProviderFactory 接口
 * 回调使用，依赖保持单向（cjh.web / cjh.gateway ← 根包装配），网关不必反向依赖根包。
 */
public class ModelProviderFactory <: ProviderFactory {
    private let cfg: CjhConfig

    public init(cfg: CjhConfig) {
        this.cfg = cfg
    }

    /**
     * 解析模型目标：显式 baseUrl/apiKey 优先，缺省按 model 从配置模型列表补齐
     * （对齐配置页「模型与端点成对设置」的语义），再缺省回落全局配置。
     */
    public func resolve(model: String, baseUrl: String, apiKey: String): ModelTarget {
        let target = ModelTarget()
        target.model = if (model.size > 0) { model } else { this.cfg.model }
        var entryBase = ""
        var entryKey = ""
        for (i in 0..this.cfg.models.size) {
            let entry = this.cfg.models[i]
            if (entry.id == target.model) {
                entryBase = entry.baseUrl
                entryKey = entry.apiKey
                break
            }
        }
        target.baseUrl = if (baseUrl.size > 0) {
            baseUrl
        } else if (entryBase.size > 0) {
            entryBase
        } else {
            this.cfg.baseUrl
        }
        target.apiKey = if (apiKey.size > 0) {
            apiKey
        } else if (entryKey.size > 0) {
            entryKey
        } else {
            this.cfg.apiKey
        }
        if (target.model.size == 0) {
            target.error = "未指定模型，且当前配置没有默认模型"
        } else if (target.baseUrl.size == 0) {
            target.error = "模型 ${target.model} 没有可用端点：请求未带 base_url，配置里也没有该模型或全局 base_url"
        }
        return target
    }

    /**
     * 按解析结果构造 provider（选择逻辑与 makeProvider 一致，只是按 target 参数化）
     */
    public func create(target: ModelTarget): LlmProvider {
        if ((readEnv("CJH_MOCK") ?? "") == "1") {
            return MockProvider(tmpPath("cjh_verify.txt"))
        }
        let providerName = readEnv("CJH_PROVIDER") ?? ""
        let protocol = if (providerName.size > 0) { providerName } else { this.cfg.providerProtocol }
        let isOllama = (providerName == "ollama") || target.baseUrl.contains("localhost") ||
            target.baseUrl.contains("127.0.0.1")
        var p: LlmProvider
        if (isOllama) {
            p = OllamaProvider(target.baseUrl, target.apiKey, target.model)
        } else if (protocol == "anthropic") {
            p = AnthropicProvider(target.baseUrl, target.apiKey, target.model)
        } else {
            let oa = OpenAiProvider(target.baseUrl, target.apiKey, target.model)
            applyFallbackKeys(oa, this.cfg)
            p = oa
        }
        // 采样参数沿用配置（切模型不改采样：采样是配置页的事）
        match (p) {
            case oa: OpenAiProvider => oa.setSampling(this.cfg.temperature, this.cfg.maxTokens, this.cfg.reasoningEffort)
            case ap: AnthropicProvider =>
                ap.setSampling(this.cfg.temperature, this.cfg.maxTokens, this.cfg.reasoningEffort)
                ap.setPromptCache(this.cfg.promptCache)
            case op: OllamaProvider => op.setSampling(this.cfg.temperature, this.cfg.maxTokens, this.cfg.reasoningEffort)
            case _ => ()
        }
        return p
    }
}

/**
 * cjh web 子命令入口
 *
 * 解析命令行参数，构造 AgentConfig，启动 WebServer。
 *
 * 参数：
 *   --port <n>      监听端口（默认 8765）
 *   --bind <addr>   绑定地址（默认 127.0.0.1）
 *   --token <t>     鉴权 token（默认空=不鉴权）
 */
func runWeb(args: Array<String>): Int64 {
    let cjhCfg = CjhConfig()
    cjhCfg.loadSettings()
    warnCapabilitySilent(cjhCfg)

    // 命令行参数覆盖 settings.json
    var i: Int64 = 1
    while (i < args.size) {
        if (args[i] == "--port" && i + 1 < args.size) {
            try {
                let portVal = Int64.parse(args[i + 1])
                if (portVal >= 0 && portVal <= 65535) {
                    cjhCfg.webPort = UInt16(portVal)
                }
            } catch (e: Exception) {
                // 忽略非法端口参数
            }
            i += 2
        } else if (args[i] == "--bind" && i + 1 < args.size) {
            cjhCfg.webBindAddr = args[i + 1]
            i += 2
        } else if (args[i] == "--token" && i + 1 < args.size) {
            cjhCfg.webAuthToken = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }

    // 强制启用 Web 模式
    cjhCfg.webEnabled = true

    // 安全检查：远程绑定但无鉴权 token → 拒绝启动（不再只警告）
    let bindReject = webBindRejection(cjhCfg.webBindAddr, cjhCfg.webAuthToken)
    if (bindReject.size > 0) {
        println("✗ ${bindReject}")
        return 1
    }

    // 构造 provider + registry（复用 runCli 的构造方式）
    let registry = ToolRegistry()
    registry.register(BashTool())
    registry.register(ReadTool())
    registry.register(WriteTool())
    registry.register(AppendFileTool())
    registry.register(GrepTool())
    registry.register(ListDirTool())
    registry.register(HashlineEditTool())
    registry.register(GlobTool())
    registry.register(EditTool())
    registry.register(AstGrepTool())
    registerWebTools(cjhCfg, registry)
    // 后台任务三件套（B-1 bash_start/poll/kill）：与 web 工具一样按配置注册
    registerBackgroundTools(registry, cjhCfg)
    registerKnowledgeTools(cjhCfg, registry)
    loadSkillTools(cjhCfg.skillsDir, registry, cjhCfg.enabledSkills)
    let _ = loadPlugins(cjhCfg.pluginsDir, cjhCfg.configDir, registry, cjhCfg.enabledPlugins, cjhCfg.requireSignature)
    let _ = loadMcpServers(cjhCfg.mcpServers, registry)

    let provider = makeProvider(cjhCfg)

    // 启动 Web 服务器（注入模型工厂：会话级切模型 / 单次模型覆盖可用）
    let server = WebServer(cjhCfg, provider, registry, Some(ModelProviderFactory(cjhCfg)))
    // system prompt：与 CLI/JSON/TUI 共用 buildSystemPrompt（技能索引 + AGENTS.md +
    // 项目记忆）。每建一个 Web 会话重算，新建会话即拿到最新文件；POST
    // /api/skills/reload 再刷新在线会话，改技能不必重启进程（issue #16）。
    server.promptBuilder = Some({ =>
        buildSystemPrompt(cjhCfg.systemPrompt, cjhCfg.skillsDir, cjhCfg.enabledSkills, cjhCfg.memoryDir,
            cjhCfg.promptAgentsMaxBytes, cjhCfg.promptSkillsMaxBytes, cjhCfg.promptMemoryMaxBytes)
    })
    // 每个 Web 会话一份 SubagentScheduler + task/todo（与 TUI 行为对齐）。
    // 工具表是浅拷贝：bash 会话/后台任务/MCP 仍进程级共享，owner 工具只进本会话。
    SubagentRouting.set(cjhCfg.subagentMode)
    server.agentSetup = Some({ agent, sessionRegistry, agentConfig, _ =>
        let scheduler = SubagentScheduler(cjhCfg.maxSubagents, cjhCfg.maxTasksPerTurn,
            cjhCfg.subagentTokenBudget, cjhCfg.subagentTimeoutMs)
        agent.subagentScheduler = Some(scheduler)
        sessionRegistry.register(makeTodoWriteTool(agent))
        sessionRegistry.register(TaskTool({ description, prompt, subagentType, scope =>
            spawnSubagent(makeSubagentProvider(cjhCfg, subagentType), sessionRegistry, agent, agentConfig,
                description, prompt, subagentType, scope,
                subagentMaxIterations(cjhCfg, subagentType), subagentModelLabel(cjhCfg, subagentType))
        }))
    })
    return server.serve()
}

/**
 * CLI 交互模式（cjh --cli）
 */
class CliSession {
    static var id: String = ""
}

/**
 * 从标准输入读取一行（CLI 模式审批/交互输入用）
 */
func readLineFromStdIn(): Option<String> {
    try {
        let stdin = getStdIn()
        var buf = Array<Byte>(1024, repeat: 0)
        let n = stdin.read(buf)
        if (n <= 0) {
            return None
        }
        var line = safeFromUtf8(buf[0..n])
        // 去尾部换行
        while (line.size > 0 && (line[line.size - 1] == 10u8 || line[line.size - 1] == 13u8)) {
            line = line[0..line.size - 1]
        }
        return Some(line)
    } catch (e: Exception) {
        return None
    }
}

/**
 * TodoWriteTool 注入：全部回调绑定到具体 agent。
 *
 * 两个视图都要给——`list` 是给人（模型）看的格式化文本，`pairs` 是给工具做
 * done 按内容匹配用的结构化投影；别让工具去反解析自己画出来的表格。
 */
func makeTodoWriteTool(agent: Agent): TodoWriteTool {
    return TodoWriteTool(
        { c => agent.addTask(c) },
        { id => agent.updateTaskStatus(id, TodoStatus.InProgress) },
        { id => agent.updateTaskStatus(id, TodoStatus.Completed) },
        { id, c => agent.updateTaskContent(id, c) },
        { => agent.clearTodos() },
        { =>
            let todos = agent.getTodos()
            if (todos.size == 0) {
                return "暂无任务"
            }
            var result = "Tasks:\n"
            for (item in todos) {
                let marker = match (item.status) {
                    case TodoStatus.Completed => "✓"
                    case TodoStatus.InProgress => "▶"
                    case TodoStatus.Pending => "☐"
                }
                result += "  ${marker} #${item.id} ${item.content}\n"
            }
            return result
        },
        { =>
            let refs = ArrayList<TodoRef>()
            for (item in agent.getTodos()) {
                refs.add(TodoRef(item.id, item.content))
            }
            return refs
        }
    )
}

func runCli(sessionId: String): Int64 {
    println("cjh - Cangjie Coding Agent")
    println("========================")

    // 注册工具
    let registry = ToolRegistry()
    registry.register(BashTool())
    registry.register(ReadTool())
    registry.register(WriteTool())
    registry.register(AppendFileTool())
    registry.register(GrepTool())
    registry.register(ListDirTool())
    registry.register(HashlineEditTool())
    registry.register(GlobTool())
    registry.register(EditTool())
    registry.register(AstGrepTool())

    // 配置加载
    let cjhCfg = CjhConfig()
    cjhCfg.ensureDirs()
    // 应用 TUI 主题（settings.json "theme" 字段；默认 omp-dark）
    Theme.apply(cjhCfg.theme)
    // 注册 web_search + web_fetch 工具
    registerWebTools(cjhCfg, registry)
    // 后台任务三件套（B-1 bash_start/poll/kill）：与 web 工具一样按配置注册
    registerBackgroundTools(registry, cjhCfg)
    // 注册仓颉知识层检索（语料未安装时自动不注册）
    registerKnowledgeTools(cjhCfg, registry)
    // 注册技能携带的声明式工具（Skill 自定义工具）
    loadSkillTools(cjhCfg.skillsDir, registry, cjhCfg.enabledSkills)
    // 加载插件（V2b Step 1：plugin.json + shell 工具）
    let pluginManager = loadPlugins(cjhCfg.pluginsDir, cjhCfg.configDir, registry, cjhCfg.enabledPlugins, cjhCfg.requireSignature)
    // 连接 MCP 服务器（V2b 扩展点：stdio 传输 + JSON-RPC）
    let _ = loadMcpServers(cjhCfg.mcpServers, registry)

    // 预生成会话 ID（工具结果截断落盘需要会话 ID 隔离）
    let effectiveSessionId = if (sessionId.size > 0) { sessionId } else { SessionStore(cjhCfg.sessionsDir).newSessionId() }

    // system prompt：全局配置 + 项目指令（AGENTS.md）+ 技能（Skills）
    let config = AgentConfig(
        buildSystemPrompt(cjhCfg.systemPrompt, cjhCfg.skillsDir, cjhCfg.enabledSkills, cjhCfg.memoryDir,
            cjhCfg.promptAgentsMaxBytes, cjhCfg.promptSkillsMaxBytes, cjhCfg.promptMemoryMaxBytes),
        cjhCfg.maxIterations,
        cjhCfg.capability,
        cjhCfg.compactThreshold,
        cjhCfg.compactTokenThreshold,
        cjhCfg.compactKeep,
        cjhCfg.toolResultMaxChars,
        cjhCfg.spillDir,
        effectiveSessionId)
    config.unattendedApproveTests = cjhCfg.unattendedApproval == "tests"
    config.toolProfile = cjhCfg.toolProfile

    try {
        let provider: LlmProvider
        if ((readEnv("CJH_MOCK") ?? "") == "1") {
            provider = MockProvider(tmpPath("cjh_verify.txt"))
        } else {
            provider = makeProvider(cjhCfg)
        }
        let agent = Agent(provider, registry, config)
        match (makeSummaryProvider(cjhCfg)) {
            case Some(sp) => agent.setSummaryProvider(sp)
            case None => ()
        }
        // S4：子代理调度器（面板数据源 + 边界闸门：并发/每回合/token 预算/墙钟超时）
        let scheduler = SubagentScheduler(cjhCfg.maxSubagents, cjhCfg.maxTasksPerTurn,
            cjhCfg.subagentTokenBudget, cjhCfg.subagentTimeoutMs)
        agent.subagentScheduler = Some(scheduler)
        // S5：路由模式（settings subagent_mode；运行时 /parallel 切换）
        SubagentRouting.set(cjhCfg.subagentMode)
        agent.setPluginManager(pluginManager)
        let store = SessionStore(cjhCfg.sessionsDir)
        CliSession.id = ""
        if (sessionId.size > 0) {
            let history = store.load(sessionId)
            if (history.size > 0) {
                agent.loadHistory(history)
                CliSession.id = sessionId
                println("[resumed session ${sessionId} (${history.size} messages)]")
                let cwdWarn = resumeCwdWarning(store.cwdOf(sessionId), getWorkingDirectory().toString())
                if (cwdWarn.size > 0) {
                    println(cwdWarn)
                }
            } else {
                println("[session ${sessionId} not found, starting new]")
            }
        }

        // 事件 → 终端输出
        agent.onDelta = { _ => () }  // 流式增量：TUI 显示，CLI 由 onAssistantText 汇总
        agent.onToolStart = { name, args =>
            println("")
            println("▶ 调用工具: ${name} ${args.toJsonString()}")
        }
        agent.onToolResult = { name, result =>
            var preview = result.content
            if (preview.size > 800) {
                preview = truncateUtf8(preview, 800) + "\n…（截断）"
            }
            println("  ↳ ${name} → ${preview}")
            println("")
        }
        // 审批链：CLI 模式读 stdin 一行 y/n（空/其它=拒绝；EOF 也拒绝，谨慎默认）
        agent.onApproval = { name, args, reason =>
            println("")
            println("⚠ 需人工确认: ${name} ${args.toJsonString()}")
            println("  ${reason}")
            print("  同意执行? [y/N] ", flush: true)
            let line = readLineFromStdIn()
            if (line.isNone()) {
                return false
            }
            let answer = line.getOrThrow().trimAscii()
            return (answer == "y" || answer == "Y" || answer == "yes")
        }
        agent.onAssistantText = { text =>
            println("── 最终答复 ──")
            println(text)
        }

        // 交互循环
        // 图标与 TUI 同判据：conhost 字体缺 ❯ 字形时用 "> "（useFancyPromptGlyphs 见 cjterm）
        let cliIcon = if (useFancyPromptGlyphs()) { "❯ " } else { "> " }
        while (true) {
            print("\n${cliIcon}", flush: true)
            let line = readLineFromStdIn()
            if (line.isNone()) {
                break
            }
            let input = line.getOrThrow()
            if (input == "exit" || input == "quit" || input == ":q") {
                break
            }
            if (input.size == 0) {
                continue
            }
            try {
                let summary = agent.run(input)
                // 保存会话（恢复的会话覆盖原文件，不再每次新建）
                let usage = sessionUsageOf(summary)
                if (CliSession.id.size == 0) {
                    CliSession.id = store.saveWithUsage(agent.history(), usage)
                    eprintln("[session saved: ${CliSession.id}, use --resume ${CliSession.id}]")
                } else {
                    let _ = store.saveWithIdUsage(CliSession.id, agent.history(), usage)
                }
            } catch (e: Exception) {
                println("错误: ${e}")
            }
        }
        // 收尾回收后台任务：一次性入口退出后子进程不该继续跑
        shutdownBackgroundTasks()
        println("再见")
        return 0
    } catch (e: Exception) {
        eprintln("启动失败: ${e}")
        return 1
    }
}

/**
 * --mode json 无头模式（对齐 pi 的 print-JSON 模式，供脚本/集成调用）：
 * 单次运行：加载配置 → 恢复可选会话 → agent.run(prompt) → 输出 JSON
 * {"reply", "session_id", "tool_calls": [{name, args, result}], "error"}
 * 会话自动保存（新会话或原会话 id 覆盖），便于链式调用。
 */
class JsonToolCall {
    let name: String
    let args: String
    var result: String = ""
    var durationMs: Int64 = 0
    var isError: Bool = false
    var bytes: Int64 = 0
    var done: Bool = false

    public init(name: String, args: String) {
        this.name = name
        this.args = args
    }
}

class JsonState {
    // 静态字段：lambda 闭包不能捕获可变局部变量，用静态容器收集工具调用记录
    static var toolCalls: ArrayList<JsonToolCall> = ArrayList<JsonToolCall>()
}

/**
 * 工具结果体积的短格式（纯函数）：B/KB/MB，保留一位小数。
 * 无头模式心跳用，帮助判断这一轮是“结果很大”还是“工具本身慢”。
 */
func fmtBytesShort(n: Int64): String {
    if (n < 1024) {
        return "${n}B"
    }
    if (n < 1024 * 1024) {
        let tenths = n * 10 / 1024
        return "${tenths / 10}.${tenths % 10}KB"
    }
    let tenths = n * 10 / (1024 * 1024)
    return "${tenths / 10}.${tenths % 10}MB"
}

/** --mode json 的工具完成心跳行（纯函数，便于单测）。 */
func jsonToolDoneLine(name: String, elapsedMs: Int64, bytes: Int64, isError: Bool): String {
    let flag = if (isError) { " (error)" } else { "" }
    return "[cjh] tool done: ${name} ${fmtElapsedShort(elapsedMs)} ${fmtBytesShort(bytes)}${flag}"
}

/**
 * --mode json 的 stderr 心跳行（纯函数，便于单测）。
 *
 * stdout 必须只有最终 JSON，所以进度只能写 stderr；长任务（LLM 思考/工具执行）
 * 超过心跳周期时，脚本/CI 至少能看到进程还活着。
 */
func jsonHeartbeatLine(elapsedSecs: Int64): String {
    return "[cjh] json mode: running ${elapsedSecs}s (progress on stderr)"
}

/**
 * 回合用量 → 会话用量快照（字段与 Web done / --mode json 完全一致）
 */
func sessionUsageOf(summary: RunSummary): SessionUsage {
    return SessionUsage(summary.promptTokens, summary.completionTokens, summary.cachedTokens,
        summary.rounds, summary.toolCalls, summary.durationMs)
}

/**
 * --mode json 的稳定输出契约：stdout 只有这一个 JSON 文档（可跨行，jq 可直接解析）。
 *
 * 失败不能只塞进 reply 文本——脚本/CI 需要可判定的 error_code 与非零退出码。
 * usage 每轮累计（与 Web done 帧同源），便于调用方核算成本。
 */
func jsonResultOf(summary: RunSummary, sessionId: String,
    calls: ArrayList<JsonToolCall>): JsonObject {
    var out = JsonObject()
    out.put("reply", JsonString(summary.reply))
    out.put("session_id", JsonString(sessionId))
    out.put("error", JsonString(summary.errorMessage))
    out.put("error_code", JsonString(summary.errorCode))
    out.put("retryable", JsonBool(summary.errorRetryable))
    out.put("truncated", JsonBool(summary.truncated))
    var usage = JsonObject()
    usage.put("prompt_tokens", JsonInt(summary.promptTokens))
    usage.put("completion_tokens", JsonInt(summary.completionTokens))
    usage.put("cached_tokens", JsonInt(summary.cachedTokens))
    usage.put("rounds", JsonInt(summary.rounds))
    usage.put("tools", JsonInt(summary.toolCalls))
    // 回合内只读工具缓存命中数（重复 read_file/grep/glob/list_dir 被直接回填的次数）
    usage.put("tool_cache_hits", JsonInt(summary.toolCacheHits))
    usage.put("duration_ms", JsonInt(summary.durationMs))
    // 耗时拆分：调用方据此判断"慢在模型还是慢在工具"，无需翻日志
    usage.put("model_ms", JsonInt(summary.modelMs))
    usage.put("tool_ms", JsonInt(summary.toolMs))
    out.put("usage", usage)
    var tcArr = ArrayList<JsonValue>()
    for (tc in calls) {
        var t = JsonObject()
        t.put("name", JsonString(tc.name))
        t.put("args", JsonString(tc.args))
        t.put("result", JsonString(tc.result))
        t.put("duration_ms", JsonInt(tc.durationMs))
        t.put("is_error", JsonBool(tc.isError))
        t.put("bytes", JsonInt(tc.bytes))
        tcArr.add(t)
    }
    out.put("tool_calls", JsonArray(tcArr))
    return out
}

/** 无头模式退出码：结构化失败必须非零，避免脚本把失败当成功。 */
func jsonExitCodeOf(summary: RunSummary): Int64 {
    return if (summary.errorCode.size > 0) { 1 } else { 0 }
}

func runJson(prompt: String, sessionId: String): Int64 {
    let registry = ToolRegistry()
    registry.register(BashTool())
    registry.register(ReadTool())
    registry.register(WriteTool())
    registry.register(AppendFileTool())
    registry.register(GrepTool())
    registry.register(ListDirTool())
    registry.register(HashlineEditTool())
    registry.register(GlobTool())
    registry.register(EditTool())
    registry.register(AstGrepTool())

    let cjhCfg = CjhConfig()
    cjhCfg.ensureDirs()
    // stdout 只能有最终 JSON：提示走 stderr，否则 --mode json 的消费者
    //（jq / CI）会在第一行遇到非 JSON 文本直接失败。
    warnCapabilitySilentErr(cjhCfg)
    // 应用 TUI 主题（settings.json "theme" 字段；默认 omp-dark）
    Theme.apply(cjhCfg.theme)
    // 注册 web_search + web_fetch 工具
    registerWebTools(cjhCfg, registry)
    // 后台任务三件套（B-1 bash_start/poll/kill）：与 web 工具一样按配置注册
    registerBackgroundTools(registry, cjhCfg)
    // 注册仓颉知识层检索（语料未安装时自动不注册）
    registerKnowledgeTools(cjhCfg, registry)
    loadSkillTools(cjhCfg.skillsDir, registry, cjhCfg.enabledSkills)
    // 加载插件（V2b Step 1：plugin.json + shell 工具）
    let pluginManager = loadPlugins(cjhCfg.pluginsDir, cjhCfg.configDir, registry, cjhCfg.enabledPlugins, cjhCfg.requireSignature)
    // 连接 MCP 服务器（V2b 扩展点：stdio 传输 + JSON-RPC）
    let _ = loadMcpServers(cjhCfg.mcpServers, registry)

    // 预生成会话 ID（工具结果截断落盘需要会话 ID 隔离）
    let effectiveSessionId = if (sessionId.size > 0) { sessionId } else { SessionStore(cjhCfg.sessionsDir).newSessionId() }

    let config = AgentConfig(
        buildSystemPrompt(cjhCfg.systemPrompt, cjhCfg.skillsDir, cjhCfg.enabledSkills, cjhCfg.memoryDir,
            cjhCfg.promptAgentsMaxBytes, cjhCfg.promptSkillsMaxBytes, cjhCfg.promptMemoryMaxBytes),
        cjhCfg.maxIterations,
        cjhCfg.capability,
        cjhCfg.compactThreshold,
        cjhCfg.compactTokenThreshold,
        cjhCfg.compactKeep,
        cjhCfg.toolResultMaxChars,
        cjhCfg.spillDir,
        effectiveSessionId)
    config.unattendedApproveTests = cjhCfg.unattendedApproval == "tests"
    config.toolProfile = cjhCfg.toolProfile

    try {
        let provider: LlmProvider
        if ((readEnv("CJH_MOCK") ?? "") == "1") {
            provider = MockProvider(tmpPath("cjh_verify.txt"))
        } else {
            provider = makeProvider(cjhCfg)
        }
        let agent = Agent(provider, registry, config)
        match (makeSummaryProvider(cjhCfg)) {
            case Some(sp) => agent.setSummaryProvider(sp)
            case None => ()
        }
        // S4：子代理调度器（面板数据源 + 边界闸门：并发/每回合/token 预算/墙钟超时）
        let scheduler = SubagentScheduler(cjhCfg.maxSubagents, cjhCfg.maxTasksPerTurn,
            cjhCfg.subagentTokenBudget, cjhCfg.subagentTimeoutMs)
        agent.subagentScheduler = Some(scheduler)
        // S5：路由模式（settings subagent_mode；运行时 /parallel 切换）
        SubagentRouting.set(cjhCfg.subagentMode)
        agent.setPluginManager(pluginManager)
        let store = SessionStore(cjhCfg.sessionsDir)

        // TodoWriteTool：LLM 通过工具调用管理任务列表（回调绑定到 agent）
        registry.register(makeTodoWriteTool(agent))

        // TaskTool：派发子代理执行独立任务（spawnFn 回调注入；父 agent 用于简报上下文块）
        // S2：子代理 provider 每次派生新建实例，避免共享单槽 transport 的 abort 串台（P0-2）
        registry.register(TaskTool({ description, prompt, subagentType, scope =>
            spawnSubagent(makeSubagentProvider(cjhCfg, subagentType), registry, agent, config, description, prompt, subagentType, scope,
                subagentMaxIterations(cjhCfg, subagentType), subagentModelLabel(cjhCfg, subagentType))
        }))

        // 恢复会话（--resume <id>）
        var curId = sessionId
        if (curId.size > 0) {
            let history = store.load(curId)
            if (history.size > 0) {
                agent.loadHistory(history)
                let cwdWarn = resumeCwdWarning(store.cwdOf(curId), getWorkingDirectory().toString())
                if (cwdWarn.size > 0) {
                    eprintln(cwdWarn)
                }
            } else {
                curId = ""
            }
        }

        // 收集工具调用记录（供 JSON 输出）
        JsonState.toolCalls = ArrayList<JsonToolCall>()
        agent.onDelta = { _ => () }
        agent.onToolStart = { name, args =>
            JsonState.toolCalls.add(JsonToolCall(name, args.toJsonString()))
            // stderr 进度：stdout 只留最终 JSON，长任务期间也能看到工具在跑
            eprintln("[cjh] tool start: ${name}")
        }
        // 耗时由 Agent 精确回传（并行同名工具按原始顺序结算，不再自己配对 DateTime）
        agent.onToolResultTimed = { name, result, elapsedMs =>
            var recIdx = -1
            for (i in 0..JsonState.toolCalls.size) {
                if (!JsonState.toolCalls[i].done && JsonState.toolCalls[i].name == name) {
                    recIdx = i
                    break
                }
            }
            if (recIdx >= 0) {
                let rec = JsonState.toolCalls[recIdx]
                rec.result = result.content
                rec.durationMs = elapsedMs
                rec.isError = result.isError
                rec.bytes = result.content.size
                rec.done = true
            }
            eprintln(jsonToolDoneLine(name, elapsedMs, result.content.size, result.isError))
        }
        agent.onApproval = { _, _, _ => false }  // 无头模式默认拒绝危险操作
        agent.onAssistantText = { _ => () }

        if (prompt.size == 0) {
            // 无 prompt：输出会话摘要 JSON（--mode json --resume <id> 查历史）
            var emptySummary = RunSummary()
            emptySummary.errorCode = "empty_prompt"
            emptySummary.errorMessage = "empty prompt"
            println(jsonResultOf(emptySummary, curId, JsonState.toolCalls).toJsonString())
            return 1
        }

        eprintln(jsonHeartbeatLine(0))
        let hbStop = AtomicInt64(0)
        let hbStart = DateTime.now()
        let hb = spawn {
            // 200ms 切片：回合结束后最多再等 200ms 就能回收线程，
            // 不会给每次 --mode json 调用凭空加一个心跳周期的尾延迟。
            var ticks: Int64 = 0
            while (hbStop.load() == 0) {
                sleep(Duration.millisecond * 200)
                if (hbStop.load() != 0) {
                    break
                }
                ticks += 1
                if (ticks % 25 != 0) {
                    continue
                }
                let elapsed = (DateTime.now() - hbStart).toMilliseconds() / 1000
                eprintln(jsonHeartbeatLine(elapsed))
            }
        }
        var summary = RunSummary()
        try {
            summary = agent.run(prompt)
        } catch (e: Exception) {
            hbStop.store(1)
            hb.get()
            throw e
        }
        hbStop.store(1)
        hb.get()

        // 保存会话：新会话写新文件；恢复的会话覆盖原文件（不再新建重复条目）
        let usage = sessionUsageOf(summary)
        if (curId.size == 0) {
            curId = store.saveWithUsage(agent.history(), usage)
        } else {
            let _ = store.saveWithIdUsage(curId, agent.history(), usage)
        }

        // 收尾回收后台任务（无头模式同样不该留下孤儿进程），再打印结果
        shutdownBackgroundTasks()
        println(jsonResultOf(summary, curId, JsonState.toolCalls).toJsonString())
        return jsonExitCodeOf(summary)
    } catch (e: Exception) {
        var failed = RunSummary()
        failed.errorCode = "exception"
        failed.errorMessage = e.toString()
        println(jsonResultOf(failed, sessionId, JsonState.toolCalls).toJsonString())
        return 1
    }
}

/**
 * TUI 交互模式（默认）
 */
func runTui(sessionId: String): Int64 {
    // 临时启动计时（CJH_STARTUP_PROF=1 开启）
    let profiling = (readEnv("CJH_STARTUP_PROF") ?? "") == "1"
    let t0 = MonoTime.now()
    func mark(label: String): Unit {
        if (!profiling) { return }
        let elapsed = MonoTime.now() - t0
        try {
            let f = File(tmpPath("cjh_startup.log"), OpenMode.Append)
            f.write(stringToBytes("${elapsed}\t${label}\n"))
            f.close()
        } catch (e: Exception) {}
    }
    mark("runTui enter")
    // 按键追踪诊断面包屑（CJH_TRACE_KEYS）：把实际落点写进 cjh.log，
    // 用户不必猜文件在哪（曾经"设了环境变量却找不到文件"）
    let traceNote = KeyTrace.describe()
    if (traceNote.size > 0) {
        Log.warn("按键追踪 ${traceNote}")
    }
    // 在屏蔽 stderr 前先缓存终端尺寸（suppress 后 ioctl(STDERR) 失效）
    let (_, _) = TermSize.get()
    // TUI 全屏模式：立即屏蔽 stderr（配置生成等提示不污染屏幕）
    Stderr.suppress()
    mark("stderr suppressed")
    let registry = ToolRegistry()
    registry.register(BashTool())
    registry.register(ReadTool())
    registry.register(WriteTool())
    registry.register(AppendFileTool())
    registry.register(GrepTool())
    registry.register(ListDirTool())
    registry.register(HashlineEditTool())
    registry.register(GlobTool())
    registry.register(EditTool())
    registry.register(AstGrepTool())
    mark("builtin tools registered")

    // 配置加载
    let cjhCfg = CjhConfig()
    cjhCfg.ensureDirs()
    warnCapabilitySilent(cjhCfg)
    mark("CjhConfig loaded")
    // 应用 TUI 主题（settings.json "theme" 字段；默认 omp-dark）
    Theme.apply(cjhCfg.theme)
    mark("theme applied")
    // 注册 web_search + web_fetch 工具
    registerWebTools(cjhCfg, registry)
    // 后台任务三件套（B-1 bash_start/poll/kill）：与 web 工具一样按配置注册
    registerBackgroundTools(registry, cjhCfg)
    // 注册仓颉知识层检索（语料未安装时自动不注册）
    registerKnowledgeTools(cjhCfg, registry)
    // 注册技能携带的声明式工具（Skill 自定义工具）
    loadSkillTools(cjhCfg.skillsDir, registry, cjhCfg.enabledSkills)
    mark("skill tools loaded")
    // 加载插件（V2b Step 1：plugin.json + shell 工具）
    let pluginManager = loadPlugins(cjhCfg.pluginsDir, cjhCfg.configDir, registry, cjhCfg.enabledPlugins, cjhCfg.requireSignature)
    mark("plugins loaded")
    // 连接 MCP 服务器（V2b 扩展点：stdio 传输 + JSON-RPC）
    let mcpManager = loadMcpServers(cjhCfg.mcpServers, registry)
    mark("mcp servers loaded")

    // 预生成会话 ID（工具结果截断落盘需要会话 ID 隔离）
    let effectiveSessionId = if (sessionId.size > 0) { sessionId } else { SessionStore(cjhCfg.sessionsDir).newSessionId() }
    mark("session id generated")

    // system prompt：全局配置 + 项目指令（AGENTS.md）+ 技能（Skills）
    let config = AgentConfig(
        buildSystemPrompt(cjhCfg.systemPrompt, cjhCfg.skillsDir, cjhCfg.enabledSkills, cjhCfg.memoryDir,
            cjhCfg.promptAgentsMaxBytes, cjhCfg.promptSkillsMaxBytes, cjhCfg.promptMemoryMaxBytes),
        cjhCfg.maxIterations,
        cjhCfg.capability,
        cjhCfg.compactThreshold,
        cjhCfg.compactTokenThreshold,
        cjhCfg.compactKeep,
        cjhCfg.toolResultMaxChars,
        cjhCfg.spillDir,
        effectiveSessionId)
    config.unattendedApproveTests = cjhCfg.unattendedApproval == "tests"
    config.toolProfile = cjhCfg.toolProfile
    mark("AgentConfig built")

    var tuiOpt: Option<TuiApp> = None

    try {
        let provider: LlmProvider
        if ((readEnv("CJH_MOCK") ?? "") == "1") {
            provider = MockProvider(tmpPath("cjh_verify.txt"))
        } else {
            provider = makeProvider(cjhCfg)
        }
        mark("provider created (warmup spawned)")
        let agent = Agent(provider, registry, config)
        match (makeSummaryProvider(cjhCfg)) {
            case Some(sp) => agent.setSummaryProvider(sp)
            case None => ()
        }
        // S4：子代理调度器（面板数据源 + 边界闸门：并发/每回合/token 预算/墙钟超时）
        let scheduler = SubagentScheduler(cjhCfg.maxSubagents, cjhCfg.maxTasksPerTurn,
            cjhCfg.subagentTokenBudget, cjhCfg.subagentTimeoutMs)
        agent.subagentScheduler = Some(scheduler)
        // S5：路由模式（settings subagent_mode；运行时 /parallel 切换）
        SubagentRouting.set(cjhCfg.subagentMode)
        agent.setPluginManager(pluginManager)

        // TodoWriteTool：LLM 通过工具调用管理任务列表（回调绑定到 agent）
        registry.register(makeTodoWriteTool(agent))
        // TaskTool：派发子代理执行独立任务（spawnFn 回调注入；父 agent 用于简报上下文块）
        // S2：子代理 provider 每次派生新建实例，避免共享单槽 transport 的 abort 串台（P0-2）
        registry.register(TaskTool({ description, prompt, subagentType, scope =>
            spawnSubagent(makeSubagentProvider(cjhCfg, subagentType), registry, agent, config, description, prompt, subagentType, scope,
                subagentMaxIterations(cjhCfg, subagentType), subagentModelLabel(cjhCfg, subagentType))
        }))

        // 线程安全的输出队列（agent 在调用线程运行，输出经队列到 TUI）
        let tui = TuiApp()
        tuiOpt = Some(tui)
        tui.setModel(cjhCfg.model)

        // B-3（收敛版）：两本槽位账——bash 后台任务与子代理各记一本，互不占用。
        // 两个上限分属不同配置键（max_background_tasks / max_subagents），用户撞到
        // "起不动"时只有账在眼前才分得清是哪本满了，否则只能猜是哪个配置。
        // 推送时机：任务起/停（bg.onEvent）、子代理派/收（scheduler.onChanged）。
        let pushBgSlots = { =>
            let bgUsed: Int64 = match (currentBackgroundRegistry()) {
                case Some(bg) => bg.runningTasks().size
                case None => 0
            }
            var agentUsed: Int64 = 0
            for (node in scheduler.snapshot()) {
                match (node.state) {
                    case AgentNodeState.Pending => agentUsed += 1
                    case AgentNodeState.Running => agentUsed += 1
                    case _ => ()
                }
            }
            tui.refreshBgSlots(BgSlots(bgUsed, cjhCfg.maxBackgroundTasks, agentUsed, cjhCfg.maxSubagents))
        }

        // S3d：Agents 面板数据源（scheduler 变更 → 深拷贝快照 → TUI）+ 焦点行事件转发
        scheduler.onChanged({ =>
            tui.refreshAgents(scheduler.snapshot())
            // 子代理派发/收尾都会改变账上的 agents 用量
            pushBgSlots()
        })
        agent.onSubagentEvent = { id, kind, text =>
            // 子代理跑工具时父级同样收不到任何流式帧——漏计会把"子代理在跑长工具"
            // 误报成"模型停滞"（与主链路同一类缺陷）。kind 是现成的判别字段，
            // 工具事件成对（loop.cj 并行组也逐个回调 onToolResult），计数能配平。
            match (kind) {
                case "tool_start" => tui.toolStarted("子代理工具")
                case "tool_result" => tui.toolFinished()
                case _ => ()
            }
            tui.appendSubagentEvent(id, text)
        }
        // 后台任务的状态变化 → 会话流（面板已退役）。
        // 启动事件不补记：bash_start 的工具行已经写了「● 标题 + └ BashStart(...)」；
        // 只补终态，让"没人 poll 的任务跑完了"也在流里留痕（见 bgStreamNotice）。
        // 注：与 Web 侧订阅同一个 onEvent 槽位，但 TUI/Web 是互斥入口（一次只跑一个）
        match (currentBackgroundRegistry()) {
            case Some(bg) =>
                bg.onEvent = { info: BgTaskEventInfo =>
                    let notice = bgStreamNotice(info)
                    if (notice.size > 0) {
                        let color = match (info.state) {
                            case BgSucceeded => Ansi.THEME_OK
                            case BgFailed => Ansi.THEME_ERR
                            case BgTimedOut => Ansi.THEME_WARN
                            case BgKilled => Ansi.THEME_MUTED
                            case BgRunning => Ansi.THEME_MUTED
                        }
                        tui.appendOutput(Ansi.fg(color) + notice + Ansi.reset())
                    }
                    pushBgSlots()
                }
                // 每秒收割：后台任务不起常驻监视线程，进程退出只能靠轮询发现
                tui.bgHarvest = { => bg.harvestAll() }
                pushBgSlots()
            case None => ()
        }
        // G-A：TUI 审批超时与服务端同源（subagent_timeout_ms；0=不限）——
        // 用户离开终端时审批到点按拒绝收场，父回合不永久卡死
        tui.approvalTimeoutMs = cjhCfg.subagentTimeoutMs

        // 会话：恢复历史 / 新会话
        let store = SessionStore(cjhCfg.sessionsDir)
        // 欢迎视图右栏：只显示当前工作区（含无 cwd 的旧会话），
        // 否则在多项目机器上百条历史会全部堆进来（用户实锤 890 条）。
        let sessionList = store.listScoped(getWorkingDirectory().toString(), true)
        let sessionSummaries = ArrayList<String>()
        for (s in sessionList) {
            sessionSummaries.add(s[1])
        }
        tui.setSessions(sessionSummaries)
        var curSessionId = sessionId
        if (curSessionId.size > 0) {
            let history = store.load(curSessionId)
            if (history.size > 0) {
                agent.loadHistory(history)
                tui.appendOutput(Ansi.fg(Ansi.THEME_WARN) + "[resumed ${curSessionId} (${history.size} msgs)]" + Ansi.reset())
                let cwdWarn = resumeCwdWarning(store.cwdOf(curSessionId), getWorkingDirectory().toString())
                if (cwdWarn.size > 0) {
                    tui.appendOutput(Ansi.fg(Ansi.THEME_WARN) + cwdWarn + Ansi.reset())
                }
            } else {
                tui.appendOutput(Ansi.fg(Ansi.THEME_WARN) + "[session ${curSessionId} not found, new session]" + Ansi.reset())
                curSessionId = ""
            }
        }

        StreamState.active = false
        TuiBridge.app = tui
        agent.onDelta = { d =>
            if (d.size > 0) {
                // 正式 content 开始：清空思考窗口，让它消失
                tui.clearReasoning()
                try {
                    if (!StreamState.active) {
                        // 正式回复是新消息块：与上一条工具结果/回复之间留一空行。
                        // 必须在本段首个增量落笔前插入，否则流式文本会先贴上结果行。
                        TuiBridge.sectionGap()
                        TuiBridge.delta("")
                        StreamState.active = true
                    }
                    // 流式期间直出原始文本（不做增量 markdown 渲染）：
                    // **粗体**/代码块/表格跨帧分片时增量渲染的中间态是残缺 ANSI
                    // （闪烁 + 显示 `**` 原文），结束再由 onAssistantText 整体
                    // markdown 渲染替换（endStream），对齐 omp 的流式体验
                    TuiBridge.delta(d)
                } catch (e: Exception) {
                    // 流式增量含非法 UTF-8 字节：跳过本帧，不崩 TUI
                }
            }
            tui.setAgentState("Streaming…")
            tui.markAgentActivity()
        }
        agent.onReasoning = { r =>
            if (r.size > 0) {
                tui.appendReasoning(r)
                tui.markAgentActivity()
            }
        }
        agent.onThinking = { =>
            tui.resetAgentTimer()
            // 关键：重置空闲看门狗锚点。agentLastActivity 只被 onDelta/onReasoning
            // 更新、跨轮不重置——上一轮结束后锚点停在旧帧，新一轮"建连+前思考期"
            // （推理模型大 prompt 可 60-180s 无首帧）从陈旧锚点累计超 61s 即误杀
            // 正在思考的模型（实测 61s/127s/282s 反复打断）。onThinking 每轮
            // chatStream 前回调，此处重置让前思考期从本轮开始计。
            tui.markAgentActivity()
            // 重置 token 计数：setAgentTokenEstimate 只增不减，跨轮不清零会让
            // 上一轮估算残留（状态条 0.0K 或陈旧值），每轮从零重新估算
            tui.resetAgentTokens()
            tui.setAgentState("Thinking…")
        }
        // 方案 2「边界 steer」：Agent 每跑完一批工具、下一轮请求前，从这里取一条
        // 排队消息注入当前回合（策略见 SteerPolicy）——用户补充要求不必等整回合结束。
        // 一次只取一条，且只取 steer=true 的队首；首轮（还没跑工具）与中断后都不取。
        // steer=false（Ctrl+N 新任务 / Alt+Enter 立即消息）会挡住队首，边界注入停下，
        // 由下方 dequeueInput 在当前回合结束后出队作新回合发送。
        agent.queuedInputSource = { => tui.dequeueSteerableInput() }
        agent.onTokens = { tokens =>
            tui.addAgentTokens(tokens)
        }
        // 本 run 累计缓存命中率（每轮一次，provider 无关）：状态行显示"缓存 N%"
        agent.onRoundTick = { _, promptTotal, _, cached =>
            tui.setAgentCacheUsage(promptTotal, cached)
        }
        // 每轮性能：模型/工具墙钟 + 该轮 token/缓存。状态行显示上一轮，/stats 看全量
        agent.onRoundMetrics = { m =>
            tui.setAgentRoundMetrics(m)
        }
        // 流式逐帧 token 估算：思考过程中实时更新动态状态栏 token 数。
        // 注意：不标记"活动"——代理 keep-alive 帧（无 content/reasoning）
        // 也会触发估算回调（feed 每帧 estimateAndNotify），若算活动会维持
        // agentLastActivity 导致看门狗永不触发 → Streaming 无限持续
        // （用户实测 6341s 卡死 + 排队积压）。真实活动仅看 onDelta/onReasoning
        agent.onTokenEstimate = { est =>
            tui.setAgentTokenEstimate(est)
        }
        agent.onToolStart = { name, args =>
            // 看门狗判据：工具在跑期间没有流式帧，但那不是模型停滞（见 app.cj watchdogAction）
            tui.toolStarted(name)
            if (StreamState.active) {
                // 模型只吐了流式增量、最终 text 为空却直接发起工具调用时
                // （onAssistantText 不会被调用），必须丢弃这段未定稿的流式段；
                // 否则残留的增量（实测 DeepSeek 会留下一个孤立的 `_`）会卡在工具行上方。
                TuiBridge.endStream("")
                StreamState.active = false
            }
            TuiBridge.ensureNewline()
            // 每个工具调用块之间留一空行：工具链连续跑时结果明细与下一条调用
            // 原本首尾相接（实测 120 行输出里看不出块的边界）。
            TuiBridge.sectionGap()
            // 工具调用行：无整行背景（对齐 omp 内置工具行；全宽色块与内容不贴合）。
            // 强调色只给标记，工具名用加粗正文，参数用次要灰。
            if (isBgTool(name)) {
                // 后台三件套：命令往往很长、结果又要等，先用一句话说清"这次在干嘛"，
                // 第二行才给工具名与参数（atomcode 的 ● / └ 式）。标题三级回退见 bgToolTitle
                TuiBridge.tool(Ansi.fg(Ansi.THEME_ACCENT) + "● " + Ansi.bold() + bgToolTitle(name, args) + Ansi.reset())
                TuiBridge.output(Ansi.fg(Ansi.THEME_MUTED) + "  └ " + displayToolName(name) +
                    "(" + formatToolArgs(name, args) + ")" + Ansi.reset())
            } else {
                TuiBridge.tool(Ansi.fg(Ansi.THEME_ACCENT) + "▶ " + Ansi.bold() + name + Ansi.reset() +
                    " " + Ansi.fg(Ansi.THEME_MUTED) + formatToolArgs(name, args) + Ansi.reset())
            }
            tui.setAgentState("Running ${name}…")
        }
        agent.onToolResult = { name, result =>
            tui.toolFinished()
            var preview = result.content
            // read_file 是按需读取工具，LLM 已通过 offset/limit 控制读取量；
            // 截断 preview 会让 LLM 误以为输出被截断，反复换 bash 重读
            let maxPreview: Int64 = if (name == "read_file") { 2000 } else { 200 }
            if (Int64(preview.size) > maxPreview) {
                preview = truncateUtf8(preview, maxPreview) + "…"
            }
            TuiBridge.ensureNewline()
            // 与调用行同名显示（BashPoll 而非 bash_poll），否则同一块里大小写不一
            TuiBridge.toolResult(displayToolName(name), preview, result.isError)
        }
        // 审批链：危险操作需人工确认时，在 TUI 内嵌审批（y/n）
        agent.onApproval = { name, args, reason =>
            TuiBridge.ensureNewline()
            TuiBridge.output(Ansi.fg(Ansi.THEME_WARN) + "⚠ 需人工确认: ${name} " + Ansi.reset() + Ansi.fg(Ansi.THEME_MUTED) + formatToolArgs(name, args) + Ansi.reset())
            // G-B：审批项带 agent 身份——子代理审批的 reason 以 "[task:label] " 开头，
            // 提取 label 存入审批队列（父自身审批无前缀，label 为空）
            var label = ""
            if (reason.startsWith("[task:")) {
                let segs = reason.split("]", -1)
                if (segs.size > 1) {
                    label = segs[0].replace("[task:", "")
                }
            }
            TuiBridge.requestApproval(reason, label)
        }
        agent.onAssistantText = { text =>
            // 回复内容左侧缩进 1 个空格：不贴左边缘，视觉更舒适
            let indentReply = { raw: String =>
                let lines = raw.split("\n", -1)
                var sb = StringBuilder()
                for (i in 0..lines.size) {
                    if (i > 0) {
                        sb.append("\n")
                    }
                    sb.append(" " + lines[i])
                }
                sb.toString()
            }
            if (StreamState.active) {
                // 流式结束：用最终完整文本（已整体修复 mojibake）整体渲染并重绘替换流式段
                let md = MarkdownRender()
                md.setUtf8(tui.isUtf8())  // 表格边框按终端能力降级
                let outW = if (tui.cols() > 4) { tui.cols() - 2 } else { tui.cols() }
                md.setMaxWidth(outW)  // 表格不超终端宽，避免折行错位
                // 普通文本按显示宽度折行（表格/卡片跳过），旧实现超宽行被直接截断
                TuiBridge.endStream(wrapRenderedText(indentReply(md.process(text) + md.finish()), outW))
                StreamState.active = false
            } else {
                // 非流式（旧协议全量返回）：整体渲染 markdown。
                // 全量回复同样是一个消息块，先补块间空行（流式路径已在首个 delta 前补）。
                TuiBridge.sectionGap()
                let md = MarkdownRender()
                md.setUtf8(tui.isUtf8())  // 表格边框按终端能力降级
                let outW = if (tui.cols() > 4) { tui.cols() - 2 } else { tui.cols() }
                md.setMaxWidth(outW)  // 表格不超终端宽，避免折行错位
                // 普通文本按显示宽度折行（表格/卡片跳过），旧实现超宽行被直接截断
                TuiBridge.output(wrapRenderedText(indentReply(md.process(text) + md.finish()), outW))
            }
            // 回复结束后加空行：与下一轮用户输入分隔
            TuiBridge.output("")
        }
        // Tasks 面板：Agent 任务变更时刷新快照
        agent.onTodosChanged = { =>
            tui.updateTasks(agent.getTodos())
        }
        // 压缩状态：状态栏显示 Compacting…（聊天流不再插压缩提示，结束后恢复默认徽章）
        agent.onCompact = { running =>
            tui.setStatus(if (running) { "Compacting…" } else { "" })
        }
        // 回合总结条：Agent.run 结束后渲染统计
        agent.onRunComplete = { s =>
            let rate = s.cacheHitRate()
            // 单复数 + 1 位小数格式化（整数运算避免浮点精度噪声）
            let roundWord = if (s.rounds == 1) { "round" } else { "rounds" }
            let toolWord = if (s.toolCalls == 1) { "tool" } else { "tools" }
            // 耗时：ms → 秒.十分位（42.6s）
            let secInt = s.durationMs / 1000
            let secTenths = (s.durationMs % 1000) / 100
            // tokens 走 cjterm.fmtTokenCount（与实时状态行/思考折叠行同格式：1.2k）
            let tokTotal = s.totalTokens()
            // 格式：─── ✓ 2 rounds · 3 tools · 42.6s · 1.5k tokens · 99% cached ───
            // S7：有子代理时追加全树归账 N agents (x✓ y✗)，低效派生 ⚠N（>0 才显示）
            var stat = "✓ ${s.rounds} ${roundWord} · ${s.toolCalls} ${toolWord} · ${secInt}.${secTenths}s · ${fmtTokenCount(tokTotal)} tokens · ${rate}% cached"
            // 耗时拆分：用户最常问"到底慢在模型还是工具"，总结条直接给答案
            if (s.modelMs + s.toolMs > 0) {
                stat += " · 模型 ${fmtElapsedShort(s.modelMs)} · 工具 ${fmtElapsedShort(s.toolMs)}"
            }
            var okCount: Int64 = 0
            var failCount: Int64 = 0
            for (node in scheduler.snapshot()) {
                match (node.state) {
                    case AgentNodeState.Ok => okCount += 1
                    case AgentNodeState.Failed => failCount += 1
                    case AgentNodeState.Timeout => failCount += 1
                    case AgentNodeState.Cancelled => failCount += 1
                    case AgentNodeState.BudgetExceeded => failCount += 1
                    case _ => ()
                }
            }
            if (okCount + failCount > 0) {
                // 带上限（max_subagents）：与面板标题的两本账同一口径，用户才知道 4 是天花板；
                // 上限 <= 0 表示不限（settings 四键 0 的语义），此时不写 "/max"
                // 文案走 cjterm.fmtAgentLedger：与面板标题的 agents 段同一口径，且可单测
                let agentsHead: String = fmtAgentLedger(okCount + failCount, cjhCfg.maxSubagents)
                stat = stat + " · ${agentsHead} (${okCount}✓ ${failCount}✗)"
                let wasted = scheduler.wastedCount()
                if (wasted > 0) {
                    stat = stat + " · ⚠${wasted} 低效派生"
                }
            }
            // B-2：后台任务存活提示——回合结束了但后台还在跑，必须让用户看见
            //（否则以为任务随回合一起没了，实际进程还在写日志、还占着槽位）
            match (currentBackgroundRegistry()) {
                case Some(bg) =>
                    stat = stat + bgSurvivalSuffix(bg.runningTasks().size)
                case None => ()
            }
            // 整行统一灰色（THEME_MUTED），居中：左右横线等分
            let (_, cols) = TermSize.get()
            let statW = TuiCanvas.displayWidth(stat)
            // 内容总宽 = 左横线 + 1空格 + stat + 1空格 + 右横线
            // 居中：左右横线各 (cols - statW - 2) / 2，余数补到左侧
            let avail = cols - statW - 2  // 去掉两侧空格后剩余给横线
            var leftDash: Int64 = 3
            var rightDash: Int64 = 3
            if (avail > 6) {
                leftDash = avail / 2 + avail % 2  // 余数补左侧，视觉居中
                rightDash = avail / 2
            }
            // 横线按终端能力降级（非 UTF-8 终端 ─ 乱码；TUI 内输出区同屏混排）
            let dash = if (tui.isUtf8()) { "─" } else { "-" }
            var bar = StringBuilder()
            bar.append(Ansi.fg(Ansi.THEME_MUTED))
            var i: Int64 = 0
            while (i < leftDash) {
                bar.append(dash)
                i += 1
            }
            bar.append(" " + stat + " ")
            i = 0
            while (i < rightDash) {
                bar.append(dash)
                i += 1
            }
            bar.append(Ansi.reset())
            TuiBridge.output("")  // 上空行
            TuiBridge.output(bar.toString())
            TuiBridge.output("")  // 下空行
        }

        SessionState.current = curSessionId
        // provider 配置表单提交回调：写回 settings/auth，重建 provider 热切换
        tui.onProviderSubmit = { provider, baseUrl, model, apiKey, protocol =>
            // provider 字段用于预设匹配（空则按 base_url/model 直接写）
            var label = provider
            if (label.size == 0) {
                label = model
            }
            try {
                cjhCfg.saveProvider(baseUrl, model)
                cjhCfg.saveProviderProtocol(protocol)
                if (apiKey.size > 0) {
                    cjhCfg.saveApiKey(apiKey)
                }
                let np = makeProvider(cjhCfg)
                agent.setProvider(np)
                tui.setModel(model)
                tui.appendOutput(Ansi.fg(Ansi.THEME_OK) + "[已切换 provider: ${label}（model=${model}）]" + Ansi.reset())
            } catch (e: Exception) {
                tui.appendOutput(Ansi.fg(Ansi.THEME_ERR) + "[provider 切换失败: ${e}]" + Ansi.reset())
            }
        }
        // 主题确认回调：写回 settings.json 持久化
        tui.onThemeApply = { name =>
            cjhCfg.theme = name
            cjhCfg.saveTheme(name)
        }
        // P0-2：Ctrl+C 中断当前任务（agent 忙时）
        tui.onInterrupt = { =>
            agent.interrupt()
        }
        tui.onSubmit = { input =>
            // slash 命令（对齐 pi：/help /new /resume /quit /model /settings）
            // 归一化后再判前缀：中文输入法可能产出全角斜杠 `／`，或行首带全角空格。
            // 不归一化时这些输入会走下面的 agent.run()，被当成普通消息发给模型。
            let commandInput = normalizeSlashCommand(input)
            if (commandInput.startsWith("/")) {
                handleSlashCommand(commandInput, agent, store, tui, cjhCfg)
                return
            }
            // 异步执行 agent（TUI 主循环持续渲染，避免阻塞）
            // 方案 B：setAgentRunning 锁定输入框提交，执行完自动处理队列下一条
            spawn {
                tui.setAgentRunning(true)
                var summary: RunSummary = RunSummary()
                try {
                    summary = agent.run(input)
                    if (StreamState.active) {
                        tui.appendOutput(Ansi.reset())
                        StreamState.active = false
                    }
                    // 修实测"主窗口没下文"：LLM 调用失败时 runLoop 把错误吞进 summary
                    //（reply="[LLM 调用异常: ...]"、errorCode="run_failed"），TUI 从不渲染
                    // → 用户只看到 [saved ...]，回合无声结束。失败必须可见
                    if (summary.errorCode.size > 0) {
                        TuiBridge.output(Ansi.fg(Ansi.THEME_ERR) +
                            "⚠ 本回合执行失败（${summary.errorCode}）：${summary.errorMessage}" +
                            Ansi.reset())
                    }
                    // 保存会话（含首轮时创建 ID）；恢复的会话覆盖原文件，避免重复历史
                    let usage = sessionUsageOf(summary)
                    if (SessionState.current.size == 0) {
                        SessionState.current = store.saveWithUsage(agent.history(), usage)
                        TuiBridge.status("[saved ${SessionState.current}, --resume ${SessionState.current}]")
                    } else {
                        let _ = store.saveWithIdUsage(SessionState.current, agent.history(), usage)
                    }
                } catch (e: Exception) {
                    TuiBridge.output(Ansi.fg(Ansi.THEME_ERR) + "错误: ${e}" + Ansi.reset())
                }
                // P1-6：会话结束后保存项目记忆（供下次会话注入，Hindsight 式）
                // 独立 try 兜底：summarizeForMemory() 实参求值或落盘若抛异常，绝不允许杀死收尾线程——
                // 否则下面 setAgentRunning(false) 永不执行，TUI 永久卡在忙"Streaming…"态、排队消息永不发送
                // （2026-09-01 僵尸忙态：中文历史摘要 task[0..60] 字节切片在 CJK 中间抛异常，spawn 未捕获异常只杀线程）。
                if (summary.rounds > 0) {
                    try {
                        let memSummary = agent.summarizeForMemory()
                        saveProjectMemory(cjhCfg.memoryDir, memSummary)
                    } catch (e: Exception) {
                        Log.warn("项目记忆保存失败（不影响主流程）: ${e}")
                    }
                }
                // 先关闭 agent 运行态（动态状态栏消失，输出区恢复占满），
                // 再触发 onRunComplete 渲染回合总结条，避免总结条被收缩的输出区挤压
                tui.setAgentRunning(false)
                if (summary.rounds > 0) {
                    agent.onRunComplete(summary)
                }
                // 自动处理队列下一条（如果有）
                // 注意：不在 echo "❯ next"——提交时 inputBox.onSubmit 已回显过，
                // 这里再 echo 会重复（排队消息在入队瞬间已有一条回显）
                // 连续命令一次排空：命令不跑 agent 回合，如果不继续出队，
                // 排在命令后面的普通消息会一直卡在队列里（没有下一次 run 来触发）。
                var drainMore = true
                while (drainMore) {
                    if (let Some(next) <- tui.dequeueInput()) {
                        let commandText = normalizeSlashCommand(next)
                        if (commandText.startsWith("/")) {
                            // 斜杠命令不是对话内容：直接分发执行；
                            // 不能 setAgentRunning(true)（命令不跑 agent 回合，否则忙态永不释放）。
                            tui.onSubmit(next)
                            if (commandText.split(" ", -1)[0] == "/quit") {
                                drainMore = false
                            }
                        } else {
                            // 先置忙再提交：关闭 dequeue→spawn 调度间隙
                            // （否则该窗口提交的消息看到 busy=false 而绕过队列并发执行）
                            tui.setAgentRunning(true)
                            tui.onSubmit(next)
                            drainMore = false
                        }
                    } else {
                        drainMore = false
                    }
                }
            }
        }

        // /resume 交互式选择确认：选中会话后恢复历史
        tui.onSessionResume = { id =>
            let history = store.load(id)
            if (history.size > 0) {
                // 清空当前历史后载入（保留 system），并复位会话级状态
                agent.resetSessionRuntime()
                let cur = agent.history()
                while (cur.size > 1) {
                    cur.remove(cur.size - 1..cur.size)
                }
                agent.loadHistory(history)
                SessionState.current = id
                tui.clearConversation()
                tui.resetSessionUiState()
                tui.appendOutput(Ansi.fg(Ansi.THEME_WARN) + "[resumed ${id} (${history.size} msgs)]" + Ansi.reset())
                let cwdWarn = resumeCwdWarning(store.cwdOf(id), getWorkingDirectory().toString())
                if (cwdWarn.size > 0) {
                    tui.appendOutput(Ansi.fg(Ansi.THEME_WARN) + cwdWarn + Ansi.reset())
                }
            } else {
                tui.appendOutput(Ansi.fg(Ansi.THEME_ERR) + "[会话 ${id} 不存在]" + Ansi.reset())
            }
        }

        mark("TUI ready, entering event loop")
        tui.run()
        mark("TUI exited")
        Stderr.restore()
        return 0
    } catch (e: Exception) {
        Stderr.restore()
        Log.fatal("runTui 启动失败", e)
        eprintln("启动失败: ${e}")
        return 1
    } finally {
        // 兜底：任何退出路径（含异常崩溃）都恢复终端 raw 模式
        // 否则 ECHO 被清，回到 shell 后输入不显示
        if (let Some(t) <- tuiOpt) {
            t.restoreTerminal()
        }
        // 退出清理：回收子进程 + 断开 MCP + 停止日志 sink 协程。
        // 2026-09-03 事故根因之一：退出路径从不关闭 BashSession/MCP，
        // 泄漏约 2 小时的会话 bash + 未回收僵尸；Log sink 协程也持续运行。
        // 各项独立 try/catch，单项失败不阻断其余清理。
        try {
            match (registry.getTool("bash")) {
                case Some(bash: BashTool) => bash.close()
                case _ => ()
            }
        } catch (e: Exception) {
            ()
        }
        try {
            mcpManager.disconnectAll()
        } catch (e: Exception) {
            ()
        }
        // 后台任务回收（B-1）：bash_start 起的进程独立于会话 shell，
        // 不走这一步就是"父进程已退、命令还在跑"的孤儿进程
        try {
            shutdownBackgroundTasks()
        } catch (e: Exception) {
            ()
        }
        try {
            Log.shutdown()
        } catch (e: Exception) {
            ()
        }
    }
}

/**
 * 会话在树中的深度（沿 parent 链向上计数；根=0，防环上限 32）
 */
func depthOf(id: String, store: SessionStore): Int64 {
    var depth: Int64 = 0
    var cur = id
    var guard: Int64 = 0
    while (guard < 32) {
        let p = store.parentOf(cur)
        if (p.size == 0) {
            break
        }
        depth += 1
        cur = p
        guard += 1
    }
    return depth
}

/**
 * 应用 provider 预设：写回 settings（base_url/model）+ 可选 auth（api_key），
 * 重建 provider 热切换。返回是否成功（失败时 TUI 已输出原因）。
 */
func applyProvider(cfg: CjhConfig, agent: Agent, tui: TuiApp, label: String, baseUrl: String, model: String, apiKey: String, protocol: String): Bool {
    try {
        cfg.saveProvider(baseUrl, model)
        if (protocol.size > 0) {
            cfg.saveProviderProtocol(protocol)
        }
        if (apiKey.size > 0) {
            cfg.saveApiKey(apiKey)
        }
        let np = makeProvider(cfg)
        agent.setProvider(np)
        tui.appendOutput(Ansi.fg(Ansi.THEME_OK) + "[已切换 provider: ${label}（model=${cfg.model}）]" + Ansi.reset())
        return true
    } catch (e: Exception) {
        tui.appendOutput(Ansi.fg(Ansi.THEME_ERR) + "[provider 切换失败: ${e}]" + Ansi.reset())
        return false
    }
}

/**
 * 列出已保存的会话（--list 入口）
 */
func listSessions(all: Bool): Int64 {
    let cjhCfg = CjhConfig()
    cjhCfg.ensureDirs()
    // 应用 TUI 主题（settings.json "theme" 字段；默认 omp-dark）
    Theme.apply(cjhCfg.theme)
    let store = SessionStore(cjhCfg.sessionsDir)
    // 默认只看当前工作区；--all 才列出全部（旧会话无 cwd，始终包含）。
    let cwd = getWorkingDirectory().toString()
    let sessions = if (all) { store.list() } else { store.listScoped(cwd, true) }
    if (sessions.size == 0) {
        println("当前工作区暂无会话。运行 cjh 开始新会话，退出后自动保存；cjh --list --all 查看全部。")
        return 0
    }
    let scopeLabel = if (all) { "全部工作区" } else { cwd }
    println("已保存的会话（${sessions.size} 个，${scopeLabel}）：")
    println("--------------------------------")
    for ((id, summary) in sessions) {
        println("  ${id}  |  ${summary}")
    }
    println("--------------------------------")
    println("恢复: cjh --resume <会话ID>")
    return 0
}

/**
 * 构造子代理 registry 视图（方案 §6 / 决策 D2）
 *
 * - G3 深度 1：剥离 task（子代理不得再派子代理，防 fork bomb）
 * - G4 todo 隔离：剥离 todo_write（其回调绑定父 agent，子代理调用会写主会话任务面板）
 * - G2 explore 结构化只读：仅保留 isReadOnly()==true 的工具，写工具物理不可达，
 *   不依赖 system prompt 自觉（bash 本身 isReadOnly()==false，自动被排除）
 * - worker：全量工具（仍受继承的 capability 三域闸门约束）
 *
 * 工具实例与父共享（工具层每调用独立状态，无静态踩踏，见 GlobCallState 等）。
 */
/**
 * 后台任务表：进程内单例（一次只有一个入口在跑，故各入口共用一份）。
 *
 * 放静态变量而非逐入口传递的理由：进程退出前要统一 killAll 回收子进程，
 * 单例让 main() 的收尾一处就能兜住——漏掉一处就是孤儿进程。
 */
var bgTaskRegistry: ?BackgroundTaskRegistry = None

/**
 * 注册 bash 后台三件套（B-1）：bash_start / bash_poll / bash_kill。
 *
 * 三件套必须共享同一个 BackgroundTaskRegistry——槽位、字节游标、任务 ID 全在它里面，
 * 拆成多个实例会让 bash_poll 找不到 bash_start 起的任务。
 */
func registerBackgroundTools(registry: ToolRegistry, cfg: CjhConfig): Unit {
    let bg = BackgroundTaskRegistry(BgTaskConfig(cfg.maxBackgroundTasks,
        cfg.backgroundTaskTimeoutMs, cfg.backgroundOutputMaxKb, cfg.backgroundPollMaxChars))
    bgTaskRegistry = Some(bg)
    // 同一份表登记为进程级"当前表"：Web 的 `BgTaskBroadcaster` 与 TUI 面板各自订阅
    // bg_task 事件（两个入口互斥，一次只跑其中一个；CLI/JSON 模式不订阅）
    setCurrentBackgroundRegistry(bg)
    registry.register(BashStartTool(bg))
    registry.register(BashPollTool(bg))
    registry.register(BashKillTool(bg))
}

/**
 * 回合总结条的后台任务存活后缀（B-2）
 *
 * 抽成纯函数便于断言文案：0 个返回空串（不污染总结条），>0 才追加。
 */
func bgSurvivalSuffix(n: Int64): String {
    if (n <= 0) {
        return ""
    }
    return " · ${n} 个后台任务仍在跑"
}

/** 进程退出前回收后台任务：不回收就是孤儿进程（父进程没了，命令还在跑） */
func shutdownBackgroundTasks(): Unit {
    match (bgTaskRegistry) {
        case Some(bg) =>
            // issue #21：先收割已退出的任务终态，再杀仍在运行的。
            // 无头模式没有 TUI/Web 的持续收割节拍，任务自然结束后状态仍停在 running，
            // 直接 killAll 会把已完成任务误杀为"被取消"，输出与退出码丢失。
            bg.harvestAll()
            let n = bg.killAll()
            if (n > 0) {
                Log.warn("[bg] 退出前结束 ${n} 个后台任务")
            }
        case None => ()
    }
}

func buildSubagentRegistry(parent: ToolRegistry, subagentType: String): ToolRegistry {
    let reg = ToolRegistry()
    for (spec in parent.specs()) {
        if (spec.name == "task" || spec.name == "todo_write") {
            continue
        }
        // 后台任务三件套不下放子代理：槽位是进程级资源，子代理生命周期短（5 轮/墙钟预算），
        // 让它抓槽位会把主代理的并发额度占死；回收也由主代理退出时统一兜底
        if (spec.name == "bash_start" || spec.name == "bash_poll" || spec.name == "bash_kill") {
            continue
        }
        if (subagentType == "explore" && !parent.isReadOnly(spec.name)) {
            continue
        }
        match (parent.getTool(spec.name)) {
            case Some(t) => reg.register(t)
            case None => ()
        }
    }
    return reg
}

/**
 * 构造子代理 AgentConfig（方案 §6）
 *
 * - G1 capability 继承：直接复用父 Capability 实例——三域白名单/审批链与父一致，
 *   保证"子权限 ⊆ 父权限"（此前两参构造默认宽松，父开严格审批子代理却畅通无阻）
 * - 子代理短生命周期（maxIterations=5）：关闭 compaction（条数/token 阈值均 0），
 *   避免后台摘要线程与 5 轮快跑竞争
 * - G6 落盘隔离：spillDir 继承，sessionId 追加 /sub-<type> 段——落盘路径
 *   spillDir/<sid>/sub-<type>/<toolCallId>.txt（writeSpill 递归建目录，天然生效）
 */
func buildSubagentConfig(parent: AgentConfig, subagentType: String, maxIterations: Int64): AgentConfig {
    let subSession = parent.sessionId + "/sub-" + subagentType
    let cfg = AgentConfig(buildSubagentPrompt(subagentType, maxIterations), maxIterations, parent.capability,
        0, 0, 6, parent.toolResultMaxChars, parent.spillDir, subSession)
    // 无人值守策略随父回合：子代理否则会在同一任务里突然卡在审批上
    cfg.unattendedApproveTests = parent.unattendedApproveTests
    return cfg
}

/**
 * S2：子代理 provider 工厂——每次派生新建实例。
 * OpenAiProvider.currentTransport 是单槽，父/子共享同一实例时，
 * 任一 agent 的 abort() 会关到"最后注册"的那条连接（评审 P0-2）。
 * mock 模式沿用同一构造路径（MockProvider 无连接，无串台问题）。
 */
func makeSubagentProvider(cjhCfg: CjhConfig, subagentType: String): LlmProvider {
    if ((readEnv("CJH_MOCK") ?? "") == "1") {
        return MockProvider(tmpPath("cjh_verify.txt"))
    }
    // explore 只读调查通常轮次多、任务简单：配了 explore_* 就走快模型。
    // worker 可写、要扛复杂改动，继续用主模型，避免省小钱把活做废。
    if (subagentType == "explore") {
        match (exploreProviderConfig(cjhCfg)) {
            case Some((model, base, key)) =>
                return makeProviderFor(cjhCfg, model, base, key, false, false)
            case None => ()
        }
    }
    // 复核 E：warmup=false——实例用完即弃（finally abort()），预热连接纯开销
    return makeProvider(cjhCfg, false)
}

/**
 * explore 子代理的模型/端点/密钥选择（未配置返回 None，复用主 provider）。
 *
 * 字段分开配置是为了避免"摘要模型不支持 tool_call"被误用于 explore：
 * explore 必须能读文件/搜索，光会总结的模型一调工具就废。
 */
func exploreProviderConfig(cjhCfg: CjhConfig): Option<(String, String, String)> {
    if (cjhCfg.exploreModel.size == 0 && cjhCfg.exploreBaseUrl.size == 0 &&
        cjhCfg.exploreApiKey.size == 0) {
        return None
    }
    let model = if (cjhCfg.exploreModel.size > 0) { cjhCfg.exploreModel } else { cjhCfg.model }
    let base = if (cjhCfg.exploreBaseUrl.size > 0) { cjhCfg.exploreBaseUrl } else { cjhCfg.baseUrl }
    let key = if (cjhCfg.exploreApiKey.size > 0) { cjhCfg.exploreApiKey } else { cjhCfg.apiKey }
    return Some((model, base, key))
}

/** 子代理迭代上限：explore 可配（默认 8），worker 保持 5 轮。 */
func subagentMaxIterations(cjhCfg: CjhConfig, subagentType: String): Int64 {
    if (subagentType == "explore" && cjhCfg.exploreMaxIterations > 0) {
        return cjhCfg.exploreMaxIterations
    }
    return 5
}

/** 子代理实际模型名（只用于 task 结果头，便于定位路由问题）。 */
func subagentModelLabel(cjhCfg: CjhConfig, subagentType: String): String {
    if (subagentType == "explore") {
        match (exploreProviderConfig(cjhCfg)) {
            case Some((model, _, _)) => return model
            case None => ()
        }
    }
    return cjhCfg.model
}

/**
 * 派发子代理执行独立任务（方案定稿 §5-§7）
 *
 * 创建一个临时 Agent，跑一轮独立对话，返回结构化结果：
 * - 上下文隔离：子代理有独立 messages 历史，父历史一个字节不给（比 fork-COW 更彻底）；
 *   上下文经"简报 ↓"显式传递 = 子任务 prompt + 父会话上下文块（触碰文件表 + 摘要，决策 D1）
 * - 权限单调：capability 继承父实例 + registry 视图收窄（explore 只读 / 深度 1 / 剥离 todo_write）
 * - 审批传播（G5）：子代理触发审批经父通道，reason 打 [task:description] 前缀，
 *   TUI 弹窗 / WS approval_request 的 reason 字段都会展示，协议零变更
 * - 中断传播：登记到父 → 跑 → finally 注销；父 interrupt() 时子代理同置中断（cancelled 出口）
 * - 结构化出口：status = ok / failed（errorCode 非空或执行异常）/ cancelled（父中断传播）
 *
 * @param provider 父 Agent 的 provider（复用连接）
 * @param parentRegistry 父 Agent 的工具注册表（构造子视图的来源）
 * @param parent 父 Agent 实例（taskBriefContext 简报来源 + 审批/中断传播目标）
 * @param parentConfig 父 Agent 的配置（capability/spillDir/sessionId 继承）
 * @param description 任务标签（审批 reason 前缀 [task:description] 用）
 * @param prompt 子任务指令
 * @param subagentType "explore"（只读）或 "worker"（可写）
 */
func spawnSubagent(provider: LlmProvider, parentRegistry: ToolRegistry, parent: Agent,
    parentConfig: AgentConfig, description: String, prompt: String, subagentType: String,
    scope: ArrayList<String>, maxIterations: Int64, modelLabel: String): TaskSpawnResult {
    // S4 边界闸门：配额满 → 结构化 budget_exceeded（文案告诉模型改策略）；
    // 并发名额满则排队（排队中父中断 → cancelled，排队超过墙钟 → timeout）
    var slotAcquired = false
    let spawnStarted = DateTime.now()
    let timeoutMs: Int64 = match (parent.subagentScheduler) {
        case Some(s) => s.timeoutMs
        case None => 0
    }
    match (parent.subagentScheduler) {
        case Some(sched) =>
            // 原子闸门：判定+计数+token 预占同锁；并发派发不会在第一批回来前
            // 把预算全部放行。排队也计入同一个墙钟 deadline。
            let admitted = sched.admitSpawn({ => parent.isInterrupted() }, timeoutMs)
            if (admitted == "budget") {
                return TaskSpawnResult(
                    "子代理配额已满（本回合派生上限或 token 预算用尽）。请直接处理本任务，勿再派发。",
                    0, 0, 0, "budget_exceeded")
            }
            if (admitted == "interrupted") {
                return TaskSpawnResult("子代理排队等待并发名额时被中断", 0, 0, 0, "cancelled")
            }
            if (admitted == "timeout") {
                return TaskSpawnResult(
                    "子代理排队等待并发名额超时（${timeoutMs}ms），未起跑", 0, 0, 0, "timeout")
            }
            slotAcquired = true
        case None => ()
    }
    // 排队已耗掉一部分墙钟：子代理本体只能用剩余时间，避免总耗时翻倍
    var runTimeoutMs = timeoutMs
    if (timeoutMs > 0) {
        let used = (DateTime.now() - spawnStarted).toMilliseconds()
        runTimeoutMs = timeoutMs - used
        if (runTimeoutMs <= 0) {
            if (slotAcquired) {
                match (parent.subagentScheduler) {
                    case Some(sched) =>
                        sched.release()
                        sched.abandonAdmission()
                    case None => ()
                }
            }
            return TaskSpawnResult("子代理排队耗尽墙钟（${timeoutMs}ms），未起跑", 0, 0, 0, "timeout")
        }
    }
    // D1 简报：子任务指令 + 父会话上下文块（taskBriefContext 内部限长 ~1500 字符）
    let brief = prompt + "\n\n" + parent.taskBriefContext()

    let subRegistry = buildSubagentRegistry(parentRegistry, subagentType)
    let subConfig = buildSubagentConfig(parentConfig, subagentType, maxIterations)
    // S6：task scope → 子代理写域（AND 收窄；explore 只读不受影响）
    subConfig.writeScope = scope
    let subAgent = Agent(provider, subRegistry, subConfig)

    // G5 审批传播：子审批经父通道，reason 加前缀（工具名/参数原样透传，客户端无需改版）
    // G-B：审批等待期间面板"当前工具"列显示 等待审批（审批返回后恢复工具名）
    let parentApproval = parent.onApproval
    subAgent.onApproval = { toolName, args, reason =>
        match (parent.subagentScheduler) {
            case Some(s) => s.markTool(subAgent.agentId, "等待审批")
            case None => ()
        }
        let approved = parentApproval(toolName, args, "[task:${description}] ${reason}")
        match (parent.subagentScheduler) {
            case Some(s) => s.markTool(subAgent.agentId, toolName)
            case None => ()
        }
        approved
    }

    // S3b 调度器接线：节点登记 + 当前工具转发 + 行事件上抛（焦点转发由 UI 决定去留）
    match (parent.subagentScheduler) {
        case Some(sched) =>
            let node = AgentNode(subAgent.agentId, parent.agentId, description, subagentType)
            node.state = AgentNodeState.Running
            sched.register(node)
            subAgent.onToolStart = { name, args =>
                sched.markTool(subAgent.agentId, name)
                parent.onSubagentEvent(subAgent.agentId, "tool_start", "▶ ${name}")
                parent.onSubagentTool(SubagentToolEvent(subAgent.agentId, description,
                    "tool_start", name, args, "", false, None))
            }
            subAgent.onToolResult = { name, result =>
                parent.onSubagentEvent(subAgent.agentId, "tool_result", "↳ ${name}")
                parent.onSubagentTool(SubagentToolEvent(subAgent.agentId, description,
                    "tool_result", name, JsonObject(), result.content, result.isError, result.diff))
            }
            // 轮次/用量刷新（修实测卡死）：挂 onRoundTick——每轮一次、provider 无关。
            // 不能挂 onTokenEstimate：anthropic 每 SSE chunk 回调一次，长流式下每秒成百次
            // 锁+快照拷贝+全帧置脏，主循环被淹没（界面静止、输入无响应——用户实测复现）
            subAgent.onRoundTick = { rounds, p, c, _ =>
                sched.markRoundUsage(subAgent.agentId, rounds, p, c)
            }
        case None => ()
    }

    // 终态回写所需（finally 统一落齐；异常路径 Failed + 零归账）
    var finState = AgentNodeState.Failed
    var finIterations: Int64 = 0
    var finPrompt: Int64 = 0
    var finCompletion: Int64 = 0

    // 中断传播：登记 → 跑 → finally 注销（异常路径也注销，防登记表泄漏）
    parent.registerChild(subAgent)
    // 错峰派发：并发起跑按 staggerMs 间隔错开，摊平 provider 请求洪峰
    //（修实测"5 路并发派发撞限流全灭"；顺序派发时自动等 0，无额外开销）
    match (parent.subagentScheduler) {
        case Some(s) => s.staggerGate()
        case None => ()
    }
    try {
        let summary = runSubagentWithTimeout(subAgent, brief, runTimeoutMs)
        var status = "ok"
        finState = AgentNodeState.Ok
        if (summary.errorCode.size > 0) {
            status = "failed"
            finState = AgentNodeState.Failed
        }
        // 中断出口：runLoop 中断分支固定以 "[已中断" 开头返回（含请求期/流式中断）
        if (summary.reply.contains("[已中断")) {
            status = "cancelled"
            finState = AgentNodeState.Cancelled
        }
        finIterations = summary.rounds
        finPrompt = summary.promptTokens
        finCompletion = summary.completionTokens
        var resultText = extractSubagentResult(subAgent)
        if (status == "failed") {
            // 子代理失败时 provider 的 errorCode/errorMessage 才是根因；只回最后一条
            // assistant 文本（常见是空态或半截思考）会让父代理误判为"子代理没干活"。
            resultText = subagentFailureText(summary.errorCode, summary.errorMessage, resultText)
        } else if (summary.rounds <= 1 && resultText.toRuneArray().size < 200) {
            // S5(c) 事后纠偏（比说教有效）：仅成功且结论稀薄的派生才提示外包不划算。
            // 失败/中断的短文本不是"低效完成"，加路由提示只会掩盖根因。
            resultText = resultText +
                "\n[路由提示] 该子任务 ${summary.rounds} 轮完成、结论 ${resultText.toRuneArray().size} 字符；" +
                "此类任务下次请直接处理（单次派生固定开销约 3–5k token：子代理 system prompt + 全量工具 schema）"
            // S7：低效派生归账（总结条 ⚠N）
            match (parent.subagentScheduler) {
                case Some(sched) => sched.addWasted()
                case None => ()
            }
        }
        let result = TaskSpawnResult(resultText, summary.rounds,
            summary.promptTokens, summary.completionTokens, status)
        result.model = modelLabel
        // S7：触碰文件导出（子代理自己 recordTouchedPaths 的结果）
        result.filesTouched = subAgent.getTouchedFiles()
        // S7：完整过程转录落盘（回父上下文的是结论，过程在盘上可回看）
        result.transcriptPath = writeSubagentTranscript(subConfig, subAgent, description, status)
        return result
    } catch (e: SubagentTimeoutException) {
        // S4：墙钟超时 → 结构化 timeout（父按失败矩阵"中断并回收引用"处理）
        // S3 复核 #8：按方案C §6 回父文本要点"超时，已产出部分：<最后文本>"——
        // 此前只回一句"已超时"，父拿不到子代理已经做出来的半截结论，等于白烧 token
        finState = AgentNodeState.Timeout
        finIterations = subAgent.currentRounds()
        var timeoutText = "子代理超时（${timeoutMs}ms 未完成），已中断并回收引用"
        // 读已产出文本：超时是"放弃引用"（仓颉线程无法 safe kill），子代理线程可能仍在
        // 往 messages 里写——读失败就只回超时，不因归账把父回合再拖崩
        var partial = ""
        try {
            let p = extractSubagentResult(subAgent)
            if (p != "(子代理未产生回复文本)") {
                partial = p
            }
        } catch (ex: Exception) {
            Log.warn("超时子代理的过程文本读取失败（不影响父回合）: ${ex}")
        }
        if (partial.size > 0) {
            timeoutText = timeoutText + "，已产出部分：\n" + truncateUtf8(partial, 800)
        }
        return TaskSpawnResult(timeoutText, finIterations, 0, 0, "timeout")
    } catch (e: Exception) {
        // 仓颉 spawn 内未捕获异常退出码为 0 的已知坑（方案 §10 风险4）：
        // 子代理线程必须 try/catch 全包，失败转结构化 failed 而非静默
        return TaskSpawnResult("子代理执行异常: ${e}", 0, 0, 0, "failed")
    } finally {
        // S3b：终态回写面板 + token 归账（异常路径 Failed/0）
        match (parent.subagentScheduler) {
            case Some(sched) =>
                sched.finish(subAgent.agentId, finState, finIterations, finPrompt, finCompletion)
                sched.settleAdmission(finPrompt + finCompletion)
            case None => ()
        }
        // S4：释放并发名额（闸门通过后才持有）
        if (slotAcquired) {
            match (parent.subagentScheduler) {
                case Some(sched) => sched.release()
                case None => ()
            }
        }
        // 复核 E：子代理 provider 是每次派生新建的实例，收尾必须 abort() 关掉
        // 池化 keep-alive 连接（同时关 current+pooled），否则每次派生泄漏 1 个 fd
        provider.abort()
        parent.unregisterChild(subAgent)
    }
}

/**
 * S7：子代理完整过程转录落盘（markdown）。
 * 路径 = spillDir/<subSessionId>/transcript-<agentId>.md；spillDir 为空（测试/未配置）跳过。
 * 转录失败不影响主流程（返回 ""）。
 */
func writeSubagentTranscript(subConfig: AgentConfig, subAgent: Agent,
    description: String, status: String): String {
    if (subConfig.spillDir.size == 0) {
        return ""
    }
    let dir = subConfig.spillDir + "/" + subConfig.sessionId
    let path = dir + "/transcript-" + subAgent.agentId.toString() + ".md"
    try {
        if (!exists(dir)) {
            Directory.create(dir, recursive: true)
        }
        var sb = StringBuilder()
        sb.append("# task ${description} (${subConfig.sessionId})\n\n")
        sb.append("- status: ${status}\n\n")
        for (m in subAgent.getMessages()) {
            sb.append("## ${m.role}\n\n${m.content}\n\n")
        }
        File.writeTo(path, sb.toString().toArray())
        // 返回路径统一 `/` 风格：spillDir 在 Windows 是 `\`，直接拼接会得到 `C:\x/y/z.md`
        // 这类混排路径；工具输出统一正斜杠，模型复用与断言都稳定
        return path.replace("\\", "/")
    } catch (e: Exception) {
        Log.warn("子代理转录落盘失败（不影响主流程）: ${e}")
        return ""
    }
}

/**
 * S4：带墙钟超时的子代理运行（仓颉线程无法 safe kill：超时=置中断 + 5s 宽限 + 放弃引用）。
 * 超时抛 SubagentTimeoutException（调用方映射 status=timeout）；timeoutMs<=0 内联直跑（现状路径）。
 */
func runSubagentWithTimeout(agent: Agent, brief: String, timeoutMs: Int64): RunSummary {
    if (timeoutMs <= 0) {
        return agent.run(brief)
    }
    // 仓颉 lambda 不能捕获可变局部变量：ArrayList 包装哨兵。
    // 主线程与 runner 线程会同时读写这两个列表，必须加锁；否则 size 读取与 add
    // 并发是数据竞争（CJK 调度下可能读到半更新状态，且无 happens-before 保证）。
    let doneLock = Mutex()
    let out = ArrayList<RunSummary>()
    let errs = ArrayList<Exception>()
    let runner = spawn {
        try {
            let r = agent.run(brief)
            doneLock.lock()
            try {
                out.add(r)
            } finally {
                doneLock.unlock()
            }
        } catch (e: Exception) {
            doneLock.lock()
            try {
                errs.add(e)
            } finally {
                doneLock.unlock()
            }
        }
    }
    let isDone = { =>
        doneLock.lock()
        try {
            out.size > 0 || errs.size > 0
        } finally {
            doneLock.unlock()
        }
    }
    var elapsed: Int64 = 0
    while (!isDone() && elapsed < timeoutMs) {
        sleep(Duration.millisecond * 25)
        elapsed += 25
    }
    if (!isDone()) {
        // 超时：先放弃（关闭新工具副作用），再中断（尽快退出），等 5s 宽限后放弃引用。
        // 顺序不能反：interrupt 会让 runLoop 退出，但若线程正卡在工具边界，
        // 先置 abandon 才能保证它醒来后不会再执行下一个写工具。
        agent.abandon()
        agent.interrupt()
        var grace: Int64 = 0
        while (!isDone() && grace < 5000) {
            sleep(Duration.millisecond * 50)
            grace += 50
        }
        throw SubagentTimeoutException("子代理运行超时（${timeoutMs}ms）")
    }
    // 完成后在锁内取结果（异常路径与正常路径只会有一条）
    doneLock.lock()
    var failure: Option<Exception> = None
    var result: Option<RunSummary> = None
    try {
        if (errs.size > 0) {
            failure = Some(errs[0])
        } else if (out.size > 0) {
            result = Some(out[0])
        }
    } finally {
        doneLock.unlock()
    }
    match (failure) {
        case Some(e) => throw e  // 保持原异常路径（failed 出口）
        case None => ()
    }
    match (result) {
        case Some(r) => return r
        case None => throw SubagentTimeoutException("子代理未返回结果（${timeoutMs}ms）")
    }
}

/**
 * 构造子代理 system prompt
 *
 * explore: 只读调查，不修改文件，汇报发现
 * worker: 可以修改文件，完成任务后汇报
 */
func buildSubagentPrompt(subagentType: String, maxIterations: Int64): String {
    var sb = StringBuilder()
    sb.append("你是一个专门执行独立任务的子代理.\n\n")
    match (subagentType) {
        case "explore" =>
            sb.append("你的职责是只读调查. 你可以:\n")
            sb.append("- 读取文件 (read_file, glob, grep, list_dir)\n")
            sb.append("- 搜索代码与知识库 (ast_grep, cangjie_ref 等只读工具)\n\n")
            sb.append("你不能:\n")
            sb.append("- 修改任何文件 (写文件工具不在你的工具列表里)\n")
            sb.append("- 执行命令 (bash 不在你的工具列表里)\n\n")
            sb.append("完成后汇报你的发现, 不要做任何修改.\n")
        case "worker" =>
            sb.append("你的职责是完成指定任务. 你可以:\n")
            sb.append("- 读取和修改文件\n")
            sb.append("- 执行命令\n")
            sb.append("- 使用提供的全部工具 (不含 task 派发与任务列表管理)\n\n")
            sb.append("完成任务后汇报你做了什么.\n")
        case _ =>
            sb.append("完成指定任务并汇报结果.\n")
    }
    sb.append("\n注意:\n")
    sb.append("- 你有独立的对话历史, 看不到主会话的上下文\n")
    sb.append("- 任务简报末尾附有父会话上下文块 (触碰文件表+摘要), 优先利用它精准定位, 避免重复大面积探索\n")
    sb.append("- 最多 ${maxIterations} 次迭代, 高效完成任务\n")
    sb.append("- 不要请求用户确认, 自主决策\n")
    return sb.toString()
}

/**
 * 提取子代理的最终回复文本
 *
 * 子代理 run 后，messages 里最后一条 assistant 消息就是最终回复。
 */
func extractSubagentResult(subAgent: Agent): String {
    let msgs = subAgent.getMessages()
    var i = msgs.size - 1
    while (i >= 0) {
        let m = msgs[i]
        if (m.role == "assistant" && m.content.size > 0) {
            return m.content
        }
        i -= 1
    }
    return "(子代理未产生回复文本)"
}

/**
 * 子代理失败结果：把错误码/错误信息放在父代理能看见的第一行。
 *
 * 旧实现只看最后一条 assistant 文本，provider 抛错时该文本往往是空态或半截思考，
 * 父代理拿不到 HTTP 500 / 401 / 超时等根因，只能重试或误判任务需求。
 */
func subagentFailureText(code: String, message: String, partial: String): String {
    let trimmedCode = code.trimAscii()
    let trimmedMsg = message.trimAscii()
    let head = if (trimmedCode.size == 0) {
        "子代理执行失败"
    } else if (trimmedMsg.size == 0) {
        "子代理执行失败（${trimmedCode}）"
    } else {
        "子代理执行失败（${trimmedCode}）：${truncateUtf8(trimmedMsg, 800)}"
    }
    if (partial.size == 0 || partial == "(子代理未产生回复文本)") {
        return head
    }
    return head + "\n已产出部分：\n" + truncateUtf8(partial, 800)
}

/**
 * capability 静默宽松提示：配置了 capability 段、却没开 enabled 时提醒一次。
 *
 * 只消音、不改语义——capability 段默认宽松是刻意的（见 libs/cjcfg/src/capability.cj
 * 的 silentPermissiveHint 注释与 commit 4c56f55：曾默认严格，用户配了 capability 段后
 * bash 被拒而投诉）。以往这种情况完全无反馈，规则配了却不生效。
 */
func capabilityNoticeMarkerPath(configDir: String): String {
    return configDir + "/.capability-notice-shown"
}

/** 用户实测：capability 段配好后每次启动都提示，属于噪音。按配置目录只提示一次。 */
func shouldShowCapabilityNotice(configDir: String): Bool {
    return !exists(capabilityNoticeMarkerPath(configDir))
}

func markCapabilityNoticeShown(configDir: String): Unit {
    try {
        // Directory.create 不幂等：已存在会抛异常，必须先判断
        if (!exists(configDir)) {
            Directory.create(configDir, recursive: true)
        }
        File.writeTo(capabilityNoticeMarkerPath(configDir), "shown\n".toArray())
    } catch (e: Exception) {
        // 只读/无权限时宁可下次再提示，也不能让启动失败
    }
}

private func warnCapabilityOnce(cfg: CjhConfig, toStderr: Bool): Unit {
    match (cfg.capability.silentPermissiveHint()) {
        case Some(msg) =>
            if (shouldShowCapabilityNotice(cfg.configDir)) {
                let text = msg + "\n[cjh] 此提示只显示一次；如需重新查看，删除 " +
                    capabilityNoticeMarkerPath(cfg.configDir)
                if (toStderr) {
                    eprintln(text)
                } else {
                    println(text)
                }
                markCapabilityNoticeShown(cfg.configDir)
            }
        case None => ()
    }
}

func warnCapabilitySilent(cfg: CjhConfig): Unit {
    warnCapabilityOnce(cfg, false)
}

/** 同 warnCapabilitySilent，但写 stderr——无头 JSON 模式的 stdout 必须干净。 */
func warnCapabilitySilentErr(cfg: CjhConfig): Unit {
    warnCapabilityOnce(cfg, true)
}
