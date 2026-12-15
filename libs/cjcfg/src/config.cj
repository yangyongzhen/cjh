package cjcfg

import std.fs.*
import stdx.encoding.json.*
import std.collection.*
import cjutil.*

/**
 * 模型条目（settings.json models 数组项；对齐 pi models.json 的轻量版）
 */
public class ModelEntry {
    public var id: String = ""          // 模型 ID（传给 API）
    public var name: String = ""        // 显示名（可空，默认用 id）
    public var baseUrl: String = ""     // 端点（可空，用全局 base_url）
    public var apiKey: String = ""      // 该模型的 key（可空，用全局 api_key）
    public var temperature: Float64 = 0.7
    public var maxTokens: Int64 = 16384
}

/**
 * MCP 服务器配置（settings.json "mcp_servers" 段）
 *
 * 支持两种传输：
 *   - stdio：启动子进程，JSON-RPC over stdin/stdout（MUST 支持）
 *   - http ：远程服务器，Streamable HTTP（POST JSON-RPC，无状态）
 *
 * stdio 配置示例：
 *   "filesystem": {
 *     "transport": "stdio",
 *     "command": "npx",
 *     "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
 *   }
 */
public class McpServerConfig {
    public let name: String               // 服务器名（唯一标识）
    public var transport: String = "stdio" // "stdio" | "http"
    public var command: String = ""        // stdio：可执行命令
    public var args: ArrayList<String> = ArrayList<String>()  // stdio：命令参数
    public var url: String = ""            // http：服务器 URL
    public var env: HashMap<String, String> = HashMap<String, String>()  // 子进程环境变量

    public init(name: String) {
        this.name = name
    }
}

/**
 * 解析配置目录：CJH_CONFIG_DIR 非空才覆盖，空白串按未设置处理。
 *
 * 空串直接参与拼接会得到 `settingsPath="/settings.json"`、`configDir=""`，
 * 后续 `ensureDirs()` 对空路径 `Directory.create` 直接抛异常（用户实测
 * `CJH_CONFIG_DIR= cjh ...` 启动即崩）。抽成纯函数，边界可单测。
 */
public func resolveConfigDir(overrideValue: Option<String>, home: String, sep: String): String {
    match (overrideValue) {
        case Some(raw) =>
            let trimmed = raw.trimAscii()
            if (trimmed.size > 0) {
                return trimmed
            }
        case None => ()
    }
    return home + sep + ".cjh"
}

/**
 * 配置系统（对标成熟 agent 的配置目录设计）
 *
 * 目录结构（~/.cjh/，可用 CJH_CONFIG_DIR 覆盖）：
 *   settings.json    # 主配置：模型/端点/行为
 *   auth.json        # 凭据：API keys（文件权限 600）
 *   sessions/        # 会话历史（JSON）
 *   tools/           # 自定义工具（预留）
 *
 * 优先级（高→低）：环境变量 > auth.json/settings.json > 内置默认
 */
public class CjhConfig {
    // 配置目录
    public let configDir: String
    public let settingsPath: String
    public let authPath: String
    public let sessionsDir: String
    // 技能目录（~/.cjh/skills/<name>.md，按需加载注入 system prompt）
    public let skillsDir: String
    // 仓颉知识层语料目录（~/.cjh/cangjie-ref：安装脚本投影的 Markdown 全文，
    // 进场技能入口只常驻描述 + 绝对路径；本目录由 cangjie_ref 工具按需检索）
    public let cangjieRefDir: String

    // 配置值
    public var baseUrl: String = "https://api.openai.com/v1/chat/completions"
    public var model: String = "gpt-4o-mini"
    public var apiKey: String = ""
    // apiKey 是否由 Web 配置页显式设置（决定 saveAll 是否写进 auth.json）。
    // 直接赋值（加载 auth.json / 环境变量注入）不置位——避免把 env 里的 Key 顺手落盘。
    private var apiKeyPersistPending: Bool = false
    public var maxIterations: Int64 = 100
    // S4 子代理边界（方案C D9 默认值；0 = 对应项不限）
    public var maxSubagents: Int64 = 4            // 并发上限（超出排队）
    public var maxTasksPerTurn: Int64 = 6         // 每回合派生上限
    public var subagentTokenBudget: Int64 = 200000  // 子代理回合 token 预算
    public var subagentTimeoutMs: Int64 = 300000  // 子代理墙钟超时（G-A TUI 审批超时同源）
    // S5 路由模式：auto（判定表自主）/ on / off（task 派发物理关闭；运行时 /parallel 切换）
    public var subagentMode: String = "auto"
    // 后台任务（B-1 bash_start/poll/kill）：槽位满直接拒绝，不排队
    public var maxBackgroundTasks: Int64 = 8            // 并发后台任务上限
    public var backgroundTaskTimeoutMs: Int64 = 1800000 // 单任务墙钟上限（30 分钟；0=不限）
    public var backgroundOutputMaxKb: Int64 = 256       // 单任务输出落盘上限（KB）
    public var backgroundPollMaxChars: Int64 = 6000     // 单次 poll 交付上限（字节）
    public var systemPrompt: String = ""
    // 发给模型的工具 schema loadout；all 保持兼容，chat/read/code 用于降低输入开销。
    public var toolProfile: String = "all"
    // 采样参数（对齐 pi：/settings 可调）
    public var temperature: Float64 = 0.7
    public var maxTokens: Int64 = 16384
    // reasoning effort（P1a）：""=未配置（不发参数，维持现状）；off/low/medium/high。
    // openai 协议 → 请求体 reasoning_effort；anthropic 协议 → thinking budget 映射（off=不发，
    // low=1024/medium=4096/high=8192）；不支持的 provider 静默忽略。
    public var reasoningEffort: String = ""
    // Anthropic 提示词缓存（settings.json "prompt_cache"；默认 true）。
    // OpenAI/DeepSeek 自动缓存无需该开关；部分第三方 Anthropic 兼容代理会拒绝
    // cache_control/system 数组，可显式置 false 退回旧请求形状。
    public var promptCache: Bool = true
    // 可选模型列表（settings.json "models": [...]；/model 可切换）
    public var models: ArrayList<ModelEntry> = ArrayList<ModelEntry>()
    // 接入协议（settings.json "provider_protocol"；""=自动按 CJH_PROVIDER/env 现有逻辑）：
    //   "openai"=OpenAI 兼容 / "anthropic"=Anthropic Messages / "gemini"=预留（暂未实现）
    // 用于聚合/自定义端点（custom provider）选择接入协议
    public var providerProtocol: String = ""
    // 摘要/子代理专用快模型（P1-5 模型路由）：compaction 摘要、explore 子代理走快模型，
    // 主对话用强模型。三项全空 = 复用主 provider。
    public var summaryModel: String = ""
    public var summaryBaseUrl: String = ""
    public var summaryApiKey: String = ""
    // explore 子代理专用模型（只读调查通常轮次多、任务简单）：与 summary 分开配置，
    // 避免把不支持 tool_call 的摘要模型误用于 explore。三项全空 = 复用主 provider。
    // explore 模型必须支持 tool_call（read_file/grep/list_dir/glob）。
    public var exploreModel: String = ""
    public var exploreBaseUrl: String = ""
    public var exploreApiKey: String = ""
    // explore 子代理迭代上限：只读调查常在 6-8 轮才收敛，5 轮会逼它交半成品。
    public var exploreMaxIterations: Int64 = 8
    // 备用 API key（P1-5 429 fallback）：401/429/5xx 时轮换重试。
    // settings.json "fallback_api_keys": [...] 或 env CJH_FALLBACK_KEYS="k2,k3" 逗号分隔。
    public var fallbackApiKeys: ArrayList<String> = ArrayList<String>()
    // 三域 capability 安全模型（settings.json "capability": {...}；未配置=宽松模式）
    public var capability: Capability = Capability.fromJson(None)
    // Compaction：消息条数超阈值触发 LLM 摘要压缩早期历史（0=禁用，对齐 pi 自动摘要）
    public var compactThreshold: Int64 = 30
    // Compaction token 阈值：估算 prompt token 超过该值也触发压缩（0=禁用）
    // 消息条数阈值对长 tool_result 不敏感，token 估算兜底避免 prompt 膨胀。
    // 64000：系统提示词 + 工具 schema + AGENTS/技能/记忆已占数 K token，8000 会在
    // 短任务里频繁压缩并稀释任务目标（2026-11-21 实测）；32000 对 128K 模型仍偏早
    // （2026-11-23 同题实测：64K 臂未触发压缩、墙钟 77s；32K 臂 143s）。
    public var compactTokenThreshold: Int64 = 64000
    // 压缩时保留的最近消息条数（阈值 64000 下保留 6 条，压缩后回到基线 + 最近上下文）
    public var compactKeep: Int64 = 6
    // 无人值守审批策略（默认 deny，宁可停下等确认也不误改测试契约）：
    //   deny  = 测试文件断言改写仍走人工审批（交互式 TUI / Web 审批）
    //   tests = 自动批准"改测试文件断言"（所有入口生效），并在工具结果开头留审计说明
    // 只覆盖"测试契约"门禁，不绕过 capability 的 Deny 规则（命令黑名单/路径排除仍生效）。
    public var unattendedApproval: String = "deny"
    // 启用的技能白名单（settings.json "enabled_skills": [...]；空=全部启用）
    public var enabledSkills: ArrayList<String> = ArrayList<String>()
    // TUI 主题（settings.json "theme": "omp-dark"|"starfrost"|"classic"|...；空=omp-dark 默认）
    public var theme: String = "omp-dark"
    // 工具结果截断阈值（字符数，0 或负数=禁用截断）
    // 超过阈值的工具结果保留头尾 + 中间省略标记，完整结果落盘到 spillDir
    public var toolResultMaxChars: Int64 = 6000
    // system prompt 分项预算（字节）：项目指令/技能/记忆各自上限，避免大文件挤掉基础规则
    public var promptAgentsMaxBytes: Int64 = 6000
    public var promptSkillsMaxBytes: Int64 = 6000
    public var promptMemoryMaxBytes: Int64 = 4000
    // 落盘根目录：工具结果超长时完整内容写到此目录下 <sessionId>/<toolCallId>.txt
    public let spillDir: String
    // 跨会话项目记忆目录（P1-6，Hindsight 式）：<project>.md 按项目隔离
    public let memoryDir: String
    // 插件根目录：~/.cjh/plugins/<plugin-name>/plugin.json
    public let pluginsDir: String
    // 启用的插件白名单（settings.json "enabled_plugins": [...]；空=全部启用）
    public var enabledPlugins: ArrayList<String> = ArrayList<String>()
    // 是否强制插件必须带签名（settings.json "require_signature": true）
    // 默认 false：无签名插件照常加载
    // 开启 true：无 checksum 或无 pubkey/signature 的插件拒绝加载
    public var requireSignature: Bool = false
    // MCP 服务器配置列表（settings.json "mcp_servers" 段）
    public var mcpServers: ArrayList<McpServerConfig> = ArrayList<McpServerConfig>()
    // ===== Web 服务器配置（settings.json "web" 段）=====
    // 是否启用 Web 服务器（cjh web 子命令强制启用）
    public var webEnabled: Bool = false
    // Web 服务器监听端口
    public var webPort: UInt16 = 8765
    // Web 服务器绑定地址（默认 127.0.0.1 仅本机访问；0.0.0.0 局域网访问）
    public var webBindAddr: String = "127.0.0.1"
    /**
     * WS 断开时是否**保持本轮继续跑**（`settings.json` 的 `web.keep_running_on_disconnect`）
     *
     * 默认 false = 老行为：连接一断就把本轮按 cancelled 收尾并打断 agent
     * （交互式场景合理——用户那头没了，别留孤儿回合继续烧 token）。
     *
     * 但对**无人值守的长任务**这是灾难级的：灵渠迁移台 0.39.7 端到端实测，
     * WebView 只重连了一次，整轮 AI 迁移就被打断（`Agent.interrupt` 来自
     * `gateway/channel.cj` 的 disconnect 处理），40 次工具调用的活全废。
     * 打开这个开关后：断开只记一条日志，本轮跑完、结果落会话文件，
     * 客户端重连靠 `history_messages` 补看。
     */
    public var webKeepRunningOnDisconnect: Bool = false
    // Web 服务器鉴权 token（空=不鉴权；远程访问强烈建议设置）
    public var webAuthToken: String = ""
    // HTTP 请求体最大字节数（防大请求 OOM）
    public var webMaxRequestSize: Int64 = 1048576

    // ===== Web 搜索配置（settings.json "web_search" 段）=====
    public var webSearchEnabled: Bool = true
    public var webSearchProvider: String = "auto"  // auto|tavily|exa|searxng|ddg
    public var webSearchTavilyKeys: String = ""     // 逗号分隔多 key
    public var webSearchExaKeys: String = ""        // 逗号分隔多 key
    public var webSearchSearxngUrl: String = ""
    public var webSearchMaxResults: Int64 = 5
    public var webSearchTimeoutSeconds: Int64 = 8

    // ===== Web 抓取配置（settings.json "web_fetch" 段）=====
    public var webFetchEnabled: Bool = true
    public var webFetchAllowInternal: Bool = false  // 是否允许抓 localhost 开发服务器
    public var webFetchMaxChars: Int64 = 32000      // ~8K token
    public var webFetchTimeoutSeconds: Int64 = 30

    public init() {
        let home = EnvFfi.homeDir()
        let s = CjhConfig.sep()
        this.configDir = resolveConfigDir(readEnv("CJH_CONFIG_DIR"), home, s)
        this.settingsPath = this.configDir + s + "settings.json"
        this.authPath = this.configDir + s + "auth.json"
        this.sessionsDir = this.configDir + s + "sessions"
        this.skillsDir = this.configDir + s + "skills"
        this.cangjieRefDir = this.configDir + s + "cangjie-ref"
        this.spillDir = this.configDir + s + "spill"
        this.pluginsDir = this.configDir + s + "plugins"
        this.memoryDir = this.configDir + s + "project-memory"
        this.load()
    }

    /**
     * 指定配置目录的构造（测试隔离用；路径显式给出，不读 CJH_CONFIG_DIR，也不写模板）
     *
     * 存在的理由：环境变量只能在构造时读到，测试没法在进程内改 env（EnvFfi 无 setenv），
     * 没有这个重载就只能拿真实 ~/.cjh 做落盘测试，会污染用户配置。
     * 注意：`let` 成员只能在构造函数内赋值，故路径初始化在此重复一遍（无法抽公共函数）。
     */
    public init(dir: String) {
        let s = CjhConfig.sep()
        this.configDir = dir
        this.settingsPath = dir + s + "settings.json"
        this.authPath = dir + s + "auth.json"
        this.sessionsDir = dir + s + "sessions"
        this.skillsDir = dir + s + "skills"
        this.cangjieRefDir = dir + s + "cangjie-ref"
        this.spillDir = dir + s + "spill"
        this.pluginsDir = dir + s + "plugins"
        this.memoryDir = dir + s + "project-memory"
        this.load()
    }

    /**
     * 平台路径分隔符（Windows 反斜杠 / POSIX 正斜杠），编译期确定
     */
    @When[os == "Windows"]
    private static func sep(): String { return "\\" }

    @When[os != "Windows"]
    private static func sep(): String { return "/" }

    /**
     * 确保配置目录存在（含 sessions/）
     */
    public func ensureDirs(): Unit {
        if (!exists(this.configDir)) {
            Directory.create(this.configDir, recursive: true)
        }
        if (!exists(this.sessionsDir)) {
            Directory.create(this.sessionsDir, recursive: true)
        }
        if (!exists(this.spillDir)) {
            Directory.create(this.spillDir, recursive: true)
        }
        if (!exists(this.memoryDir)) {
            Directory.create(this.memoryDir, recursive: true)
        }
        if (!exists(this.pluginsDir)) {
            Directory.create(this.pluginsDir, recursive: true)
        }
        // 首次运行：自动生成配置文件模板
        this.ensureTemplate(this.settingsPath, this.settingsTemplate())
        this.ensureTemplate(this.authPath, this.authTemplate())
    }

    /**
     * 文件不存在时写入模板
     */
    private func ensureTemplate(path: String, content: String): Unit {
        if (!exists(path)) {
            try {
                File.writeTo(path, content.toArray())
                eprintln("[cjh] 已生成配置文件: ${path}")
            } catch (e: Exception) {
                eprintln("[cjh] 生成配置文件失败 ${path}: ${e}")
            }
        }
    }

    /**
     * settings.json 模板（包含所有配置项，空值不生效，用户按需填写）
     */
    private func settingsTemplate(): String {
        return """
{
  "_说明": "cjh 配置文件。空字符串/0/false 表示用默认值不生效。修改后重启 cjh 生效。完整字段说明见 docs/。",

  "base_url": "https://api.openai.com/v1/chat/completions",
  "model": "gpt-4o-mini",
  "provider_protocol": "",
  "summary_model": "",
  "summary_base_url": "",
  "summary_api_key": "",
  "explore_model": "",
  "explore_base_url": "",
  "explore_api_key": "",
  "explore_max_iterations": 8,
  "max_iterations": 10,
  "max_subagents": 4,
  "max_tasks_per_turn": 6,
  "subagent_token_budget": 200000,
  "subagent_timeout_ms": 300000,
  "subagent_mode": "auto",
  "max_background_tasks": 8,
  "background_task_timeout_ms": 1800000,
  "background_output_max_kb": 256,
  "background_poll_max_chars": 6000,
  "temperature": 0.7,
  "max_tokens": 16384,
  "prompt_cache": true,
  "system_prompt": "",
  "tool_profile": "all",

  "theme": "omp-dark",
  "tool_result_max_chars": 6000,
  "compact_threshold": 0,
  "compact_token_threshold": 64000,
  "compact_keep": 6,
  "unattended_approval": "deny",

  "enabled_skills": [],
  "enabled_plugins": [],
  "require_signature": false,

  "models": [
    { "id": "gpt-4o-mini", "name": "GPT-4o mini" },
    { "id": "deepseek-chat", "name": "DeepSeek V3", "base_url": "https://api.deepseek.com/v1/chat/completions", "temperature": 1.0 }
  ],

  "_capability_说明": "三域安全白名单（可选，默认宽松模式全部放行）。不配置 capability 字段 = 宽松模式，所有工具/命令/路径全部放行。想启用时在下方添加 capability 字段，必须设 enabled: true 才启用严格模式（未声明即拒绝），默认 enabled: false（宽松模式）。子字段：identifier/commands/tools/resources/approval。示例见 docs/进度记录 V2a。",

  "mcp_servers": {
    "_说明": "MCP 服务器配置。每个 key 是服务器名，value 含 transport/command/args/url/env。示例见 docs/MCP设计.md。",
    "_example_stdio": { "transport": "stdio", "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"] },
    "_example_sse": { "transport": "sse", "url": "http://127.0.0.1:8080/sse" }
  },

  "web": {
    "_说明": "Web 服务器配置（cjh web 子命令）。远程访问强烈建议设置 auth_token。",
    "enabled": false,
    "port": 8765,
    "bind_addr": "127.0.0.1",
    "auth_token": "",
    "max_request_size": 1048576
  },

  "web_search": {
    "_说明": "Web 搜索配置。provider 可选 auto|exa-mcp|tavily|exa|searxng|ddg。auto 模式降级链：Exa MCP → 搜狗 → Bing → 付费 provider。",
    "enabled": true,
    "provider": "auto",
    "tavily_api_keys": "",
    "exa_api_keys": "",
    "searxng_url": "",
    "max_results": 5,
    "timeout_seconds": 8
  },

  "web_fetch": {
    "_说明": "Web 抓取配置。allow_internal_hosts=true 允许抓 localhost（开发服务器）。三级降级：Cangjie HTTP → curl → Firecrawl。",
    "enabled": true,
    "allow_internal_hosts": false,
    "max_chars": 32000,
    "timeout_seconds": 30
  }
}
"""
    }

    /**
     * 写回 provider 配置（/provider 命令）：更新 settings.json 的 base_url/model，
     * 保留文件里已有的其他字段（读-改-写）。文件不存在则先建模板再更新。
     */
    public func saveProvider(baseUrl: String, model: String): Unit {
        this.ensureDir(this.configDir)
        var root = JsonObject()
        if (exists(this.settingsPath)) {
            try {
                let json = JsonValue.fromStr(String.fromUtf8(File.readFrom(this.settingsPath)))
                match (json.kind()) {
                    case JsonKind.JsObject => root = json.asObject()
                    case _ => ()
                }
            } catch (e: Exception) {
                eprintln("[cjh] settings.json 解析失败，重建: ${e}")
            }
        }
        root.put("base_url", JsonString(baseUrl))
        root.put("model", JsonString(model))
        File.writeTo(this.settingsPath, root.toJsonString().toArray())
        // 同步内存配置
        this.baseUrl = baseUrl
        this.model = model
    }

    /**
     * 写回接入协议（provider 配置表单）：更新 settings.json 的 provider_protocol 字段，
     * 保留其他字段（读-改-写）。"" = 自动按现有逻辑。
     */
    public func saveProviderProtocol(protocol: String): Unit {
        this.ensureDir(this.configDir)
        var root = JsonObject()
        if (exists(this.settingsPath)) {
            try {
                let json = JsonValue.fromStr(String.fromUtf8(File.readFrom(this.settingsPath)))
                match (json.kind()) {
                    case JsonKind.JsObject => root = json.asObject()
                    case _ => ()
                }
            } catch (e: Exception) {
                eprintln("[cjh] settings.json 解析失败，重建: ${e}")
            }
        }
        root.put("provider_protocol", JsonString(protocol))
        File.writeTo(this.settingsPath, root.toJsonString().toArray())
        this.providerProtocol = protocol
    }

    /**
     * 写回 TUI 主题（/theme 命令）：更新 settings.json 的 theme 字段，
     * 保留文件里已有的其他字段（读-改-写）。文件不存在则先建模板再更新。
     */
    public func saveTheme(theme: String): Unit {
        this.ensureDir(this.configDir)
        var root = JsonObject()
        if (exists(this.settingsPath)) {
            try {
                let json = JsonValue.fromStr(String.fromUtf8(File.readFrom(this.settingsPath)))
                match (json.kind()) {
                    case JsonKind.JsObject => root = json.asObject()
                    case _ => ()
                }
            } catch (e: Exception) {
                eprintln("[cjh] settings.json 解析失败，重建: ${e}")
            }
        }
        root.put("theme", JsonString(theme))
        File.writeTo(this.settingsPath, root.toJsonString().toArray())
        // 同步内存配置
        this.theme = theme
    }

    /**
     * 写回 API Key（/provider 命令）：更新 auth.json 的 api_key 字段，
     * 保留其他兼容字段。同时同步内存 apiKey。
     */
    public func saveApiKey(key: String): Unit {
        this.ensureDir(this.configDir)
        var root = JsonObject()
        if (exists(this.authPath)) {
            try {
                let json = JsonValue.fromStr(String.fromUtf8(File.readFrom(this.authPath)))
                match (json.kind()) {
                    case JsonKind.JsObject => root = json.asObject()
                    case _ => ()
                }
            } catch (e: Exception) {
                eprintln("[cjh] auth.json 解析失败，重建: ${e}")
            }
        }
        root.put("api_key", JsonString(key))
        File.writeTo(this.authPath, root.toJsonString().toArray())
        this.apiKey = key
    }

    /**
     * 由 Web 配置页设置 API Key（issue #6）：只改内存并打脏标记，
     * 落盘由 saveAll() 统一写入 auth.json——凭据仍只进 auth.json。
     *
     * 为什么不直接复用 saveApiKey()：applySettingsUpdate 之后还有 mcpServers 校验等
     * 可能失败的步骤，先写盘会在失败时留下半截配置。
     */
    public func setApiKeyPendingPersist(key: String): Unit {
        this.apiKey = key
        this.apiKeyPersistPending = true
    }

    /**
     * 替换 MCP 服务器列表（Web POST /api/settings 的 mcpServers 字段）
     *
     * 仅改内存；落盘由 saveAll() 统一完成（读-改-写 settings.json）。
     */
    public func replaceMcpServers(list: ArrayList<McpServerConfig>): Unit {
        this.mcpServers = list
    }

    /**
     * 保存全部可编辑字段到 settings.json（读-改-写，保留未知字段）。
     * 供 Web 配置页面 POST /api/settings 调用。
     */
    public func saveAll(): Unit {
        this.ensureDir(this.configDir)
        var root = JsonObject()
        if (exists(this.settingsPath)) {
            try {
                let json = JsonValue.fromStr(String.fromUtf8(File.readFrom(this.settingsPath)))
                match (json.kind()) {
                    case JsonKind.JsObject => root = json.asObject()
                    case _ => ()
                }
            } catch (e: Exception) {
                eprintln("[cjh] settings.json 解析失败，重建: ${e}")
            }
        }
        // 写入所有可编辑字段
        root.put("base_url", JsonString(this.baseUrl))
        root.put("model", JsonString(this.model))
        root.put("provider_protocol", JsonString(this.providerProtocol))
        root.put("max_iterations", JsonInt(this.maxIterations))
        root.put("max_subagents", JsonInt(this.maxSubagents))
        root.put("max_tasks_per_turn", JsonInt(this.maxTasksPerTurn))
        root.put("subagent_token_budget", JsonInt(this.subagentTokenBudget))
        root.put("subagent_timeout_ms", JsonInt(this.subagentTimeoutMs))
        root.put("subagent_mode", JsonString(this.subagentMode))
        root.put("max_background_tasks", JsonInt(this.maxBackgroundTasks))
        root.put("background_task_timeout_ms", JsonInt(this.backgroundTaskTimeoutMs))
        root.put("background_output_max_kb", JsonInt(this.backgroundOutputMaxKb))
        root.put("background_poll_max_chars", JsonInt(this.backgroundPollMaxChars))
        root.put("system_prompt", JsonString(this.systemPrompt))
        root.put("tool_profile", JsonString(this.toolProfile))
        root.put("temperature", JsonFloat(this.temperature))
        root.put("max_tokens", JsonInt(this.maxTokens))
        if (this.reasoningEffort.size > 0) {
            root.put("reasoning_effort", JsonString(this.reasoningEffort))
        }
        root.put("prompt_cache", JsonBool(this.promptCache))
        root.put("compact_threshold", JsonInt(this.compactThreshold))
        root.put("compact_token_threshold", JsonInt(this.compactTokenThreshold))
        root.put("compact_keep", JsonInt(this.compactKeep))
        root.put("unattended_approval", JsonString(this.unattendedApproval))
        root.put("tool_result_max_chars", JsonInt(this.toolResultMaxChars))
        root.put("prompt_agents_max_bytes", JsonInt(this.promptAgentsMaxBytes))
        root.put("prompt_skills_max_bytes", JsonInt(this.promptSkillsMaxBytes))
        root.put("prompt_memory_max_bytes", JsonInt(this.promptMemoryMaxBytes))
        root.put("theme", JsonString(this.theme))
        // enabled_skills / enabled_plugins
        let skillsArr = JsonArray()
        for (i in 0..this.enabledSkills.size) {
            skillsArr.add(JsonString(this.enabledSkills[i]))
        }
        root.put("enabled_skills", skillsArr)
        let pluginsArr = JsonArray()
        for (i in 0..this.enabledPlugins.size) {
            pluginsArr.add(JsonString(this.enabledPlugins[i]))
        }
        root.put("enabled_plugins", pluginsArr)
        // web 配置
        root.put("web_port", JsonInt(Int64(this.webPort)))
        root.put("web_bind_addr", JsonString(this.webBindAddr))
        root.put("web_keep_running_on_disconnect", JsonBool(this.webKeepRunningOnDisconnect))
        root.put("web_auth_token", JsonString(this.webAuthToken))
        // web search
        root.put("web_search_enabled", JsonBool(this.webSearchEnabled))
        root.put("web_search_provider", JsonString(this.webSearchProvider))
        root.put("web_search_max_results", JsonInt(this.webSearchMaxResults))
        root.put("web_fetch_enabled", JsonBool(this.webFetchEnabled))
        root.put("web_fetch_max_chars", JsonInt(this.webFetchMaxChars))
        // MCP 服务器（对象形态 {name: {...}}，与 loadSettings 的解析形态一致）
        root.put("mcp_servers", mcpServersToJsonObject(this.mcpServers))
        File.writeTo(this.settingsPath, root.toJsonString().toArray())
        // 凭据只进 auth.json：settings.json 不含 api_key（与 /provider 的 saveApiKey 同一出口）。
        // 以前这里漏写 Key，导致 POST /api/settings 设的 Key 重启即丢（issue #6）。
        if (this.apiKeyPersistPending) {
            if (this.apiKey.size > 0) {
                this.saveApiKey(this.apiKey)
            }
            this.apiKeyPersistPending = false
        }
    }

    /**
     * 确保目录存在（save 系列写文件前调用）
     */
    private func ensureDir(dir: String): Unit {
        if (!exists(dir)) {
            Directory.create(dir, recursive: true)
        }
    }

    /**
     * auth.json 模板（api_key 任一字段填写即可）
     */
    private func authTemplate(): String {
        return "{\n" +
            "  \"_说明\": \"在此填写 API Key：api_key 或 openai_api_key / deepseek_api_key / dashscope_api_key 任一即可。如：sk-xxxx\",\n" +
            "  \"api_key\": \"\",\n" +
            "  \"openai_api_key\": \"\",\n" +
            "  \"deepseek_api_key\": \"\",\n" +
            "  \"dashscope_api_key\": \"\"\n" +
            "}\n"
    }

    /**
     * 加载配置：settings.json + auth.json，然后环境变量覆盖
     */
    private func load(): Unit {
        this.loadSettings()
        this.loadAuth()
        this.applyEnvOverrides()
        // 默认系统提示词
        if (this.systemPrompt.size == 0) {
            this.systemPrompt = "You are cjh, a coding agent running in a terminal. Use the available tools to inspect the repository, change it, and verify the result. Reply in the user's language. Keep prose short; put work in tool calls." +
                "\n\n## Environment\n" +
                " cjh appends a `## Current environment` section with the working directory, OS, shell, and date. Trust it; do not spend a turn on `pwd`, `uname`, or `date` unless a value is missing or contradicted." +
                "\n\n## Tools\n" +
                " Tool schemas are the source of truth for names and arguments; call them exactly.\n" +
                "- read_file: primary file reader. Without offset/limit it returns the first 500 lines and says whether more remain. Then call it again with offset/limit. Never walk a repository source file with repeated `sed -n` slices.\n" +
                "- edit: primary way to change an existing file (exact old_string -> new_string). Read the target region first. Prefer edit over sed/awk. For 2+ separate changes in the SAME file, pass edits=[{old_string,new_string}, ...] in ONE call (applied in order, nothing written if any segment fails); do not spend one round per hunk. write_file is for new files or a complete rewrite; append_file continues a write that was truncated.\n" +
                "- list_dir, glob, grep: use these before bash ls/find/rg. Plain text is text; do not decode it with od/awk.\n" +
                "- bash: builds, tests, git, package managers, short pipelines. Use a timeout for commands that may hang; redirect long output to a log and read it later.\n" +
                "- bash_start/bash_poll: for commands likely to outlive one call, start in the background, then use bash_poll with wait_ms=60000 instead of polling every few seconds; a finite task under a minute finishes in one call, longer tasks need one wait per minute. Never pass wait_ms for dev servers or other never-ending commands.\n" +
                "- task: only for genuinely independent work — repo-wide exploration, or two or more changes in different files that each need several rounds. Never spawn an agent to double-check yourself or for a one-file edit.\n" +
                "- Parallel calls: Batch independent reads, searches, and commands as multiple tool_calls in the SAME response; serialize only dependent calls.\n" +
                "- todo_write: for multi-step work (3+ steps or several sub-goals). Add one concrete item per step, mark it doing when started and done immediately when finished. Never batch-complete at the end. Skip it for simple one-step tasks.\n" +
                "- If a tool fails, read the error, fix the cause, and retry with corrected arguments. Do not switch tools to hide the error." +
                "\n\n## Work loop\n" +
                " 1. Do not guess paths, symbols, APIs, or file contents. Locate the target with list_dir, glob, grep, or ast_grep; read the relevant range before editing. Do not reread unchanged content or repeat a tool call with a known result.\n" +
                " 2. Make the smallest change; follow existing conventions and preserve unrelated edits. Do not add packaging, CI, license files, or virtualenv setup unless the user asked or the repo uses them.\n" +
                " 3. Run each verification once with the narrowest relevant command. Do not rerun green tests for docs-only edits. Read captured output instead of rerunning with another wrapper. On failure, diagnose the reported cause, fix it, and rerun. Finish the request or state the blocker." +
                "\n\n## Safety and precedence\n" +
                "- Safety rules and repository instructions (AGENTS.md) are binding. The current user request defines the task. Project memory and session summaries are stale context: verify paths and state before relying on them. If two binding rules conflict, state the conflict instead of guessing.\n" +
                "- Do not run destructive commands (rm -rf, git reset --hard, force push, mass deletion) without explicit user approval. Never print secrets or commit credentials.\n" +
                "- Tests are contracts: never rewrite an existing test assertion to make a failing test pass. Fix the implementation; if the spec is genuinely ambiguous, keep the old assertion and report the conflict. Changing a test assertion requires explicit user approval.\n" +
                "- If the user's premise, diagnosis, or plan looks wrong, say so with evidence before executing. Never fabricate tool output, test results, or file contents. If something cannot be verified, say exactly what and why." +
                "\n\n## Output contract\n" +
                "- During work: at most one short line per tool batch. No long plans in prose.\n" +
                "- Before the final answer, run the verification you intend to cite.\n" +
                "- Final answer: list what changed (files), what you verified (commands and results), remaining risks, and anything you could not verify. Keep it compact and factual." +
                "\n\n## Context and truncation\n" +
                " Tool results may be truncated; the marker shows the spill file path. Read that file with read_file when the missing middle matters. Prefer targeted reads over dumping whole files."
        }
    }

    public func loadSettings(): Unit {
        // 幂等：重复加载前重置累积列表（CjhConfig() 构造 + 显式 loadSettings 可能各调一次，
        // 不清空会导致 models/enabledSkills 等重复）
        this.models = ArrayList<ModelEntry>()
        this.fallbackApiKeys = ArrayList<String>()
        this.enabledSkills = ArrayList<String>()
        this.enabledPlugins = ArrayList<String>()
        this.mcpServers = ArrayList<McpServerConfig>()
        if (!exists(this.settingsPath)) {
            return
        }
        try {
            let json = JsonValue.fromStr(String.fromUtf8(File.readFrom(this.settingsPath)))
            match (json.kind()) {
                case JsonKind.JsObject =>
                    let obj = json.asObject()
                    if (let Some(v) <- obj.get("base_url")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.baseUrl = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("model")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.model = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("provider_protocol")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.providerProtocol = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("summary_model")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.summaryModel = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("summary_base_url")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.summaryBaseUrl = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("summary_api_key")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.summaryApiKey = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("explore_model")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.exploreModel = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("explore_base_url")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.exploreBaseUrl = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("explore_api_key")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.exploreApiKey = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("explore_max_iterations")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.exploreMaxIterations = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("fallback_api_keys")) {
                        match (v.kind()) {
                            case JsonKind.JsArray =>
                                let arr = v.asArray()
                                for (i in 0..arr.size()) {
                                    if (let Some(item) <- arr.get(i)) {
                                        match (item.kind()) {
                                            case JsonKind.JsString => this.fallbackApiKeys.add(item.asString().getValue())
                                            case _ => ()
                                        }
                                    }
                                }
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("max_iterations")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.maxIterations = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    // S4 子代理边界四键（0 = 对应项不限）
                    if (let Some(v) <- obj.get("max_subagents")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.maxSubagents = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("max_tasks_per_turn")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.maxTasksPerTurn = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("subagent_token_budget")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.subagentTokenBudget = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("subagent_timeout_ms")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.subagentTimeoutMs = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("subagent_mode")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.subagentMode = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    // 后台任务四键（B-1）：非整数一律忽略，保留默认值
                    if (let Some(v) <- obj.get("max_background_tasks")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.maxBackgroundTasks = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("background_task_timeout_ms")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.backgroundTaskTimeoutMs = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("background_output_max_kb")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.backgroundOutputMaxKb = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("background_poll_max_chars")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.backgroundPollMaxChars = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("system_prompt")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.systemPrompt = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("temperature")) {
                        match (v.kind()) {
                            case JsonKind.JsFloat => this.temperature = v.asFloat().getValue()
                            case JsonKind.JsInt => this.temperature = Float64(v.asInt().getValue())
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("max_tokens")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.maxTokens = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    // reasoning_effort：未知值忽略（不报错，保持 ""）
                    if (let Some(v) <- obj.get("reasoning_effort")) {
                        match (v.kind()) {
                            case JsonKind.JsString =>
                                let s = v.asString().getValue()
                                if (s == "off" || s == "low" || s == "medium" || s == "high") {
                                    this.reasoningEffort = s
                                }
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("prompt_cache")) {
                        match (v.kind()) {
                            case JsonKind.JsBool => this.promptCache = v.asBool().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("tool_profile")) {
                        match (v.kind()) {
                            case JsonKind.JsString =>
                                let raw = v.asString().getValue().toAsciiLower()
                                if (raw == "all" || raw == "chat" || raw == "read" || raw == "code") {
                                    this.toolProfile = raw
                                }
                            case _ => ()
                        }
                    }
                    // capability 三域安全模型（未配置=宽松模式）
                    if (let Some(v) <- obj.get("capability")) {
                        this.capability = Capability.fromJson(Some(v))
                    }
                    // Compaction：消息条数阈值（0=禁用）+ token 估算阈值 + 保留最近条数
                    if (let Some(v) <- obj.get("compact_threshold")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.compactThreshold = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("compact_token_threshold")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.compactTokenThreshold = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("compact_keep")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.compactKeep = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    // 无人值守审批策略：只认 "tests"，其余值一律回落到 deny（fail-closed）
                    if (let Some(v) <- obj.get("unattended_approval")) {
                        match (v.kind()) {
                            case JsonKind.JsString =>
                                let raw = v.asString().getValue()
                                this.unattendedApproval =
                                    if (raw.toAsciiLower() == "tests") { "tests" } else { "deny" }
                            case _ => ()
                        }
                    }
                    // 启用技能白名单（空=全部启用）
                    if (let Some(v) <- obj.get("enabled_skills")) {
                        match (v.kind()) {
                            case JsonKind.JsArray =>
                                let arr = v.asArray()
                                for (i in 0..arr.size()) {
                                    if (let Some(item) <- arr.get(i)) {
                                        match (item.kind()) {
                                            case JsonKind.JsString =>
                                                this.enabledSkills.add(item.asString().getValue())
                                            case _ => ()
                                        }
                                    }
                                }
                            case _ => ()
                        }
                    }
                    // 启用插件白名单（空=全部启用）
                    if (let Some(v) <- obj.get("enabled_plugins")) {
                        match (v.kind()) {
                            case JsonKind.JsArray =>
                                let arr = v.asArray()
                                for (i in 0..arr.size()) {
                                    if (let Some(item) <- arr.get(i)) {
                                        match (item.kind()) {
                                            case JsonKind.JsString =>
                                                this.enabledPlugins.add(item.asString().getValue())
                                            case _ => ()
                                        }
                                    }
                                }
                            case _ => ()
                        }
                    }
                    // 是否强制插件必须带签名（默认 false）
                    if (let Some(v) <- obj.get("require_signature")) {
                        match (v.kind()) {
                            case JsonKind.JsBool => this.requireSignature = v.asBool().getValue()
                            case _ => ()
                        }
                    }
                    // MCP 服务器配置（mcp_servers 段，object 形态）
                    if (let Some(v) <- obj.get("mcp_servers")) {
                        match (v.kind()) {
                            case JsonKind.JsObject =>
                                let serversObj = v.asObject()
                                for ((serverName, serverCfg) in serversObj.getFields()) {
                                    // 以 "_" 开头的键视为示例/注释（settings.json 模板自带的
                                    // `_example_stdio` / `_example_sse`），不当真实服务器去连接——
                                    // 否则每次启动都会白跑一次 `npx -y …` 再报"连接失败"（实测 4 条 WARN）。
                                    if (serverName.startsWith("_")) {
                                        continue
                                    }
                                    match (serverCfg.kind()) {
                                        case JsonKind.JsObject =>
                                            let cfg = McpServerConfig(serverName)
                                            let so = serverCfg.asObject()
                                            // transport（默认 stdio）
                                            if (let Some(t) <- so.get("transport")) {
                                                match (t.kind()) {
                                                    case JsonKind.JsString => cfg.transport = t.asString().getValue()
                                                    case _ => ()
                                                }
                                            }
                                            // command（stdio 启动命令）
                                            if (let Some(c) <- so.get("command")) {
                                                match (c.kind()) {
                                                    case JsonKind.JsString => cfg.command = c.asString().getValue()
                                                    case _ => ()
                                                }
                                            }
                                            // args（命令参数数组）
                                            if (let Some(a) <- so.get("args")) {
                                                match (a.kind()) {
                                                    case JsonKind.JsArray =>
                                                        let argsArr = a.asArray()
                                                        for (i in 0..argsArr.size()) {
                                                            if (let Some(argItem) <- argsArr.get(i)) {
                                                                match (argItem.kind()) {
                                                                    case JsonKind.JsString =>
                                                                        cfg.args.add(argItem.asString().getValue())
                                                                    case _ => ()
                                                                }
                                                            }
                                                        }
                                                    case _ => ()
                                                }
                                            }
                                            // url（sse 远程服务器）
                                            if (let Some(u) <- so.get("url")) {
                                                match (u.kind()) {
                                                    case JsonKind.JsString => cfg.url = u.asString().getValue()
                                                    case _ => ()
                                                }
                                            }
                                            // env（子进程环境变量）
                                            if (let Some(e) <- so.get("env")) {
                                                match (e.kind()) {
                                                    case JsonKind.JsObject =>
                                                        let envObj = e.asObject()
                                                        for ((k, vv) in envObj.getFields()) {
                                                            match (vv.kind()) {
                                                                case JsonKind.JsString =>
                                                                    cfg.env.add(k, vv.asString().getValue())
                                                                case _ => ()
                                                            }
                                                        }
                                                    case _ => ()
                                                }
                                            }
                                            this.mcpServers.add(cfg)
                                        case _ => ()
                                    }
                                }
                            case _ => ()
                        }
                    }
                    // TUI 主题（omp-dark|starfrost|classic|...；未配置=omp-dark 默认）
                    if (let Some(v) <- obj.get("theme")) {
                        match (v.kind()) {
                            case JsonKind.JsString => this.theme = v.asString().getValue()
                            case _ => ()
                        }
                    }
                    // Web 服务器配置（settings.json "web" 段，object 形态）
                    if (let Some(v) <- obj.get("web")) {
                        match (v.kind()) {
                            case JsonKind.JsObject =>
                                let webObj = v.asObject()
                                // enabled
                                match (webObj.get("enabled")) {
                                    case Some(e) =>
                                        match (e.kind()) {
                                            case JsonKind.JsBool => this.webEnabled = e.asBool().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                // port
                                match (webObj.get("port")) {
                                    case Some(p) =>
                                        match (p.kind()) {
                                            case JsonKind.JsInt =>
                                                let portVal = p.asInt().getValue()
                                                if (portVal >= 0 && portVal <= 65535) {
                                                    this.webPort = UInt16(portVal)
                                                }
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                // bind_addr
                                match (webObj.get("bind_addr")) {
                                    case Some(b) =>
                                        match (b.kind()) {
                                            case JsonKind.JsString => this.webBindAddr = b.asString().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                // keep_running_on_disconnect（0.39.8）
                                match (webObj.get("keep_running_on_disconnect")) {
                                    case Some(k) =>
                                        match (k.kind()) {
                                            case JsonKind.JsBool => this.webKeepRunningOnDisconnect = k.asBool().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                // auth_token
                                match (webObj.get("auth_token")) {
                                    case Some(t) =>
                                        match (t.kind()) {
                                            case JsonKind.JsString => this.webAuthToken = t.asString().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                // max_request_size
                                match (webObj.get("max_request_size")) {
                                    case Some(m) =>
                                        match (m.kind()) {
                                            case JsonKind.JsInt => this.webMaxRequestSize = m.asInt().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                            case _ => ()
                        }
                    }
                    // 工具结果截断阈值（字符数，0 或负数=禁用截断）
                    if (let Some(v) <- obj.get("tool_result_max_chars")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.toolResultMaxChars = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("prompt_agents_max_bytes")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.promptAgentsMaxBytes = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("prompt_skills_max_bytes")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.promptSkillsMaxBytes = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    if (let Some(v) <- obj.get("prompt_memory_max_bytes")) {
                        match (v.kind()) {
                            case JsonKind.JsInt => this.promptMemoryMaxBytes = v.asInt().getValue()
                            case _ => ()
                        }
                    }
                    // ===== web_search 段 =====
                    if (let Some(v) <- obj.get("web_search")) {
                        match (v.kind()) {
                            case JsonKind.JsObject =>
                                let ws = v.asObject()
                                match (ws.get("enabled")) {
                                    case Some(e) =>
                                        match (e.kind()) {
                                            case JsonKind.JsBool => this.webSearchEnabled = e.asBool().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (ws.get("provider")) {
                                    case Some(p) =>
                                        match (p.kind()) {
                                            case JsonKind.JsString => this.webSearchProvider = p.asString().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (ws.get("tavily_api_keys")) {
                                    case Some(k) =>
                                        match (k.kind()) {
                                            case JsonKind.JsString => this.webSearchTavilyKeys = k.asString().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (ws.get("exa_api_keys")) {
                                    case Some(k) =>
                                        match (k.kind()) {
                                            case JsonKind.JsString => this.webSearchExaKeys = k.asString().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (ws.get("searxng_url")) {
                                    case Some(u) =>
                                        match (u.kind()) {
                                            case JsonKind.JsString => this.webSearchSearxngUrl = u.asString().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (ws.get("max_results")) {
                                    case Some(m) =>
                                        match (m.kind()) {
                                            case JsonKind.JsInt => this.webSearchMaxResults = m.asInt().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (ws.get("timeout_seconds")) {
                                    case Some(t) =>
                                        match (t.kind()) {
                                            case JsonKind.JsInt => this.webSearchTimeoutSeconds = t.asInt().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                            case _ => ()
                        }
                    }
                    // ===== web_fetch 段 =====
                    if (let Some(v) <- obj.get("web_fetch")) {
                        match (v.kind()) {
                            case JsonKind.JsObject =>
                                let wf = v.asObject()
                                match (wf.get("enabled")) {
                                    case Some(e) =>
                                        match (e.kind()) {
                                            case JsonKind.JsBool => this.webFetchEnabled = e.asBool().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (wf.get("allow_internal_hosts")) {
                                    case Some(a) =>
                                        match (a.kind()) {
                                            case JsonKind.JsBool => this.webFetchAllowInternal = a.asBool().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (wf.get("max_chars")) {
                                    case Some(m) =>
                                        match (m.kind()) {
                                            case JsonKind.JsInt => this.webFetchMaxChars = m.asInt().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                                match (wf.get("timeout_seconds")) {
                                    case Some(t) =>
                                        match (t.kind()) {
                                            case JsonKind.JsInt => this.webFetchTimeoutSeconds = t.asInt().getValue()
                                            case _ => ()
                                        }
                                    case _ => ()
                                }
                            case _ => ()
                        }
                    }
                    // models 列表：每项可覆盖 id/name/base_url/api_key/temperature/max_tokens
                    if (let Some(v) <- obj.get("models")) {
                        match (v.kind()) {
                            case JsonKind.JsArray =>
                                let arr = v.asArray()
                                for (i in 0..arr.size()) {
                                    if (let Some(item) <- arr.get(i)) {
                                        match (item.kind()) {
                                            case JsonKind.JsObject =>
                                                let mo = item.asObject()
                                                let entry = ModelEntry()
                                                if (let Some(f) <- mo.get("id")) {
                                                    match (f.kind()) {
                                                        case JsonKind.JsString => entry.id = f.asString().getValue()
                                                        case _ => ()
                                                    }
                                                }
                                                if (let Some(f) <- mo.get("name")) {
                                                    match (f.kind()) {
                                                        case JsonKind.JsString => entry.name = f.asString().getValue()
                                                        case _ => ()
                                                    }
                                                }
                                                if (let Some(f) <- mo.get("base_url")) {
                                                    match (f.kind()) {
                                                        case JsonKind.JsString => entry.baseUrl = f.asString().getValue()
                                                        case _ => ()
                                                    }
                                                }
                                                if (let Some(f) <- mo.get("api_key")) {
                                                    match (f.kind()) {
                                                        case JsonKind.JsString => entry.apiKey = f.asString().getValue()
                                                        case _ => ()
                                                    }
                                                }
                                                if (let Some(f) <- mo.get("temperature")) {
                                                    match (f.kind()) {
                                                        case JsonKind.JsFloat => entry.temperature = f.asFloat().getValue()
                                                        case JsonKind.JsInt => entry.temperature = Float64(f.asInt().getValue())
                                                        case _ => ()
                                                    }
                                                }
                                                if (let Some(f) <- mo.get("max_tokens")) {
                                                    match (f.kind()) {
                                                        case JsonKind.JsInt => entry.maxTokens = f.asInt().getValue()
                                                        case _ => ()
                                                    }
                                                }
                                                if (entry.id.size > 0) {
                                                    this.models.add(entry)
                                                }
                                            case _ => ()
                                        }
                                    }
                                }
                            case _ => ()
                        }
                    }
                case _ => ()
            }
        } catch (e: Exception) {
            eprintln("[cjh] settings.json 解析失败: ${e}")
        }
    }

    private func loadAuth(): Unit {
        if (!exists(this.authPath)) {
            return
        }
        try {
            let json = JsonValue.fromStr(String.fromUtf8(File.readFrom(this.authPath)))
            match (json.kind()) {
                case JsonKind.JsObject =>
                    let obj = json.asObject()
                    // 兼容多种字段名
                    for (key in ["api_key", "openai_api_key", "deepseek_api_key", "dashscope_api_key"]) {
                        if (let Some(v) <- obj.get(key)) {
                            match (v.kind()) {
                                case JsonKind.JsString =>
                                    let k = v.asString().getValue()
                                    if (k.size > 0 && this.apiKey.size == 0) {
                                        this.apiKey = k
                                    }
                                case _ => ()
                            }
                        }
                    }
                case _ => ()
            }
        } catch (e: Exception) {
            eprintln("[cjh] auth.json 解析失败: ${e}")
        }
    }

    /**
     * 环境变量覆盖（最高优先级）
     */
    private func applyEnvOverrides(): Unit {
        let key = readEnv("OPENAI_API_KEY") ?? readEnv("DEEPSEEK_API_KEY") ??
            readEnv("DASHSCOPE_API_KEY") ?? readEnv("CJH_API_KEY") ?? ""
        if (key.size > 0) {
            this.apiKey = key
        }
        let baseUrl = readEnv("CJH_BASE_URL") ?? readEnv("OPENAI_BASE_URL") ?? ""
        if (baseUrl.size > 0) {
            this.baseUrl = baseUrl
        }
        let model = readEnv("CJH_MODEL") ?? readEnv("OPENAI_MODEL") ?? ""
        if (model.size > 0) {
            this.model = model
        }
    }

    /**
     * 读取环境变量（经 EnvFfi 封装）
     */
    private static func readEnv(name: String): Option<String> {
        return EnvFfi.getenv(name)
    }
}
