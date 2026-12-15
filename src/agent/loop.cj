package cjh.agent

import std.collection.*
import cjlog.*
import stdx.encoding.json.*
import std.time.*
import cjllm.*
import cjh.tools.*
import cjllm.*
import cjcfg.*
import cjutil.*
import std.sync.*
import std.fs.*

/**
 * 后台摘要 pending 超时判据（纯函数，便于单测）
 *
 * `elapsedMs >= timeoutMs` 判过期（闭合边界，避免"永远差 1ms"的回收盲区）。
 * 为什么需要：`pendingCompact` 一旦永挂（网关长时间无响应、Future 永不完成），
 * `maybeTriggerBackgroundCompact` 的 `isSome() → return` 会让之后所有压缩全部失效。
 */
public func compactPendingStale(elapsedMs: Int64, timeoutMs: Int64): Bool {
    return elapsedMs >= timeoutMs
}

/**
 * 连续单工具轮次达到阈值时提示批量化（纯函数，便于单测）。
 *
 * 第 2 轮先温和提醒一次；模型仍每轮单调用时，第 5 轮再提醒一次（本回合最多两次）。
 * 只提示、不阻断：模型若确实只有一步可做，继续单调用也不会被惩罚。
 */
public func shouldRemindSingleToolTurn(streak: Int64, remindersSent: Int64): Bool {
    if (remindersSent == 0) {
        return streak >= 2
    }
    if (remindersSent == 1) {
        return streak >= 5
    }
    return false
}

public func singleToolReminder(streak: Int64): String {
    return "[System Notice] 你已连续 ${streak} 轮每轮只调用 1 个工具。若这些操作彼此独立，" +
        "必须在同一响应里批量发起（并行工具调用）；例如一次读多个已知文件、一次搜多个模式。" +
        "不要一轮只做一件，只有后一步的参数依赖前一步结果时才保持串行。"
}

/**
 * scope 模式下无法从参数静态证明写路径的工具类型。
 *
 * 声明式工具、插件工具、MCP 工具最终都在 cjh 进程外执行命令/脚本；其参数
 * schema 不承诺 `path`，即使声明 readOnly 也不能证明不会写文件（服务端/脚本
 * 自报的 readOnly 不是安全边界）。scope 非空时整类拒绝，避免换一个工具名
 * 就绕过写域。
 */
func isUnscopedExecSurface(tool: CjhTool): Bool {
    match (tool) {
        case _: DeclarativeTool => true
        case _: McpTool => true
        case _: PluginTool => true
        case _ => false
    }
}

/**
 * Agent 生命周期事件钩子（Claude Code 式，统一事件化）
 *
 * 事件触发点（Agent.run 内部）：
 *   - PreToolUse   工具执行前（payload: {tool, args}）
 *   - PostToolUse  工具执行后（payload: {tool, result}）
 *   - ChatDelta    流式文本增量（payload: {delta}）
 *   - Reasoning    思考增量（payload: {delta}）
 *   - Stop         回合完成（payload: {rounds, toolCalls, durationMs, reply}）
 *   - Interrupt    用户中断（payload: {}）
 *
 * 注册：agent.addHook(AgentHook.PreToolUse, { payload => ... })
 * 本阶段为通知型钩子（观察/联动）；阻断/改参由 onApproval 审批链承担。
 */
public enum AgentHook {
    | PreToolUse
    | PostToolUse
    | ChatDelta
    | Reasoning
    | Stop
    | Interrupt
}

/**
 * 事件名（注册表键）
 */
public func hookName(hook: AgentHook): String {
    match (hook) {
        case AgentHook.PreToolUse => return "PreToolUse"
        case AgentHook.PostToolUse => return "PostToolUse"
        case AgentHook.ChatDelta => return "ChatDelta"
        case AgentHook.Reasoning => return "Reasoning"
        case AgentHook.Stop => return "Stop"
        case AgentHook.Interrupt => return "Interrupt"
    }
}

/**
 * Agent 回合状态机：统一生命周期管理，消除状态残留 bug
 *
 * 状态转换：
 *   Idle → Running    run() 开始（beginRound 重置一切残留）
 *   Running → Interrupted  interrupt()（用户中断）
 *   Running/Interrupted → Idle  run() 结束（endRound，含异常路径 finally 兜底）
 *   Done 为回合完成标记（Interrupted 用于中断，Done 用于正常完成）
 *
 * run() 开头 beginRound / 结尾 finally endRound——所有出口（正常/中断/异常）
 * 统一清理，杜绝"interruptFlag 残留导致永不回复"类 bug。
 */
public enum RoundState {
    | Idle
    | Running
    | Interrupted
    | Done
}

/**
 * Agent 配置
 */
public class AgentConfig {
    public let systemPrompt: String
    public let maxIterations: Int64
    // 三域 capability 安全模型（未配置=宽松模式，全部允许）
    public let capability: Capability
    // S6 写域收窄（task scope 传入；空=不限）：executeGuarded 在 capability 之后
    // 追加 AND 判定——只收窄、绝不放宽；红线：不触碰 Capability 默认宽松语义
    public var writeScope: ArrayList<String> = ArrayList<String>()
    // 无人值守测试契约审批：settings 的 unattended_approval=tests 时打开。
    // 只对 testContractChangeReason 命中且落在测试文件的写操作生效；capability Deny 仍先拒绝。
    public var unattendedApproveTests: Bool = false
    // Compaction 阈值：消息条数超过该值触发历史摘要压缩（0=禁用，对齐 pi）
    public let compactThreshold: Int64
    // Compaction token 阈值：估算 prompt token 超过该值也触发压缩（0=禁用）
    // 消息条数阈值对长 tool_result 不敏感，token 估算兜底避免 prompt 膨胀
    public let compactTokenThreshold: Int64
    // 压缩时保留的最近消息条数
    public let compactKeep: Int64
    // 工具结果截断阈值（字符数，0 或负数=禁用截断）
    public let toolResultMaxChars: Int64
    // 落盘根目录：工具结果超长时完整内容写到此目录下 <sessionId>/<toolCallId>.txt
    public let spillDir: String
    // 当前会话 ID（用于落盘文件按会话隔离）
    public let sessionId: String
    // 仅裁剪发给模型的工具 schema；执行注册表保持完整，默认 all 保持兼容。
    public var toolProfile: String = "all"

    public init(systemPrompt: String, maxIterations: Int64) {
        this.systemPrompt = systemPrompt
        this.maxIterations = maxIterations
        this.capability = Capability()
        this.compactThreshold = 0
        this.compactTokenThreshold = 64000
        this.compactKeep = 6
        this.toolResultMaxChars = 6000
        this.spillDir = ""
        this.sessionId = ""
    }

    public init(systemPrompt: String, maxIterations: Int64, capability: Capability) {
        this.systemPrompt = systemPrompt
        this.maxIterations = maxIterations
        this.capability = capability
        this.compactThreshold = 0
        this.compactTokenThreshold = 64000
        this.compactKeep = 6
        this.toolResultMaxChars = 6000
        this.spillDir = ""
        this.sessionId = ""
    }

    public init(systemPrompt: String, maxIterations: Int64, capability: Capability,
        compactThreshold: Int64, compactKeep: Int64) {
        this.systemPrompt = systemPrompt
        this.maxIterations = maxIterations
        this.capability = capability
        this.compactThreshold = compactThreshold
        this.compactTokenThreshold = 64000
        this.compactKeep = compactKeep
        this.toolResultMaxChars = 6000
        this.spillDir = ""
        this.sessionId = ""
    }

    public init(systemPrompt: String, maxIterations: Int64, capability: Capability,
        compactThreshold: Int64, compactKeep: Int64,
        toolResultMaxChars: Int64, spillDir: String, sessionId: String) {
        this.systemPrompt = systemPrompt
        this.maxIterations = maxIterations
        this.capability = capability
        this.compactThreshold = compactThreshold
        this.compactTokenThreshold = 64000
        this.compactKeep = compactKeep
        this.toolResultMaxChars = toolResultMaxChars
        this.spillDir = spillDir
        this.sessionId = sessionId
    }

    public init(systemPrompt: String, maxIterations: Int64, capability: Capability,
        compactThreshold: Int64, compactTokenThreshold: Int64, compactKeep: Int64,
        toolResultMaxChars: Int64, spillDir: String, sessionId: String) {
        this.systemPrompt = systemPrompt
        this.maxIterations = maxIterations
        this.capability = capability
        this.compactThreshold = compactThreshold
        this.compactTokenThreshold = compactTokenThreshold
        this.compactKeep = compactKeep
        this.toolResultMaxChars = toolResultMaxChars
        this.spillDir = spillDir
        this.sessionId = sessionId
    }
}

/**
 * 任务状态
 */
public enum TodoStatus {
    | Pending    // 待处理
    | InProgress // 进行中
    | Completed  // 已完成
}

/**
 * 任务项（Agent 内置任务管理，对齐 Claude Code TodoWrite）
 */
public class TodoItem {
    public let id: Int64
    public var content: String
    public var status: TodoStatus

    public init(id: Int64, content: String) {
        this.id = id
        this.content = content
        this.status = TodoStatus.Pending
    }
}

/**
 * 续跑防护策略（「任务没做完就收场」）
 *
 * 实测故障（用户 h5 小游戏会话，日志 `Agent.run 正常结束: 2 rounds, 1 tools`）：
 * 模型回一条**只有文本、没有工具调用**的答复（"测试已重写，现在运行验证："），
 * runLoop 便把它当回合正常结束——待办 #3 还挂在 InProgress，用户得追问
 * "结束了吗"才继续。退出判定缺一道闸，不是看门狗、不是轮次上限。
 *
 * 判据三条，都很硬：
 *   1. 有待办在 InProgress（模型自己声明"正在做"）→ 一定续跑
 *   2. 上一批工具调用里有失败（isError / 非零退出码）→ 一定续跑
 *      这条不依赖措辞、也不依赖模型是否用待办（推理型模型常常不用 todo_write）：
 *      2026-11-06 真实 provider 长任务实测，模型拿到自测 `exit code: 1` 后只回一句
 *      「发现真实 bug：…修复 spawnWalls，要求整段有效才计入并重试。」就收场，
 *      bug 没修、没给用户最终答复。旧的两条判据全漏（无待办 + 句号收尾）。
 *   3. 文本是"承接句"（以冒号收尾且不长，"现在运行验证：" 这种）→ 续跑
 * 刻意**不**把"本轮新增的 Pending 待办"算作未收尾：模型常先列计划再干活，
 * 若把 Pending 当未完成，`--mock` 端到端（先 todo_write 三条再派子代理）会被
 * 多续跑两轮，pty 断言的轮数全部失真；而遗留 Pending 还会把用户新问的无关问题
 * 拽回旧任务。实测两次"静默收场"都是 InProgress 待办 + 冒号承接句，两条覆盖。
 *
 * 预算是硬的（MAX_NUDGES）：模型若一直交承接句也必须收场，不能自旋。
 */
/**
 * 轮次预算撞到软顶时的决策（见 ContinuationPolicy.capAction）
 */
public enum CapAction {
    | Extend    // 还有未完成待办 + 段数没用尽 → 续一段预算，接着做
    | WrapUp    // 该收尾了：活干完了，或段数已用尽（预算必须有界，不能自旋）
}

public class ContinuationPolicy {
    /** 单回合最多续跑次数（预算耗尽即结束，防自旋） */
    public static let MAX_NUDGES: Int64 = 2
    /** 承接句长度上限：更长的文本视为正式答复/总结，不再当"我要继续" */
    public static let LEAD_IN_MAX_CHARS: Int64 = 400
    /**
     * 轮次预算最多分几段（含首段）：撞软顶时若有未完成待办就续一段。
     * 上限 3 段——预算必须有界，否则"续段"等于把 maxIterations 变成摆设。
     */
    public static let MAX_SEGMENTS: Int64 = 3

    /**
     * 撞软顶时的决策（纯函数，便于单测）。
     *
     * 老行为只有一条路：撞 maxIterations 就注入"立即总结收尾"，模型遂交一份
     * 「任务中止·任务未完成」。真实长任务里，50 轮常常被**探索**吃光（读源码、
     * 分批 sed 切片），此时活没干完但预算没了——正确做法是续一段预算接着做，
     * 而不是让用户看到"异常结束"。
     *
     * @param segmentsDone 已用段数（首段=1）
     * @param maxSegments 允许的总段数上限
     * @param openTodos 未完成（非 Completed）待办数——任何未完成项都算活没干完
     */
    public static func capAction(segmentsDone: Int64, maxSegments: Int64, openTodos: Int64): CapAction {
        if (openTodos > 0 && segmentsDone < maxSegments) {
            return CapAction.Extend
        }
        return CapAction.WrapUp
    }

    /**
     * 本段预算只剩最后几轮时是否该提前提示。
     * 到软顶才说"立即总结"往往已经浪费了一轮探索；提前 WARN_WINDOW 轮
     * 让模型把当前步骤收束，而不是再开新坑。
     */
    public static let WARN_WINDOW: Int64 = 5
    /** 小预算不提示：5 轮窗口会覆盖大半程，提醒反而变成噪音（默认 50 轮才提示）。 */
    public static let MIN_WARN_SEG_CAP: Int64 = 20

    public static func shouldWarnRoundBudget(iterations: Int64, segCap: Int64): Bool {
        if (segCap < ContinuationPolicy.MIN_WARN_SEG_CAP) {
            return false
        }
        if (iterations <= 0 || iterations >= segCap) {
            return false
        }
        return segCap - iterations <= ContinuationPolicy.WARN_WINDOW
    }

    /** 提前收束提示正文（不改变硬预算，只调整优先级）。 */
    public static func budgetWarningNotice(remaining: Int64, segCap: Int64): String {
        var notice = "[System Notice] 本段轮次预算只剩 ${remaining} 轮（本段上限累计 ${segCap} 轮）。\n"
        notice += "不要再开启新的探索：完成当前正在做的步骤，优先产出可验证结果（跑测试/构建/给出结论）。\n"
        notice += "如果确实做不完，在最终答复里明确列出剩余步骤，不要假装完成。"
        return notice
    }

    /** 续段指令正文（列出未完成待办 + 禁止重复已完成的工作） */
    public static func segmentNotice(open: ArrayList<TodoItem>, segment: Int64, totalSegments: Int64,
        segCap: Int64): String {
        var notice = "[System Notice] 轮次预算已续：这是本任务的第 ${segment}/${totalSegments} 段预算（本段可用轮次累计至 ${segCap} 轮）。\n"
        notice += "上一段预算用在了探索上，任务还没做完。未完成待办：\n"
        for (t in open) {
            let st = match (t.status) {
                case TodoStatus.Pending => "pending"
                case TodoStatus.InProgress => "in_progress"
                case TodoStatus.Completed => "completed"
            }
            notice += "  #${t.id} [${st}] ${t.content}\n"
        }
        notice += "接着做：不要再重读已经读过的文件、不要重复列一遍计划、不要重述已完成的工作。\n"
        notice += "读文件一律用 read_file（可带 offset/limit/ranges 一次取多段），不要再用 bash 的 sed/head/tail 分段扫源码。\n"
        notice += "推进到下一个可见产物，做完后把对应待办标为 completed，再给最终答复。"
        return notice
    }

    /** 文本是否以冒号收尾（"现在运行验证："这种承接句） */
    public static func endsWithLeadIn(text: String): Bool {
        let t = text.trimAscii()
        if (t.size == 0 || t.size > ContinuationPolicy.LEAD_IN_MAX_CHARS) {
            return false
        }
        return t.endsWith("：") || t.endsWith(":")
    }

    /**
     * 是否需要注入续跑指令。
     * @param text 本轮模型的纯文本答复
     * @param hasInProgress 是否存在 InProgress 待办
     * @param lastToolFailed 上一批工具调用里是否有失败（isError）
     * @param hasUnfinishedBgTask 是否存在未收割的后台任务（issue #20）
     */
    public static func needsContinuation(text: String, hasInProgress: Bool, lastToolFailed: Bool,
        hasUnfinishedBgTask: Bool): Bool {
        if (hasInProgress) {
            return true
        }
        // 结构性判据：工具刚失败，模型却只回一句"我来修…"就收束。
        // 与措辞无关、与是否用待办无关——真实会话里模型既没建待办，也不是冒号收尾。
        if (lastToolFailed) {
            return true
        }
        // issue #20：bash_start 起了后台任务但模型直接纯文本收尾，任务永远不被收割。
        // 无头模式尤其致命：shutdownBackgroundTasks 会把它当运行中任务误杀（issue #21）。
        if (hasUnfinishedBgTask) {
            return true
        }
        return ContinuationPolicy.endsWithLeadIn(text)
    }

    /** 续跑指令正文（列出未完成待办 + 明确禁止交说明性答复） */
    public static func nudgeNotice(open: ArrayList<TodoItem>, round: Int64, toolFailed: Bool): String {
        var notice = "[System Notice] 你还没有完成任务，不要结束回合：\n"
        for (t in open) {
            let st = match (t.status) {
                case TodoStatus.Pending => "pending"
                case TodoStatus.InProgress => "in_progress"
                case TodoStatus.Completed => "completed"
            }
            notice += "  #${t.id} [${st}] ${t.content}\n"
        }
        if (toolFailed) {
            notice += "上一批工具调用返回了失败（结果标记 isError / 非零退出码），问题还没有解决，不要就此收束。\n"
        }
        notice += "说明性回复（「接下来要做…」「现在运行验证：」这类话）不等于完成，也不会被执行。\n"
        notice += "请立刻调用工具继续执行；做完后把对应待办标为 completed，再给最终答复。\n"
        notice += "（第 ${round}/${ContinuationPolicy.MAX_NUDGES} 次续跑提醒）"
        return notice
    }

    /**
     * 只输出思考、正文为空时的续写指令。
     *
     * 推理型模型（思考模式）会把整个响应花在思维链上，正文留空、也没有 tool_calls。
     * 这**不是**"空响应"：模型确实在工作，只是没把结论落成正文。此时重跑整轮
     * 等于把同一段长思考再交一遍卷（实测两次空转约 158s／回合 590s），
     * 而且"你上一条回复为空"这种措辞对它是误导——它明明想了很多。
     * 正确指令是：别重复推导，直接给正文或直接调工具。
     */
    public static func reasoningOnlyNotice(round: Int64): String {
        var notice = "[System Notice] 你上一轮只输出了思考内容，没有给出正文或工具调用。\n"
        notice += "思考内容不会被执行，也不构成对用户的答复。请立刻按下面二选一：\n"
        notice += "  1. 需要动手 → 直接调用工具（不要重复推导已经想清楚的部分）；\n"
        notice += "  2. 不需要动手 → 直接给出面向用户的最终答复正文（简洁，不要复述思考过程）。\n"
        notice += "（第 ${round}/${ContinuationPolicy.MAX_NUDGES} 次续写提醒）"
        return notice
    }
}

/**
 * 回合内排队输入「边界注入」策略（方案 2，安全版 steer）。
 *
 * 语义：忙时提交的消息只进 TUI 队列，不打断当前回合；Agent 在**一轮工具批次执行完、
 * 下一轮请求前**这个天然边界取**一条**注入当前回合，用户补充要求不必等整回合结束。
 *
 * 与 v1.3.22 旧 steer 的两处关键区别（旧行为实测吞任务，v1.6.9 曾整段关闭）：
 *  1. 不在"还没跑过任何工具"的时候注入——那时会话里同时出现两条 user 消息，模型会
 *     按后一条作答，先发的任务直接消失（用户实测：先发「生成 h5 小游戏」、紧接着
 *     「郑州天气」，只跑了天气）；
 *  2. 一次边界只注入一条，**不排空队列**——多条连发时逐条并入，而不是一次性砸进去。
 *
 * 注入文本带框架抬头（NOTICE_HEAD），明确"原任务仍有效、不要中途切换后忘掉"，
 * 避免模型把补充要求当成替换指令。
 */
public class SteerPolicy {
    /** 注入消息抬头：测试与排障据此区分"排队补充"与普通 user 消息 */
    public static const NOTICE_HEAD: String = "[System Notice] 用户在你执行期间发来一条补充要求（排队消息）"

    /**
     * 本边界是否应注入。
     * @param interrupted 本回合已被请求中断（中断优先：消息留给下一回合，不塞进被中断的回合）
     * @param toolCallsThisRound 本轮工具调用数（>0 才构成"工具批次完成"这个边界）
     */
    public static func shouldInject(interrupted: Bool, toolCallsThisRound: Int64): Bool {
        if (interrupted) {
            return false
        }
        return toolCallsThisRound > 0
    }

    /** 注入消息正文：抬头 + 原文 + 三条处理原则（防"补充要求顶替原任务"） */
    public static func injectNotice(queued: String, round: Int64): String {
        var notice = SteerPolicy.NOTICE_HEAD + "，原文如下：\n"
        notice += "---\n"
        notice += queued
        notice += "\n---\n"
        notice += "处理原则：\n"
        notice += "  1. 不要丢弃、也不要重启当前任务——已完成的步骤保留，未完成的待办继续做完；\n"
        notice += "  2. 若这条补充要求与当前任务相关，直接并入接下来的执行步骤；\n"
        notice += "  3. 若它是另一个独立任务，先把当前任务收尾，并在答复里明确说明接下来处理这条，不要中途切换后忘掉原任务。\n"
        notice += "（第 ${round} 轮工具批次后注入）"
        return notice
    }
}

/**
 * 回合内只读工具缓存条目。
 *
 * 除结果本身外记录被读路径的 mtime：Agent 自己的写工具会整表失效，但用户/外部
 * 进程在本回合中途改文件不会经过 Agent——命中前 stat 一次，mtime 变了就重读。
 */
class ToolCacheEntry {
    public let result: ToolResult
    public let path: String
    public let mtime: Option<DateTime>
    public let size: Option<Int64>

    public init(result: ToolResult, path: String, mtime: Option<DateTime>, size: Option<Int64>) {
        this.result = result
        this.path = path
        this.mtime = mtime
        this.size = size
    }
}

/**
 * 单次 Agent.run 的统计摘要（回合总结条数据源）
 */
public class RunSummary {
    public var rounds: Int64 = 0           // LLM 调用轮数
    public var toolCalls: Int64 = 0        // 工具调用总数
    public var durationMs: Int64 = 0       // 总耗时（毫秒）
    // 耗时拆分：模型请求（含流式等待）与工具批次（并发按实际墙钟累加）
    public var modelMs: Int64 = 0
    public var toolMs: Int64 = 0
    public var promptTokens: Int64 = 0     // 输入 token 累计
    public var completionTokens: Int64 = 0 // 输出 token 累计
    public var cachedTokens: Int64 = 0     // 缓存命中 token 累计
    public var reply: String = ""          // 最终文本答复
    // 失败信号（失败必须有结构化出口：渠道据此推 error 帧，而不是只发一个空 done）
    public var errorCode: String = ""      // 空 = 本回合没有失败
    public var errorMessage: String = ""   // 人能读的说明（不含密钥）
    public var errorRetryable: Bool = false // 原样重试是否有意义
    // 最终文本回复是否被上游 max_tokens 截断（对外信号：done 帧可选键 truncated）
    public var truncated: Bool = false
    // V2d 并发性能基线
    public var parallelBatches: Int64 = 0  // 并发执行的批次数
    public var parallelSavedMs: Int64 = 0  // 并发相比串行节省的毫秒数
    public var maxParallelism: Int64 = 0   // 最大并发度（单组最多工具数）
    // 回合内只读工具缓存命中次数（重复 read_file/grep/glob/list_dir 被直接回填的次数）
    public var toolCacheHits: Int64 = 0

    public init() {}

    /**
     * 缓存命中率（0-100，prompt_tokens=0 时返回 0）
     */
    public func cacheHitRate(): Int64 {
        if (this.promptTokens == 0) {
            return 0
        }
        return this.cachedTokens * 100 / this.promptTokens
    }

    /**
     * 总 token 用量
     */
    public func totalTokens(): Int64 {
        return this.promptTokens + this.completionTokens
    }
}

/**
 * 单轮性能快照（状态行与 /stats 的可观测数据源）。
 *
 * modelMs = 该轮 LLM 请求墙钟；toolMs = 该轮工具批次墙钟（并发组按实际耗时，
 * 不是各工具耗时之和，避免把并行算成串行）。token 为该轮 prompt/completion/cached。
 */
public class RoundMetrics {
    public let round: Int64
    public let modelMs: Int64
    public let toolMs: Int64
    public let promptTokens: Int64
    public let completionTokens: Int64
    public let cachedTokens: Int64

    public init(round: Int64, modelMs: Int64, toolMs: Int64,
        promptTokens: Int64, completionTokens: Int64, cachedTokens: Int64) {
        this.round = round
        this.modelMs = modelMs
        this.toolMs = toolMs
        this.promptTokens = promptTokens
        this.completionTokens = completionTokens
        this.cachedTokens = cachedTokens
    }

    public func cacheHitRate(): Int64 {
        if (this.promptTokens == 0) {
            return 0
        }
        return this.cachedTokens * 100 / this.promptTokens
    }
}

/**
 * 子代理工具事件（结构化）。
 *
 * 旧 `onSubagentEvent(id, kind, text)` 只带一行展示文本，渠道拿不到工具参数 /
 * 结果 / diff，也就无法按 agent_id 做多列富渲染（Web 端曾把所有子代理工具
 * 混进主对话流）。本类型把字段原样交给渠道，TUI 仍可继续用旧回调。
 */
public class SubagentToolEvent {
    public let agentId: Int64
    public let label: String
    public let kind: String       // "tool_start" | "tool_result"
    public let name: String
    public let args: JsonObject
    public let result: String
    public let isError: Bool
    public let diff: ?DiffInfo

    public init(agentId: Int64, label: String, kind: String, name: String,
        args: JsonObject, result: String, isError: Bool, diff: ?DiffInfo) {
        this.agentId = agentId
        this.label = label
        this.kind = kind
        this.name = name
        this.args = args
        this.result = result
        this.isError = isError
        this.diff = diff
    }
}

/**
 * Agent 主循环：消息历史 → LLM → 工具调用 → 结果回填 → 循环
 *
 * 流程：
 * 1. 把 messages + 工具 schema 发给 LLM
 * 2. 若响应含工具调用：执行工具，把结果作为 tool 消息回填，继续循环
 * 3. 若响应为纯文本：作为最终答复返回
 */
public class Agent {
    // 实例 ID（fork 树语义）：注销子代理按 ID 匹配（仓颉无 === 引用相等），
    // 后续 Web 协议树状呈现（agent_id）也用它
    private static var agentIdCounter: Int64 = 0
    private static let agentIdLock: Mutex = Mutex()
    public let agentId: Int64
    private var provider: LlmProvider
    private let tools: ToolRegistry
    private let config: AgentConfig
    private var messages: ArrayList<ChatMessage>

    public init(provider: LlmProvider, tools: ToolRegistry, config: AgentConfig) {
        Agent.agentIdLock.lock()
        try {
            Agent.agentIdCounter += 1
            this.agentId = Agent.agentIdCounter
        } finally {
            Agent.agentIdLock.unlock()
        }
        this.provider = provider
        this.tools = tools
        this.config = config
        this.messages = ArrayList<ChatMessage>()
        this.messages.add(ChatMessage("system", config.systemPrompt))
    }
    // 上一轮 LLM 响应的真实 prompt token（usage.promptTokens）。
    // 压缩触发用它而非字符估算——估算对中文/JSON 开销严重低估（实测 6.5x 偏差），
    // 真实用量是 provider 已返回的精确值。0=尚未有测量（首轮前）。
    private var lastPromptTokens: Int64 = 0
    // 中断标志（P0-2）：用户 Ctrl+C 请求中断当前任务轮次。
    // 线程安全（主线程 handleKey 设置，agent 线程轮询检查）。
    private var interruptFlag: Bool = false
    private var interruptLock: Mutex = Mutex()
    // 被父回合放弃（S4 墙钟超时）：线程杀不掉，但必须阻止它在超时后继续起新工具
    // （否则写文件/起进程会在父已收场后落地）。与 interrupt 分开：中断是"尽快收场"，
    // 放弃是"结果已无人接收，禁止再产生副作用"。
    private var abandonFlag: Bool = false
    // P1b：messages 换装锁——后台摘要任务持锁做"快照 → 换装"，
    // 主循环 loadHistory/换装同样持锁，保证快照与换装的原子性（避免换装旧列表）
    private var compactLock: Mutex = Mutex()
    // 技能/AGENTS.md 热刷新（Web /api/skills/reload）：回合运行中不能改 messages，
    // 先记在这里，下回合 beginRound 时换装 system 消息
    private var pendingSystemPrompt: Option<String> = None
    // P1b 后台压缩状态：pending 摘要任务（None=无）；auto 模式（None/SyncFallback）
    private var pendingCompact: Option<Future<String>> = None
    // 后台摘要起始时刻：超时回收用。网关无响应时 Future 永不完成，
    // 不回收则 pendingCompact 永远 Some → 之后不再触发压缩 + 状态栏 Compacting… 永挂
    private var compactPendingSince: Option<DateTime> = None
    private var autoCompactMode: String = "None"
    // P1b 模式终态标记：本 run 是否触发过后台摘要 / 是否完成过一次换装
    // （mode 推导：pending 在=Async；否则曾换装=AsyncApplied；否则 SyncFallback/None）
    private var compactTriggeredOnce: Bool = false
    private var compactAppliedOnce: Bool = false
    // 回合状态（状态机：Idle/Running/Interrupted/Done）
    private var roundState: RoundState = RoundState.Idle
    // 已完成的轮次数（异常出口时记录，供 summary 展示）
    private var roundsCompleted: Int64 = 0
    // 摘要专用快模型（P1-5 模型路由）：compaction 摘要走快模型，None=复用主 provider
    private var summaryProvider: Option<LlmProvider> = None
    // 内置任务列表（对齐 Claude Code TodoWrite，TUI Tasks 面板数据源）
    private var todos: ArrayList<TodoItem> = ArrayList<TodoItem>()
    private var nextTodoId: Int64 = 1
    // 插件管理器（V2b Step 2：事件钩子；None 时跳过钩子调用）
    private var pluginManager: ?PluginManager = None
    // 任务简报上下文（方案 §5）：本会话触碰过的文件路径（工具调用时提取），
    // 供 task 子代理简报使用；touchedLock 保护（并发子代理线程读取）
    private var touchedFiles: HashSet<String> = HashSet<String>()
    private var touchedLock: Mutex = Mutex()
    // 子代理登记（中断传播，方案 §7）：父 interrupt() 下传所有登记中的子代理，
    // spawnSubagent fork 时登记、finally 注销；childLock 保护（并发 task 线程读写）
    private var childAgents: ArrayList<Agent> = ArrayList<Agent>()
    private var childLock: Mutex = Mutex()
    // 回合内只读工具结果缓存（工具名+参数键）：同一读在长任务里被反复调用时
    // 直接回填上次结果，省一次磁盘遍历/正则扫描。只缓存 read_file/grep/glob/list_dir，
    // 且仅当工具仍声明 isReadOnly；任何写工具执行后整表失效（见 invalidateToolCache）。
    private var toolCache: HashMap<String, ToolCacheEntry> = HashMap<String, ToolCacheEntry>()
    private let toolCacheLock: Mutex = Mutex()
    private var toolCacheHits: Int64 = 0

    // 事件回调（供 TUI/CLI 展示）
    public var onDelta: (String) -> Unit = { _ => }
    public var onReasoning: (String) -> Unit = { _ => }
    public var onToolStart: (String, JsonObject) -> Unit = { _, _ => }
    public var onToolResult: (String, ToolResult) -> Unit = { _, _ => }
    // 带精确耗时的结果回调（--mode json 需要每工具 duration_ms；
    // 旧 onToolResult 由调用方用 DateTime 自行配对，并行同名时会错位）
    public var onToolResultTimed: (String, ToolResult, Int64) -> Unit = { _, _, _ => }
    public var onAssistantText: (String) -> Unit = { _ => }
    // 状态回调（TUI 实时状态行用）
    public var onThinking: () -> Unit = { => }
    public var onTokens: (Int64) -> Unit = { _ => }
    // 流式逐帧 token 估算回调（思考过程中实时更新动态状态栏）
    public var onTokenEstimate: (Int64) -> Unit = { _ => }
    // 审批回调：危险操作需人工确认时调用，返回 true=同意执行（默认拒绝）
    public var onApproval: (String, JsonObject, String) -> Bool = { _, _, _ => false }
    // 任务变更回调（TUI Tasks 面板实时刷新）
    public var onTodosChanged: () -> Unit = { => }
    // Compaction 状态通知：true=后台/同步压缩开始（状态栏显示 Compacting…），
    // false=结束（应用成功、放弃或回退完成）。聊天流不再插压缩提示（用户反馈干扰），
    // 状态展示收敛到状态栏
    public var onCompact: (Bool) -> Unit = { _ => }
    // 子代理调度器（S3：TUI Agents 面板数据源；S4 并发/预算闸门载体）——
    // 由装配层（entries）创建后注入；None = 无调度（测试直连场景）
    public var subagentScheduler: Option<SubagentScheduler> = None
    // 子代理行事件回调（S3d 焦点转发用）：(agentId, kind: tool_start|tool_result, text)
    // 硬规则：子代理 onDelta 绝不转发（OutputView 单流会撕行），只转发整行事件
    public var onSubagentEvent: (Int64, String, String) -> Unit = { _, _, _ => }
    // 结构化子代理工具事件（Web 多列渲染用）：参数/结果/diff 与主回合工具同形，
    // 由装配层 spawnSubagent 在子代理 onToolStart/onToolResult 时转发。
    public var onSubagentTool: (SubagentToolEvent) -> Unit = { _ => }
    // 每轮一次的轮次/用量回调（S3 修实测卡死）：(rounds, promptTokens, completionTokens, cachedTokens)。
    // 面板刷新必须挂这里（每轮一次、provider 无关），不能挂 onTokenEstimate（每 SSE chunk 一次）
    public var onRoundTick: (Int64, Int64, Int64, Int64) -> Unit = { _, _, _, _ => }
    // 每轮性能回调（模型/工具墙钟 + 该轮 token/缓存）：TUI 状态行与 /stats 用；
    // 在工具批次回填后（或纯文本收尾时）触发一次，round 单调递增。
    public var onRoundMetrics: (RoundMetrics) -> Unit = { _ => }
    // 回合结束回调（渲染回合总结条：轮数/工具数/耗时/token用量/缓存命中率）
    public var onRunComplete: (RunSummary) -> Unit = { _ => }
    /**
     * 回合内排队输入源（方案 2「边界 steer」，策略见 SteerPolicy）。
     * 装配层（entries.cj）接到 TUI 的 dequeueInput()：Agent 在**每轮工具批次执行完、
     * 下一轮请求前**取一条注入当前回合，用户的补充要求不必等整回合结束。
     * 默认 `{ => None }`：子代理等不接队列的实例零开销、不会抢用户消息。
     * （历史：v1.3.22 旧 steer 在每轮请求前排空队列、第 1 轮也注入，连发两条时先发的
     *  任务被打乱/吞掉，v1.6.9 整段关闭改为回合结束才发送；本方案是它的安全版。）
     */
    public var queuedInputSource: () -> Option<String> = { => None }

    // ==================== Agent 事件钩子（Claude Code 式，统一事件化 + 外部扩展）====================
    // 内部回调（onX）负责 UI 展示；hook 是外部注册点（插件/工具/宿主代码），
    // 事件触发时两者都会执行（hook 广播在内部回调之后）。
    // 事件 payload 统一为 JsonObject，便于外部处理与未来脚本化。
    // 说明：本阶段为通知型钩子（观察/记录/联动）；阻断/改参能力（Claude Code
    // PreToolUse 可拒绝）由 onApproval 审批链承担，二期可扩展返回值传播。
    public var hookHandlers: HashMap<String, ArrayList<(JsonObject) -> Unit>> = HashMap<String, ArrayList<(JsonObject) -> Unit>>()

    /**
     * 注册事件钩子（可多 handler，按注册顺序触发）
     */
    public func addHook(hook: AgentHook, handler: (JsonObject) -> Unit): Unit {
        let key = hookName(hook)
        if (this.hookHandlers.contains(key)) {
            this.hookHandlers.get(key).getOrThrow().add(handler)
        } else {
            var list = ArrayList<(JsonObject) -> Unit>()
            list.add(handler)
            this.hookHandlers.add(key, list)
        }
    }

    /**
     * 广播事件钩子（通知型）：遍历注册的 handler，异常隔离（单个 handler 失败不影响其他）
     */
    private func fireHooks(hook: AgentHook, payload: JsonObject): Unit {
        let key = hookName(hook)
        if (!this.hookHandlers.contains(key)) {
            return
        }
        let handlers = this.hookHandlers.get(key).getOrThrow()
        for (h in handlers) {
            try {
                h(payload)
            } catch (e: Exception) {
                Log.error("Agent hook ${hookName(hook)} handler 异常: ${e}", e)
            }
        }
    }

    /**
     * 请求中断当前任务（P0-2）：设置中断标志，agent 在轮次间/工具执行后
     * 检查并停止循环，保留已完成的工作。线程安全。
     */
    public func interrupt(): Unit {
        this.interruptLock.lock()
        try {
            this.interruptFlag = true
            // 状态联动：运行中中断 → Interrupted
            match (this.roundState) {
                case RoundState.Running => this.roundState = RoundState.Interrupted
                case _ => ()
            }
        } finally {
            this.interruptLock.unlock()
        }
        // 主动关闭当前 LLM 流连接：打断阻塞的流读取（否则中断要等 readTimeout
        // 才生效，用户看到"正在停止…"一直挂着、消息排队僵持）
        try {
            this.provider.abort()
        } catch (e: Exception) {
            Log.warn("Agent.interrupt abort provider 异常: ${e}")
        }
        // 诊断：确认中断请求到达 agent 层（排查"中断发出但回合不结束"）
        Log.warn("Agent.interrupt 已请求：interruptFlag=true + abort() 已调用")
        // 工具侧中断传播：工具执行期间不查 interruptFlag（它只在轮次间/工具返回后
        // 被检查），所以 bash 长命令、find 遍历这类"卡在工具里"的中断请求原本要等
        // 工具自己返回才生效 —— 实测 2026-11-06 15:55:09 打出这句后再无日志，回合
        // 从未结束。InterruptGate 由 BashSession 每 50ms 轮询一次，置位即杀会话。
        InterruptGate.request()
        // 中断传播（方案 §7）：Ctrl+C / Web cancel 杀整棵树——
        // 登记中的子代理同置中断标志并 abort（异常隔离：单个子代理失败不影响其余）
        this.childLock.lock()
        try {
            for (c in this.childAgents) {
                try {
                    c.interrupt()
                } catch (e: Exception) {
                    Log.warn("子代理中断传播异常: ${e}")
                }
            }
        } finally {
            this.childLock.unlock()
        }
    }

    /**
     * 回合开始：统一重置状态（清除中断残留，状态 Running）
     */
    private func beginRound(): Unit {
        this.interruptLock.lock()
        try {
            this.interruptFlag = false
            this.roundState = RoundState.Running
            this.roundsCompleted = 0
        } finally {
            this.interruptLock.unlock()
        }
        // 技能/AGENTS.md 热刷新：上一回合运行中收到的提示词在这里换装，
        // 保证 provider 读 messages 时不会与写并发
        this.applyPendingSystemPrompt()
        // 工具中断门同批清零：上一回合若在工具执行中被中断，门可能仍置位——
        // 留着会让下回合第一条 bash 命令立刻自杀（见 BashSession 的轮询）
        InterruptGate.clear()
        // 回合严格隔离：上一回合的读结果不能跨回合复用（文件可能已被用户/外部进程改动）
        this.resetToolCache()
        // S4：回合级 token 归账清零（预算闸门按回合计）
        match (this.subagentScheduler) {
            case Some(s) => s.resetTurn()
            case None => ()
        }
    }

    /**
     * 当前已完成轮次（只读展示用；面板按轮刷新数据源）。
     * 故意不加锁：轮次是单调计数，展示竞态无害（最多旧一轮）。
     */
    public func currentRounds(): Int64 {
        return this.roundsCompleted
    }

    /**
     * 回合结束：统一清理（正常/中断/异常所有出口，状态回 Idle）
     */
    private func endRound(): Unit {
        this.interruptLock.lock()
        try {
            this.interruptFlag = false
            // 记录最终状态（Done/Interrupted），随后回 Idle 供下一轮
            match (this.roundState) {
                case RoundState.Running => this.roundState = RoundState.Done
                case _ => ()
            }
            this.roundState = RoundState.Idle
        } finally {
            this.interruptLock.unlock()
        }
        // 工具中断门随回合收尾清零（issue #17）：门是进程级静态旗标，先前只在
        // beginRound() 清——若中断请求落在回合间隙（如 web 端对空闲会话 cancel、
        // 或另一会话的 cancel 全局置位），下一回合开始前每条 bash 都会被判中断。
        // 中断已被本回合消费（或未发生），收尾即清，别留到下一个回合才兜底。
        InterruptGate.clear()
    }

    /**
     * 当前回合状态（测试/诊断用）
     */
    public func getRoundState(): RoundState {
        this.interruptLock.lock()
        try {
            return this.roundState
        } finally {
            this.interruptLock.unlock()
        }
    }

    /**
     * 是否已请求中断（agent 循环轮询）
     */
    public func isInterrupted(): Bool {
        this.interruptLock.lock()
        try {
            return this.interruptFlag
        } finally {
            this.interruptLock.unlock()
        }
    }

    /**
     * 父回合已超时收场：放弃该子代理，禁止其继续产生工具副作用。
     *
     * 仓颉线程无法安全 kill；这里只关"新工具"这扇门。已在执行的工具无法撤销
     * （例如 bash 已起的进程），调用方仍需配合 interrupt + 收尾。
     */
    public func abandon(): Unit {
        this.interruptLock.lock()
        try {
            this.abandonFlag = true
        } finally {
            this.interruptLock.unlock()
        }
    }

    public func isAbandoned(): Bool {
        this.interruptLock.lock()
        try {
            return this.abandonFlag
        } finally {
            this.interruptLock.unlock()
        }
    }

    /**
     * 登记在跑子代理（中断传播用；spawnSubagent fork 时登记，finally 注销）
     */
    public func registerChild(child: Agent): Unit {
        this.childLock.lock()
        try {
            this.childAgents.add(child)
        } finally {
            this.childLock.unlock()
        }
    }

    /**
     * 注销子代理（按 agentId 匹配；重建列表避免依赖 ArrayList.remove 的重载差异）
     */
    public func unregisterChild(child: Agent): Unit {
        this.childLock.lock()
        try {
            var kept = ArrayList<Agent>()
            for (c in this.childAgents) {
                if (c.agentId != child.agentId) {
                    kept.add(c)
                }
            }
            this.childAgents = kept
        } finally {
            this.childLock.unlock()
        }
    }

    /**
     * 钩子豁免白名单：这些工具的结果不应被 on_tool_result 钩子（log-pruner）裁剪
     * - web_fetch/web_search：结构化抓取正文需完整传给 LLM
     * - read_file：按需读取（offset/limit 控制量），截断导致反复重读
     */
    public static func isHookExempt(toolName: String): Bool {
        return toolName == "web_fetch" || toolName == "web_search" ||
            toolName == "read_file"
    }

    /**
     * 运行时切换 provider（/model 命令；历史保留）
     */
    public func setProvider(p: LlmProvider): Unit {
        this.provider = p
    }

    /**
     * 设置摘要专用快模型（P1-5）：compaction 摘要/子代理摘要走快模型，
     * 降低摘要调用耗时（实测主模型摘要 10-100s）
     */
    public func setSummaryProvider(p: LlmProvider): Unit {
        this.summaryProvider = Some(p)
    }

    /**
     * 获取 provider（子代理派发用）
     */
    public func getProvider(): LlmProvider {
        return this.provider
    }

    /**
     * 获取工具注册表（子代理派发用）
     */
    public func getTools(): ToolRegistry {
        return this.tools
    }

    /**
     * 获取消息历史（子代理结果提取用）
     */
    public func getMessages(): ArrayList<ChatMessage> {
        return this.messages
    }

    /**
     * 触碰文件快照（S7 归账：子代理结束时经 filesTouched 导出给父）
     */
    public func getTouchedFiles(): ArrayList<String> {
        this.touchedLock.lock()
        let out = ArrayList<String>()
        for (f in this.touchedFiles) {
            out.add(f)
        }
        this.touchedLock.unlock()
        return out
    }

    /**
     * 注入插件管理器（V2b Step 2：事件钩子）
     * Agent 在工具结果回填前触发 on_tool_result 钩子，允许插件拦截/改写结果。
     */
    public func setPluginManager(pm: PluginManager): Unit {
        this.pluginManager = pm
    }

    /**
     * 触发 on_tool_result 事件钩子
     * 返回改写后的 content；无钩子或钩子失败时返回原 content
     */
    private func fireToolResultHook(toolName: String, content: String): String {
        // 白名单：这些工具的结果不应被 log-pruner 等钩子裁剪——
        //   web_fetch/web_search：结构化抓取正文需完整传给 LLM 才能总结
        //   read_file：按需读取工具（LLM 已用 offset/limit 控制读取量），
        //     截断会导致 LLM 看到不完整内容、反复小段重读（用户实测：模型
        //     被迫 bash sed 分段读，速度/效率骤降）；与内置截断器对
        //     read_file 不截断（Int64.Max）的设计一致。
        // log-pruner 设计意图是裁剪冗长 bash 日志（>1000 字符截断）。
        if (Agent.isHookExempt(toolName)) {
            return content
        }
        match (this.pluginManager) {
            case Some(pm) =>
                if (!pm.hasHook("on_tool_result")) {
                    return content
                }
                var data = JsonObject()
                data.put("tool", JsonString(toolName))
                data.put("content", JsonString(content))
                let rewritten = pm.fireHook("on_tool_result", data)
                if (rewritten.size > 0) {
                    return rewritten
                }
                return content
            case None => return content
        }
    }

    // ==================== 内置任务管理 ====================

    /**
     * 添加任务，返回新任务 id
     */
    public func addTask(content: String): Int64 {
        let item: TodoItem = TodoItem(this.nextTodoId, content)
        this.nextTodoId += 1
        this.todos.add(item)
        this.onTodosChanged()
        return item.id
    }

    /**
     * 更新任务状态
     */
    public func updateTaskStatus(id: Int64, status: TodoStatus): Unit {
        for (item in this.todos) {
            if (item.id == id) {
                item.status = status
                this.onTodosChanged()
                return
            }
        }
    }

    /**
     * 更新任务内容
     */
    public func updateTaskContent(id: Int64, content: String): Unit {
        for (item in this.todos) {
            if (item.id == id) {
                item.content = content
                this.onTodosChanged()
                return
            }
        }
    }

    /**
     * 获取所有任务（按添加顺序）
     */
    public func getTodos(): ArrayList<TodoItem> {
        return this.todos
    }

    /**
     * 压缩 token 阈值（只读配置快照）。
     * 网关/诊断用它核对 settings.json 的阈值是否真的传到了 Agent，
     * 无需暴露可变 AgentConfig。
     */
    public func getCompactTokenThreshold(): Int64 {
        return this.config.compactTokenThreshold
    }

    /**
     * 清空任务列表
     */
    public func clearTodos(): Unit {
        this.todos = ArrayList<TodoItem>()
        this.nextTodoId = 1
        this.onTodosChanged()
    }

    /**
     * 重置会话级运行状态（/new /resume /fork 与恢复会话时调用）：
     * 压缩标记/后台 Future、真实 token 测量、待办任务。历史消息由调用方处理。
     */
    public func resetSessionRuntime(): Unit {
        this.compactLock.lock()
        try {
            this.pendingCompact = None
            this.compactPendingSince = None
            this.compactAppliedOnce = false
            this.compactTriggeredOnce = false
            this.autoCompactMode = "None"
            this.lastPromptTokens = 0
            this.todos = ArrayList<TodoItem>()
            this.nextTodoId = 1
        } finally {
            this.compactLock.unlock()
        }
        this.onTodosChanged()
        // 复位状态栏：上一会话遗留的 Compacting… 不能跟到新会话
        this.onCompact(false)
    }

    /**
     * 开始新会话：清空历史（保留 system）并重置会话级状态。
     */
    public func newSession(): Unit {
        while (this.messages.size > 1) {
            this.messages.remove(this.messages.size - 1..this.messages.size)
        }
        this.resetSessionRuntime()
    }

    // ==================== 续跑防护内部判据 ====================

    /** 未完成（非 Completed）待办快照 */
    private func openTodoItems(): ArrayList<TodoItem> {
        let open = ArrayList<TodoItem>()
        for (item in this.todos) {
            // 仓颉枚举不支持 == 比较，用 match 判定
            let done = match (item.status) {
                case TodoStatus.Completed => true
                case _ => false
            }
            if (!done) {
                open.add(item)
            }
        }
        return open
    }

    /** 是否存在 InProgress 待办（模型自己声明"正在做"） */
    private func hasInProgressTodo(): Bool {
        for (item in this.todos) {
            let running = match (item.status) {
                case TodoStatus.InProgress => true
                case _ => false
            }
            if (running) {
                return true
            }
        }
        return false
    }

    /**
     * 追加用户消息并运行，返回回合统计（含最终文本答复 summary.reply）
     */
    public func run(userInput: String): RunSummary {
        // 回合开始：统一重置状态（清除中断残留，状态 Running）
        this.beginRound()
        var summary = RunSummary()
        try {
            summary = this.runLoop(userInput)
        } catch (e: Exception) {
            // 异常出口：状态统一清理由 finally 兜底
            Log.error("Agent.run 顶层异常: ${e}", e)
            summary.rounds = this.roundsCompleted
            summary.reply = "[执行异常: ${e}]"
            // 顶层兜底同样留结构化信号（中断优先由渠道判定 cancelled，不会误报成故障）
            summary.errorCode = "run_failed"
            summary.errorMessage = "执行失败：${e}"
            summary.errorRetryable = true
        } finally {
            // 所有出口（正常/中断/异常）统一清理：状态回 Idle
            // 压缩状态也在此复位：onCompact(false) 原本只挂在 checkPendingCompact
            // （回合内每轮请求前调用），后台摘要未完成就收尾时状态栏会永久停在
            // Compacting…（实测 90s+ 不复位，用户误以为界面卡死）
            this.onCompact(false)
            this.endRound()
        }
        summary.toolCacheHits = this.toolCacheHitCount()
        return summary
    }

    /** 本回合只读工具缓存命中数（回合结束统计用） */
    public func toolCacheHitCount(): Int64 {
        this.toolCacheLock.lock()
        try {
            return this.toolCacheHits
        } finally {
            this.toolCacheLock.unlock()
        }
    }

    /**
     * 回合主体（原 run 逻辑，多出口 return summary；状态清理由 run() finally 兜底）
     */
    private func runLoop(userInput: String): RunSummary {
        this.messages.add(ChatMessage("user", userInput))

        // 回合统计收集
        let summary = RunSummary()
        let startTime = DateTime.now()
        var iterations: Int64 = 0
        // 空响应重试计数（LLM 返回无 text 且无 tool_calls 时重试，超过 maxEmptyRetries 才退出）
        var emptyRetries: Int64 = 0
        let maxEmptyRetries: Int64 = 3
        // 续跑防护（见 ContinuationPolicy）：本回合已注入的续跑指令数
        var continuationNudges: Int64 = 0
        // 上一批工具调用里是否有失败（isError）：续跑闸门的结构性判据之一
        var lastToolFailed: Bool = false
        // 连续「一轮只调一个工具」计数：独立读/搜仍串行时提示批量化。
        var singleToolStreak: Int64 = 0
        // 同一回合最多注入两次（第 2 轮 / 第 5 轮）：只提示一次时模型常忽略，
        // 但反复刷提醒既吵又浪费上下文。
        var singleToolReminders: Int64 = 0
        // 轮次预算分段（见 ContinuationPolicy.capAction）：撞到本段预算时，若还有
        // 未完成待办且段数没用尽，就续一段预算接着做，而不是交一份"任务中止"总结。
        // 实测 2026-11-06：50 轮预算全花在探索 cspub 源码上（bash `sed -n` 59 次），
        // 第 51 轮模型按软顶指令交了「任务中止·任务未完成」——用户看到的就是"异常结束"。
        var segmentsDone: Int64 = 1
        let maxSegments: Int64 = ContinuationPolicy.MAX_SEGMENTS
        // 软顶（wrapUpRounds）：该收尾时注入"立即总结"指令，不再硬切——
        // 长任务可在当前工作线程自然收尾；超过 wrapUpRounds 仍未结束才强制停止
        var wrapUpInjected: Bool = false
        // 每段只提前提示一次（防止剩余 5 轮内每轮刷同一条提醒）
        var budgetWarnedSeg: Int64 = 0
        let wrapUpRounds: Int64 = 10
        // 硬顶 = 实际收尾起点 + 收尾窗口。**不能**用
        // maxIterations * maxSegments + wrapUpRounds 预先算死：第三段之前就收尾时
        // （maxIterations=50，第二段 100 轮已够用）旧算法仍允许跑到 160 轮，
        // 收尾窗口被放大成 60 轮。收尾一旦注入，就把硬顶钉在"当前轮 + 10"。
        var hardCap: Int64 = this.config.maxIterations * maxSegments + wrapUpRounds
        while (iterations < hardCap) {
            // 段内软顶：撞到本段预算时由 capAction 决定「续一段」还是「收尾」
            if (iterations >= this.config.maxIterations * segmentsDone && !wrapUpInjected) {
                let openSeg = this.openTodoItems()
                match (ContinuationPolicy.capAction(segmentsDone, maxSegments, openSeg.size)) {
                    case CapAction.Extend =>
                        segmentsDone += 1
                        let segCap = this.config.maxIterations * segmentsDone
                        Log.warn("轮次预算续段 ${segmentsDone}/${maxSegments}（未完成待办 ${openSeg.size} 项），本段预算至 ${segCap} 轮")
                        this.onAssistantText(
                            "\n[System] 轮次预算续段 ${segmentsDone}/${maxSegments}（剩 ${openSeg.size} 项待办，预算至 ${segCap} 轮），继续执行\n")
                        this.messages.add(ChatMessage("user",
                            ContinuationPolicy.segmentNotice(openSeg, segmentsDone, maxSegments, segCap), true))
                    case CapAction.WrapUp =>
                        wrapUpInjected = true
                        // 收尾窗口从**当前轮**起算 10 轮，不是从全部段数用尽处起算
                        hardCap = iterations + wrapUpRounds
                        this.messages.add(ChatMessage("user",
                            "[System Notice] 任务已执行 ${iterations} 轮（段预算已用尽），请立即结束：不要再调用任何工具，直接给出最终总结答复（如任务确未完成，简述剩余步骤）。最多再 ${wrapUpRounds} 轮将强制结束。", true))
                        this.onAssistantText("\n[System] 已达轮次预算（${iterations} 轮），要求模型收尾总结（最多再 ${wrapUpRounds} 轮）\n")
                }
            }
            // 接近本段软顶时提前一次提示：只提醒"收束当前步骤"，不改变硬预算。
            // 有未完成待办时段末大概率会 Extend，不提前喊收尾（否则与续段指令打架）。
            let segCapNow = this.config.maxIterations * segmentsDone
            if (!wrapUpInjected && budgetWarnedSeg < segmentsDone &&
                ContinuationPolicy.shouldWarnRoundBudget(iterations, segCapNow)) {
                let openAtWarn = this.openTodoItems()
                if (openAtWarn.size == 0) {
                    budgetWarnedSeg = segmentsDone
                    let remaining = segCapNow - iterations
                    this.onAssistantText("\n[System] 轮次预算剩 ${remaining} 轮，优先收束当前步骤\n")
                    this.messages.add(ChatMessage("user",
                        ContinuationPolicy.budgetWarningNotice(remaining, segCapNow), true))
                }
            }
            // P0-2：用户 Ctrl+C 中断——轮次间检查，保留已完成工作
            if (this.isInterrupted()) {
                Log.warn("Agent.run 被用户中断（${iterations} 轮后）")
                this.fireHooks(AgentHook.Interrupt, JsonObject())
                this.onAssistantText("\n_[已中断：保留已完成的工作，可继续提问]_")
                let d = (DateTime.now() - startTime).toMilliseconds()
                summary.durationMs = d
                summary.reply = "[已中断：${iterations} 轮已完成]"
                return summary
            }
            iterations += 1
            summary.rounds = iterations
            this.roundsCompleted = iterations

            // 长会话压缩（P1b 后台异步化）：每轮发起 LLM 请求前——
            // 若后台摘要已完成则换装 messages（不阻塞），未完成则顺延；
            // 后台曾失败则本 run 回退同步压缩（行为降级不崩）。
            // 必须放在循环内——单次 run() 可能跑几十轮，prompt 随轮次膨胀，
            // 只在 run() 开头检查的话压缩永远不会触发（实测 48 轮 prompt 涨到 31K token）
            this.checkPendingCompact()

            // 排队输入不在**请求前**消费：注入点在每轮工具批次执行完之后（见下方
            // `SteerPolicy.shouldInject` 那段），而不是这里。历史上 v1.3.22 在每轮请求前
            // 排空队列、连第 1 轮（还没做任何工具调用）也注入，连发两条时先发的任务被
            // 后一条顶掉（v1.6.9 因此整段关闭、改为回合结束才发送）。现在的安全版 steer
            // 只在"工具批次确实跑完"的边界取一条；回合结束后仍未消费的消息照旧由
            // entries.cj 出队作**新回合**发送（dequeueInput → onSubmit）。

            // 顶层兜底：LLM 响应解析可能抛 IllegalArgumentException（非法 UTF-8 字节）
            // 不让它崩 TUI，转成错误消息返回
            // 历史修复（发上游前）：回合被打断会留下孤儿 tool 消息 / 悬空 tool_calls，
            // 上游对配对要求严格，会把整段脏历史判成 400，导致该会话永久不可用。
            // repairHistory 幂等，合法历史零开销。
            let repaired = repairHistory(this.messages)
            if (repaired.fixes > 0) {
                Log.warn("会话历史残缺已修复 ${repaired.fixes} 处（孤儿 tool 消息 / 悬空 tool_calls / 重复结果）")
                this.messages = repaired.messages
            }
            let response: ModelResponse
            let roundStart = DateTime.now()
            let msgCount = Int64(this.messages.size)
            Log.info("=== 第 ${iterations} 轮开始 | 消息数 ${msgCount} | 历史 token ~${summary.promptTokens} ===")
            // 流式到达埋点（CJH_TRACE_STREAM=1 才生效，关闭时零开销）：
            // 在"交给 UI 的那一层"测量，一处覆盖所有 provider——首字节延迟 + 吐字节奏。
            // 与 cjterm 的 CJH_TRACE_PERF（渲染耗时）配对，才能分清"模型慢"与"渲染慢"。
            StreamTrace.beginRequest()
            // 本轮推理增量字符数：区分"真·空响应"与"只吐思考、正文为空"（见空响应分支）。
            // 用 AtomicInt64 而非 var：仓颉不允许闭包捕获可变的局部变量（每次进循环重建即可归零）。
            let roundReasoning = AtomicInt64(0)
            try {
                this.onThinking()
                response = this.provider.chatStream(this.messages, this.tools.specsFor(this.config.toolProfile), { delta =>
                    StreamTrace.onDelta(Int64(delta.size))
                    this.onDelta(delta)
                    var p = JsonObject()
                    p.put("delta", JsonString(delta))
                    this.fireHooks(AgentHook.ChatDelta, p)
                }, { r =>
                    StreamTrace.onDelta(Int64(r.size))
                    let _ = roundReasoning.fetchAdd(Int64(r.size))
                    this.onReasoning(r)
                    var p = JsonObject()
                    p.put("delta", JsonString(r))
                    this.fireHooks(AgentHook.Reasoning, p)
                }, { est =>
                    this.onTokenEstimate(est)
                }, { => this.isInterrupted() })
            } catch (e: Exception) {
                // 建连/响应头阶段被用户中断（StreamInterruptedException 或 abort 后异常）：
                // 明确标记已中断，而非"LLM 调用异常"
                if (this.isInterrupted()) {
                    Log.warn("Agent.run 请求阶段被中断（第 ${iterations} 轮）: ${e}")
                    this.fireHooks(AgentHook.Interrupt, JsonObject())
                    this.onAssistantText("\n_[已中断：保留已完成的工作，可继续提问]_")
                    let d = (DateTime.now() - startTime).toMilliseconds()
                    summary.durationMs = d
                    summary.reply = "[已中断：${iterations} 轮已完成]"
                    return summary
                }
                Log.error("Agent.run chatStream 异常: ${e}", e)
                summary.reply = "[LLM 调用异常: ${e}]"
                // 结构化失败信号：渠道据此推 error 帧（否则客户端只看到一个空 done，无从判断失败）
                let fail = classifyProviderFailure("${e}")
                summary.errorCode = fail.code
                summary.errorMessage = fail.message
                summary.errorRetryable = fail.retryable
                return summary
            }
            // 流式中被用户中断（Ctrl+C / 空闲看门狗）：立即结束回合，明确标记已中断
            // （原实现只在轮次间检查——流中中断后会把半截回复当正常回复返回，
            //   且中断提示不出现；现在短读轮询保证中断在 ≤5s 内抵达 chatStream 返回）
            if (this.isInterrupted()) {
                Log.warn("Agent.run 流式中被中断（第 ${iterations} 轮）")
                this.fireHooks(AgentHook.Interrupt, JsonObject())
                this.onAssistantText("\n_[已中断：保留已完成的工作，可继续提问]_")
                let d = (DateTime.now() - startTime).toMilliseconds()
                summary.durationMs = d
                summary.reply = "[已中断：${iterations} 轮已完成]"
                return summary
            }
            let roundMs = (DateTime.now() - roundStart).toMilliseconds()
            summary.modelMs += roundMs
            // 累计 token 用量
            summary.promptTokens += response.usage.promptTokens
            summary.completionTokens += response.usage.completionTokens
            summary.cachedTokens += response.usage.cachedTokens
            // 记录真实 prompt token（压缩触发依据；首轮为 0 时用字符估算兜底）
            this.lastPromptTokens = response.usage.promptTokens
            // P1b：轮末检查阈值——超限且无后台任务在跑 → spawn 后台摘要（不阻塞主循环，
            // 下一轮请求前 checkPendingCompact 换装或顺延）
            this.maybeTriggerBackgroundCompact()
            this.onTokens(response.usage.promptTokens + response.usage.completionTokens)
            // S3 修实测卡死：每轮一次的轮次/用量回调（provider 无关）。此前面板刷新接在
            // onTokenEstimate 上——anthropic 每 SSE chunk 回调一次，长流式下每秒成百次
            // 锁+快照拷贝+全帧置脏，主循环被淹没（界面静止、输入无响应）
            this.onRoundTick(iterations, summary.promptTokens, summary.completionTokens, summary.cachedTokens)
            Log.info("第 ${iterations} 轮完成 | 耗时 ${roundMs}ms | prompt ${response.usage.promptTokens} completion ${response.usage.completionTokens} cached ${response.usage.cachedTokens} | toolCalls ${response.toolCalls.size} | textLen ${response.text.size} | truncated ${response.truncated} | timedOut ${response.timedOut}")

            // SSE 空闲超时：网络长时间无新数据，已收文本/tool_calls 保留。
            // 内容已开始输出（text 或 tool_calls 非空）→ 直接按正常回复处理，
            // 不再注入提示重试——代理 keep-alive 不发完成标记时，重试会
            // "卡→重试→又卡"死循环（实测 Streaming 104s+ 排队积压）。
            // 内容保留为回复（可能不完整但实用优先），回合正常结束。
            // 仅当完全无内容时才重试（空响应，重试合理）。
            if (response.timedOut && response.text.size == 0 && response.toolCalls.size == 0) {
                Log.error("SSE 空闲超时且无任何内容，SSE 流被切断")
                this.onAssistantText("\n\n⚠ 网络空闲超时（模型长时间无输出），已收到内容为空。\n")
                this.messages.add(ChatMessage("user", "[System Notice] The previous SSE stream was cut off due to an idle timeout (no new data). Please continue or retry.", true))
            } else if (response.timedOut) {
                Log.warn("SSE 空闲超时（${this.config.maxIterations} 轮内），已收内容保留为回复（不重试）：textLen=${response.text.size} toolCalls=${response.toolCalls.size}")
                this.onAssistantText("\n\n⚠ 网络空闲超时，已收到的内容已保留（可能不完整）。\n")
            }

            if (response.hasToolCalls()) {
                // 把 assistant 文本（若有）+ 工具调用加入历史（toolCalls 随消息携带，供 Anthropic 回传）
                var asstMsg = ChatMessage("assistant", response.text)
                if (response.toolCalls.size > 0) {
                    asstMsg = ChatMessage("assistant", response.text, response.toolCalls)
                }
                this.messages.add(asstMsg)
                if (response.text.size > 0) {
                    this.onAssistantText(response.text)
                }
                summary.toolCalls += Int64(response.toolCalls.size)
                // V2d 并发执行引擎：DAG 依赖分析 + 拓扑分组调度
                // - 同一 path 且至少一个 write → 串行依赖（避免并发写竞态）
                // - 不同 path → 可并发（即使都是 write）
                // - 无依赖关系的 read-only → 全并发
                // 组内 spawn 并发，组间串行；结果按 LLM 原始顺序回填
                let toolCalls = response.toolCalls
                this.recordTouchedPaths(toolCalls)
                let n = Int64(toolCalls.size)
                let deps = this.buildDependencyGraph(toolCalls)
                let groups = this.topologicalGroups(deps, n)

                // 按拓扑分组执行：组内 spawn 并发，组间串行
                // 结果暂存到 results 数组（按原始索引），全部完成后按原始顺序回填
                var results = ArrayList<ToolResult>()
                var durations = ArrayList<Int64>()
                var executed = ArrayList<Bool>()
                // 本轮工具批次墙钟（并发组按实际 batch 耗时累加，不是单工具之和）
                var roundToolMs: Int64 = 0
                for (_ in 0..n) {
                    results.add(ToolResult("", false))
                    durations.add(0)
                    executed.add(false)
                }
                for (g in 0..groups.size) {
                    let group = groups[g]
                    // 中断/放弃检查放在组边界：已经中断后不再启动新组，把该组每个
                    // 调用都回填为明确的"未执行"错误，而不是空结果（空结果会被模型
                    // 当成工具成功但无输出，继续基于不存在的状态推进）。
                    if (this.isInterrupted() || this.isAbandoned()) {
                        let why = if (this.isInterrupted()) { "已中断" } else { "已被父回合放弃" }
                        for (idx in group) {
                            results[idx] = ToolResult("⚠ ${why}：该工具未执行", true)
                            executed[idx] = true
                        }
                        continue
                    }
                    // 单元素组直接串行执行（避免 spawn 开销）
                    if (group.size == 1) {
                        let i = group[0]
                        let tc = toolCalls[i]
                        this.onToolStart(tc.name, tc.arguments)
                        var preP = JsonObject()
                        preP.put("tool", JsonString(tc.name))
                        preP.put("args", tc.arguments)
                        this.fireHooks(AgentHook.PreToolUse, preP)
                        let toolT0 = DateTime.now()
                        var result = this.executeGuarded(tc.name, tc.arguments)
                        let toolMs = (DateTime.now() - toolT0).toMilliseconds()
                        roundToolMs += toolMs
                        Log.info("  工具 ${tc.name} | 耗时 ${toolMs}ms | 结果 ${result.content.size} chars | isError ${result.isError}")
                        if (response.truncated && (tc.name == "write_file" || tc.name == "edit")) {
                            result = ToolResult(result.content + "\n\n⚠ 截断警告：本轮 LLM 输出被 max_tokens 强制截断，上面写入的文件内容【不完整】。\n请【立即】按以下步骤修复（不要再用 write_file 重写整个文件，那会再次截断）：\n1. 调用 read_file 读取刚写入的文件，确认截断位置\n2. 调用 edit，old_string 填文件末尾最后几个有效字符，new_string 续写剩余部分\n3. 重复 1-2 直到文件完整闭合（HTML 需 </script></body></html>）\n务必分多次小段续写，每段 new_string 控制在 ~1500 字符以内。", true)
                        }
                        results[i] = result
                        durations[i] = toolMs
                        executed[i] = true
                    } else {
                        // 多元素组：spawn 并发执行
                        // V2d 性能基线：记录并发实际耗时 vs 假设串行耗时
                        let batchStart = DateTime.now()
                        var futures = ArrayList<Future<(Int64, ToolResult, Int64)>>()
                        for (k in 0..group.size) {
                            let i = group[k]
                            let tc = toolCalls[i]
                            this.onToolStart(tc.name, tc.arguments)
                            var preP2 = JsonObject()
                            preP2.put("tool", JsonString(tc.name))
                            preP2.put("args", tc.arguments)
                            this.fireHooks(AgentHook.PreToolUse, preP2)
                            let localName = tc.name
                            let localArgs = tc.arguments
                            let localIdx = i
                            futures.add(spawn {
                                let t0 = DateTime.now()
                                let r = this.executeGuarded(localName, localArgs)
                                let dur = (DateTime.now() - t0).toMilliseconds()
                                (localIdx, r, dur)
                            })
                        }
                        // 收集组内结果，累加假设串行耗时
                        var serialMs: Int64 = 0
                        for (k in 0..group.size) {
                            if (this.isInterrupted()) {
                                // 中断生效：不再等剩余 future（可能卡在无界外部等待里——
                                // glob 的 find 快速路径没有超时）。留空结果让本轮收场，
                                // 别为等工具把整个回合挂死（2026-11-06 事故形态）
                                results[group[k]] = ToolResult("⚠ 已中断：未等该工具返回", true)
                                executed[group[k]] = true
                                continue
                            }
                            let (idx, result, dur) = futures[k].get()
                            serialMs += dur
                            let tc = toolCalls[idx]
                            Log.info("  工具 ${tc.name} (并发) | 耗时 ${dur}ms | 结果 ${result.content.size} chars | isError ${result.isError}")
                            var r = result
                            if (response.truncated && (tc.name == "write_file" || tc.name == "edit")) {
                                r = ToolResult(r.content + "\n\n⚠ 截断警告：本轮 LLM 输出被 max_tokens 强制截断，上面写入的文件内容【不完整】。\n请【立即】按以下步骤修复（不要再用 write_file 重写整个文件，那会再次截断）：\n1. 调用 read_file 读取刚写入的文件，确认截断位置\n2. 调用 edit，old_string 填文件末尾最后几个有效字符，new_string 续写剩余部分\n3. 重复 1-2 直到文件完整闭合（HTML 需 </script></body></html>）\n务必分多次小段续写，每段 new_string 控制在 ~1500 字符以内。", true)
                            }
                            results[idx] = r
                            durations[idx] = dur
                            executed[idx] = true
                        }
                        // 并发实际耗时
                        let parallelMs = (DateTime.now() - batchStart).toMilliseconds()
                        roundToolMs += parallelMs
                        // 节省 = 假设串行 - 并发实际
                        if (serialMs > parallelMs) {
                            summary.parallelSavedMs += (serialMs - parallelMs)
                        }
                        summary.parallelBatches += 1
                        if (Int64(group.size) > summary.maxParallelism) {
                            summary.maxParallelism = Int64(group.size)
                        }
                    }
                }

                // 拓扑排序若遇到环会提前退出；任何没被覆盖的调用都必须报错，
                // 不能留空 ToolResult("", false) 让模型当成成功空输出。
                for (i in 0..n) {
                    if (!executed[i]) {
                        results[i] = ToolResult(
                            "⚠ 工具未执行：DAG 依赖分析未覆盖该调用（可能存在依赖环）", true)
                    }
                }
                // 按原始顺序回填结果到消息历史
                lastToolFailed = false
                for (i in 0..n) {
                    let tc = toolCalls[i]
                    let result = results[i]
                    if (result.isError) {
                        lastToolFailed = true
                    }
                    this.onToolResultTimed(tc.name, result, durations[i])
                    this.onToolResult(tc.name, result)
                    var postP = JsonObject()
                    postP.put("tool", JsonString(tc.name))
                    var resObj = JsonObject()
                    resObj.put("content", JsonString(result.content))
                    resObj.put("is_error", JsonBool(result.isError))
                    postP.put("result", resObj)
                    this.fireHooks(AgentHook.PostToolUse, postP)
                    let hookedContent = this.fireToolResultHook(tc.name, result.content)
                    this.messages.add(ChatMessage("tool", truncateToolResult(hookedContent, tc.name, tc.id), tc.id, tc.name))
                }
                summary.toolMs += roundToolMs
                this.onRoundMetrics(RoundMetrics(iterations, roundMs, roundToolMs,
                    response.usage.promptTokens, response.usage.completionTokens,
                    response.usage.cachedTokens))

                // 截断打断：检测到被截断的 write_file/edit 路径，注入 [System Notice] 绝对指令
                if (response.truncatedPaths.size > 0) {
                    var notice = "\n[System Notice - ABSOLUTE DIRECTIVE, MUST EXECUTE]\n"
                    notice += "The previous write_file was truncated by the model's max_tokens. The file has been saved to disk but is INCOMPLETE.\n"
                    notice += "Truncated files:\n"
                    for (i in 0..response.truncatedPaths.size) {
                        notice += "  - ${response.truncatedPaths[i]}\n"
                    }
                    notice += "\n[FORBIDDEN] Absolutely DO NOT call write_file again to rewrite these files -- it will truncate again and fall into an infinite loop.\n"
                    notice += "[MANDATORY] For each truncated file, execute immediately:\n"
                    notice += "  1. read_file <path> to confirm the current end of the file\n"
                    notice += "  2. append_file <path> \"<next chunk of remaining content>\" (each chunk <= 1500 chars)\n"
                    notice += "  3. Repeat step 2; the final chunk MUST append the closing tags </script></body></html>\n"
                    notice += "  4. read_file <path> to verify the file is complete and properly closed\n"
                    notice += "Do NOT perform any other action until the above steps are complete."
                    this.messages.add(ChatMessage("user", notice, true))
                    this.onAssistantText("\n[System] Truncation detected, forced continuation directive injected\n")
                }
                // 效率提醒：连续单工具轮次达到阈值，向模型上下文注入批量化提示。
                // 只进 messages、不进 onAssistantText——内部调度提示不该出现在用户对话里；
                // 本回合最多两次（第 2 / 第 5 轮）。
                if (n == 1) {
                    singleToolStreak += 1
                } else {
                    singleToolStreak = 0
                }
                if (shouldRemindSingleToolTurn(singleToolStreak, singleToolReminders)) {
                    this.messages.add(ChatMessage("user", singleToolReminder(singleToolStreak), true))
                    singleToolReminders += 1
                    Log.info("注入单工具串行提醒（连续 ${singleToolStreak} 轮，本回合第 ${singleToolReminders} 次）")
                    singleToolStreak = 0
                }
                // 方案 2「边界 steer」：工具批次已全部回填历史，下一轮请求前是用户
                // 补充要求的天然边界——取**一条**注入，补充要求不必等整回合结束。
                // 三条纪律（见 SteerPolicy）：中断优先不注入；一次只取一条、不排空队列；
                // 注入文本带框架抬头，避免模型把它当成"替换指令"而丢掉原任务。
                if (SteerPolicy.shouldInject(this.isInterrupted(), n)) {
                    let queued = this.queuedInputSource()
                    if (let Some(text) <- queued) {
                        this.messages.add(ChatMessage("user", SteerPolicy.injectNotice(text, iterations)))
                        Log.info("回合内边界注入排队输入（第 ${iterations} 轮，${Int64(text.size)} 字符）")
                    }
                }
                // tool 执行完毕，回到 while 顶部发起下一轮 LLM 请求
                // （让 LLM 看到 tool result 后继续总结/调用）
                continue
            }

            // 纯文本答复（无 tool 调用分支才会走到这里）
            if (response.text.size > 0) {
                this.messages.add(ChatMessage("assistant", response.text))
                this.onAssistantText(response.text)
                this.onRoundMetrics(RoundMetrics(iterations, roundMs, 0,
                    response.usage.promptTokens, response.usage.completionTokens,
                    response.usage.cachedTokens))
            } else if (roundReasoning.load() > 0) {
                // 只吐思考、正文为空：**不是空响应**，是"没把结论落成正文"。
                // 旧实现把它当空响应整轮重跑，同一段长思考被重做一遍（实测两次空转约 158s／590s），
                // 且"你上一条回复为空"对它是彻头彻尾的误报。改为针对性续写指令，
                // 预算与续跑共用（MAX_NUDGES），用满即收场，防自旋。
                if (continuationNudges < ContinuationPolicy.MAX_NUDGES) {
                    continuationNudges += 1
                    Log.warn("LLM 只输出思考、无正文（推理增量 ${roundReasoning.load()} 字符），注入续写指令 ${continuationNudges}/${ContinuationPolicy.MAX_NUDGES}")
                    this.onAssistantText(
                        "\n[System] 上一轮只输出思考内容，要求直接给出正文或调用工具（第 ${continuationNudges}/${ContinuationPolicy.MAX_NUDGES} 次）\n")
                    this.messages.add(ChatMessage("user", ContinuationPolicy.reasoningOnlyNotice(continuationNudges), true))
                    continue
                }
                Log.error("LLM 连续只输出思考、无正文，放弃补写（预算用尽）")
                this.onRoundMetrics(RoundMetrics(iterations, roundMs, 0,
                    response.usage.promptTokens, response.usage.completionTokens,
                    response.usage.cachedTokens))
                this.onAssistantText("\n[提醒] 模型只输出了思考内容、未给出正文，回合结束；可再发一条消息重试。\n")
            } else {
                // LLM 返回空响应（无 text 且无 tool_calls）：重试，超过 maxEmptyRetries 才退出。
                // 诊断信息必须跟着一起记——否则事后只能靠猜（真实 E2E 实测两次空响应之间
                // 白等 92s，日志只有一句"重试 1/3"，既不知 finish_reason 也不知 token 用量，
                // 复盘时查不出上游到底干了什么）。判读口径：
                //   completionTokens 远大于 0、正文与推理却都空 ⇒ 输出预算被上游思考吃掉；
                //   usage 全 0 ⇒ 代理层空返回（请求没真正推理）；promptTokens 畸高 ⇒ 上下文过长。
                emptyRetries += 1
                if (emptyRetries <= maxEmptyRetries) {
                    Log.warn("LLM 返回空响应，重试 ${emptyRetries}/${maxEmptyRetries} | 第 ${iterations} 轮 耗时 ${roundMs}ms | prompt ${response.usage.promptTokens} completion ${response.usage.completionTokens} cached ${response.usage.cachedTokens} | 推理增量 ${roundReasoning.load()} 字符 | textLen ${response.text.size} toolCalls ${response.toolCalls.size} | truncated ${response.truncated} timedOut ${response.timedOut}")
                    this.messages.add(ChatMessage("user",
                        "[System Notice] Your previous response was empty (no text and no tool calls). " +
                        "Please continue the task and provide a response.", true))
                    // 不消耗 iterations，回 while 顶部重试
                    iterations -= 1
                    continue
                }
                Log.error("LLM 连续 ${maxEmptyRetries} 次返回空响应，放弃重试 | 末次 第 ${iterations} 轮 耗时 ${roundMs}ms prompt ${response.usage.promptTokens} completion ${response.usage.completionTokens} cached ${response.usage.cachedTokens} | 推理增量 ${roundReasoning.load()} 字符 | truncated ${response.truncated} timedOut ${response.timedOut}")
                this.onRoundMetrics(RoundMetrics(iterations, roundMs, 0,
                    response.usage.promptTokens, response.usage.completionTokens,
                    response.usage.cachedTokens))
                this.onAssistantText("\n[空响应] LLM 连续 ${maxEmptyRetries} 次未返回内容，回合结束。")
            }
            // 续跑闸门（「任务没做完就收场」）：纯文本收束但活儿没干完 → 注入指令继续跑。
            // 只有文本、没有 tool_calls 的答复会被当作回合正常完成（实测 h5 会话
            // `正常结束: 2 rounds, 1 tools`，待办 #3 还挂着 InProgress 就交卷了）。
            // 预算上限 ContinuationPolicy.MAX_NUDGES；`iterations < 本段累计预算`
            // （maxIterations * segmentsDone）把"轮次软顶已要求收尾"的情形排除——
            // 达到本段预算时不再续跑，免得"要求收尾"与"要求继续"两条指令打架。
            // 旧代码写死 `iterations < maxIterations`：进入第 2/3 段后，前 50 轮
            // 内即使有未完成待办也不会续跑，白丢本段的续跑额度。
            if (response.text.size > 0 &&
                continuationNudges < ContinuationPolicy.MAX_NUDGES &&
                iterations < this.config.maxIterations * segmentsDone) {
                let hasBg = match (currentBackgroundRegistry()) {
                    case Some(reg) => reg.runningTasks().size > 0
                    case None => false
                }
                if (ContinuationPolicy.needsContinuation(response.text, this.hasInProgressTodo(), lastToolFailed, hasBg)) {
                    continuationNudges += 1
                    let open = this.openTodoItems()
                    Log.warn("纯文本收束但任务未收尾（未完成待办 ${open.size} 项，上批工具失败 ${lastToolFailed}），注入续跑指令 ${continuationNudges}/${ContinuationPolicy.MAX_NUDGES}")
                    this.onAssistantText(
                        "\n[System] 检测到任务未收尾，要求模型继续执行（第 ${continuationNudges}/${ContinuationPolicy.MAX_NUDGES} 次）\n")
                    this.messages.add(ChatMessage("user", ContinuationPolicy.nudgeNotice(open, continuationNudges, lastToolFailed), true))
                    continue
                }
            }
            // 回合结束：计算耗时，回填 reply，返回 summary（onRunComplete 由调用方在 setAgentRunning(false) 后触发）
            let durationMs = (DateTime.now() - startTime).toMilliseconds()
            summary.durationMs = durationMs
            summary.reply = response.text
            // 只在真的被上游截断时置位：其余终局路径（中断 / 异常 / 硬顶）都不许虚报截断
            summary.truncated = response.truncated
            // Stop 事件钩子广播（回合正常完成）
            var stopP = JsonObject()
            stopP.put("rounds", JsonInt(iterations))
            stopP.put("toolCalls", JsonInt(summary.toolCalls))
            stopP.put("durationMs", JsonInt(durationMs))
            stopP.put("reply", JsonString(summary.reply))
            this.fireHooks(AgentHook.Stop, stopP)
            // 正常退出也记日志，方便排查"意外停止"——区分 LLM 主动结束 vs 异常
            // 用 warn 级别确保写入 error.log（info 级别默认 NoopLogger）
            Log.warn("Agent.run 正常结束: ${iterations} rounds, ${summary.toolCalls} tools, ${summary.toolCacheHits} cache hits, ${durationMs}ms")
            return summary
        }
        // 超过收尾窗口仍未收尾：强制结束（保留已完成工作）
        Log.warn("已达硬顶 ${hardCap} 轮（收尾窗口 ${wrapUpRounds} 轮）仍未收尾，强制结束回合")
        let durationMsMax = (DateTime.now() - startTime).toMilliseconds()
        summary.durationMs = durationMsMax
        summary.reply = "[已达最大迭代次数 ${hardCap}]"
        // 给 TUI 上文字提示，而非静默退出
        this.onAssistantText("\n⚠ 已达最大迭代次数 ${hardCap}，回合强制结束。如需继续，请重新提问。")
        return summary
    }

    /**
     * Compaction：消息历史超过阈值时，用 LLM 把早期消息压缩成摘要，
     * 保留最近 compactKeep 条（含 system）。对齐 pi 的自动摘要压缩：
     * 触发后调用链 = 摘要请求（无工具）→ 重建 messages = system + 摘要 + 近期历史
     *
     * 手动路径（/compact，独立线程 spawn 调用）保持同步 + compactLock 保护，
     * 与 P1b 主循环后台异步路径（maybeTriggerBackgroundCompact + checkPendingCompact）
     * 共享 compactLock 保证 messages 快照/换装的跨线程一致性。
     *
     * 返回值：(是否执行了压缩, 压缩前消息数, 压缩后消息数)。
     * force=true 时无视阈值强制压缩（/compact 手动命令）。
     */
    public func compact(force: Bool): (Bool, Int64, Int64) {
        let before: Int64 = this.messages.size
        this.onCompact(true)
        var applied: Bool = false
        if (force) {
            // 强制压缩：跳过阈值判断，但仍保留 system + 最近 keep 条
            applied = this.doCompact()
        } else {
            applied = this.maybeCompact()
        }
        this.onCompact(false)
        let after: Int64 = this.messages.size
        // applied = 摘要已应用（历史已重建）。用户消息全保留（失忆修复）后，
        // 全用户合成历史上体积可能不缩，不能再用 after<before 作为压缩判据
        return (applied, before, after)
    }

    /**
     * 实际执行压缩（force 路径）：无阈值判断，keep 至少 2 条
     * @return 摘要是否已应用（历史已重建）
     */
    private func doCompact(): Bool {
        let keep = if (this.config.compactKeep >= 2) { this.config.compactKeep } else { 2 }
        if (this.messages.size <= keep + 1) {
            // 历史 + system 不足，无需压缩
            return false
        }
        return this.maybeCompactForce(keep)
    }

    /**
     * 强制压缩实现（复用 maybeCompact 的摘要请求逻辑）
     */
    private func maybeCompactForce(keep: Int64): Bool {
        let req = this.buildSummaryRequest(keep)
        // 没有可摘要内容（纯 user 历史）：no-op（旧实现仍发一次空摘要请求，
        // 模型回一句“无内容”就把“压缩完成”当成功，随后反复空转）。
        if (req[2].size == 0) {
            Log.info("compaction 跳过：可压缩区间没有可摘要的 assistant/tool 内容")
            return false
        }
        let summary = this.requestSummary(req[2])
        if (summary.size == 0) {
            return false
        }
        return this.applySummary(summary, req)
    }

    /**
     * Tool Output 压缩 Hook（逻辑在 ToolResultTruncator，含落盘回溯钥匙）
     */
    private func truncateToolResult(content: String, toolName: String, toolCallId: String): String {
        return ToolResultTruncator.truncate(content, toolName, this.config.toolResultMaxChars,
            this.config.spillDir, this.config.sessionId, toolCallId)
    }

    /**
     * 消息历史 token 粗估：content 字符数 / 4 + 每条消息固定开销。
     * 中文单字≈1 token、英文≈4 字符/token，混合内容按 /4 是保守下界，
     * 用于压缩触发判断（无需精确，只需量级正确）。
     */
    private func estimateMessagesTokens(): Int64 {
        return this.estimateTokensFor(this.messages)
    }

    private func estimateTokensFor(msgs: ArrayList<ChatMessage>): Int64 {
        var total: Int64 = 0
        for (m in msgs) {
            total += m.content.size / 4 + 8  // +8 近似 role/name/tool_call_id 开销
        }
        return total
    }

    /**
     * Compaction（同步路径，P1b 保留）：消息历史超过阈值时，用 LLM 把早期消息压缩成摘要，
     * 保留最近 compactKeep 条（含 system）。对齐 pi 的自动摘要压缩：
     * 触发后调用链 = 摘要请求（无工具）→ 重建 messages = system + 摘要 + 近期历史
     *
     * 供 compact(false) 手动路径使用（/compact 之外的非强制入口）；主循环自动压缩
     * 走 P1b 后台异步路径（maybeTriggerBackgroundCompact + checkPendingCompact）。
     */
    private func maybeCompact(): Bool {
        if (this.config.compactThreshold <= 0 && this.config.compactTokenThreshold <= 0) {
            return false
        }
        // 双阈值触发判断（任一超限即压缩），与后台路径共用同一判定
        if (!this.compactionOverThreshold()) {
            return false
        }
        let keep = if (this.config.compactKeep >= 2) { this.config.compactKeep } else { 2 }
        if (this.messages.size - keep <= 1) {
            return false
        }
        let req = this.buildSummaryRequest(keep)
        if (req[2].size == 0) {
            Log.info("compaction 跳过：可压缩区间没有可摘要的 assistant/tool 内容")
            return false
        }
        let summary = this.requestSummary(req[2])
        if (summary.size == 0) {
            return false
        }
        return this.applySummary(summary, req)
    }

    /**
     * 双阈值触发判断（消息条数 或 token 任一超限）。
     * token 触发优先用上一轮 provider 返回的真实 prompt token（精确）；
     * 首轮前无测量时退化为字符估算（/4，保守）。
     */
    private func compactionOverThreshold(): Bool {
        let msgCount: Int64 = this.messages.size
        let overCount: Bool = this.config.compactThreshold > 0 && msgCount > this.config.compactThreshold
        let triggerTokens = if (this.lastPromptTokens > 0) { this.lastPromptTokens } else { this.estimateMessagesTokens() }
        let overTokens: Bool = this.config.compactTokenThreshold > 0 && triggerTokens > this.config.compactTokenThreshold
        return overCount || overTokens
    }

    /**
     * 构造摘要请求（P1-8）：assistant 纯文本进摘要，tool_call/tool_result 保留原文。
     * 避免摘要丢失工具结果细节导致压缩后 agent"失忆"。
     * 返回 (compactEnd, kept 工具链消息, 摘要请求消息)。
     */
    private func buildSummaryRequest(keep: Int64): (Int64, ArrayList<ChatMessage>, ArrayList<ChatMessage>) {
        let compactEnd = this.compactTailStart(keep)
        var kept = ArrayList<ChatMessage>()
        var sb = StringBuilder()
        sb.append("请把以下对话历史压缩成一段简洁的中文摘要（保留：任务目标、已完成的关键操作与结果、当前进度、尚未解决的问题）。不要遗漏重要事实。")
        // 工具链（assistant tool_calls + tool 结果）也要进摘要：长任务实测 53 条
        // assistant 全部带 tool_calls、只有最后一条纯文本，旧规则把它们全保留 →
        // 可压缩区间没有 assistant 文本 → no-op，上下文无界增长。
        // 这里把旧工具链压缩进摘要，只把用户指令与最近 keep 条原文留在历史里；
        // 每条工具输出截断，避免摘要请求本身又变成超大 prompt。
        var hasSummarizable = false
        for (i in 1..compactEnd) {
            let m = this.messages[i]
            // 内部提效提醒不进摘要也不钉在 kept：它们是调度噪声，若当 user 指令
            // 保留会永久占上下文（实测长任务里 [System Notice] 越积越多）。
            if (m.isInternalNotice()) {
                continue
            }
            if (isSummaryMessage(m)) {
                // 旧摘要不再作为 kept 用户消息累积；把它的内容并入新摘要，
                // 否则多轮压缩后 [历史摘要] 会一层层叠加、越压越大。
                sb.append("\n[此前摘要] ${summaryBody(m.content)}")
                continue
            }
            if (m.role == "user") {
                // 用户消息（首条任务目标 + 中途下发的追加任务）逐字保留。
                // 任务目标进摘要会被"简洁转述"逐次稀释（多轮压缩后彻底丢失），
                // agent 因此失忆、任务半途而废——用户指令必须全部钉在历史里。
                // 同时给摘要模型提供上下文，便于把后续工具结果对应到任务。
                kept.add(m)
                sb.append("\n[user] ${m.content}")
                continue
            }
            if (m.role == "tool") {
                hasSummarizable = true
                sb.append("\n[tool ${m.name}] ${truncateUtf8(m.content, 1200)}")
                continue
            }
            hasSummarizable = true
            if (m.content.size > 0) {
                sb.append("\n[assistant] ${m.content}")
            }
            for (tc in m.toolCalls) {
                sb.append("\n[tool_call ${tc.name}] ${truncateUtf8(tc.arguments.toJsonString(), 600)}")
            }
        }
        var summaryMsgs = ArrayList<ChatMessage>()
        if (hasSummarizable) {
            summaryMsgs.add(ChatMessage("user", sb.toString()))
        }
        return (compactEnd, kept, summaryMsgs)
    }

    /**
     * 摘要边界：最近 keep 条原文保留；若边界正好落在 tool 结果上，
     * 向前扩到对应的 assistant tool_calls，避免换装后出现孤立的 tool 消息
     * （OpenAI/Anthropic 都要求 tool 结果紧跟 tool_calls）。
     */
    private func compactTailStart(keep: Int64): Int64 {
        var start = this.messages.size - keep
        if (start < 1) {
            start = 1
        }
        while (start > 1 && start < this.messages.size && this.messages[start].role == "tool") {
            start -= 1
        }
        return start
    }

    /**
     * 会话压缩生成的摘要消息（用户消息 + "[历史摘要] " 前缀）。
     * 多轮压缩时这类消息不再作为 kept 累积，内容并入新摘要后整体替换。
     */
    private func isSummaryMessage(m: ChatMessage): Bool {
        return m.role == "user" && m.content.startsWith("[历史摘要] ")
    }

    private func summaryBody(content: String): String {
        let prefix = "[历史摘要] "
        if (content.size <= prefix.size) {
            return content
        }
        return content[prefix.size..]
    }

    /**
     * 摘要请求（无工具）：P1-5 摘要走快模型（配置了 summary 时）。
     * 失败或空摘要返回 ""（调用方保持原历史）。
     */
    private func requestSummary(summaryMsgs: ArrayList<ChatMessage>): String {
        let sp = if (this.summaryProvider.isSome()) { this.summaryProvider.getOrThrow() } else { this.provider }
        try {
            let resp = sp.chatStream(summaryMsgs, ArrayList<ToolSpec>(), { _ => }, { _ => }, { _ => }, { => false })
            return resp.text
        } catch (e: Exception) {
            Log.warn("compaction 摘要请求失败: ${e}")
            return ""
        }
    }

    /**
     * 应用摘要（换装 messages）：system + 摘要 + 用户指令 + 最近 keep 条。
     * 在 compactLock 内执行，与后台任务的"快照→换装"互斥，避免换装旧列表。
     */
    private func applySummary(summary: String, req: (Int64, ArrayList<ChatMessage>, ArrayList<ChatMessage>)): Bool {
        let compactEnd = req[0]
        let kept = req[1]
        this.compactLock.lock()
        var applied = false
        try {
            // 重建历史：system + 摘要 + 用户指令 + 最近 keep 条
            var newMsgs = ArrayList<ChatMessage>()
            if (this.messages.size > 0) {
                newMsgs.add(this.messages[0])  // system
            }
            newMsgs.add(ChatMessage("user", "[历史摘要] ${summary}"))
            for (m in kept) {
                newMsgs.add(m)
            }
            for (i in compactEnd..this.messages.size) {
                let m = this.messages[i]
                if (m.isInternalNotice()) {
                    continue
                }
                newMsgs.add(m)
            }
            // 无收益回滚：摘要比被替换的 assistant 文本还长时不换装，
            // 否则"压缩成功"了但 token 反而增长，下一轮继续超阈值（用户实测 churn）。
            let oldTokens = this.estimateMessagesTokens()
            let newTokens = this.estimateTokensFor(newMsgs)
            if (newTokens >= oldTokens) {
                Log.info("compaction 跳过：摘要无收益（${oldTokens} -> ${newTokens} tokens）")
            } else {
                this.messages = newMsgs
                // 重置真实 prompt token 记录：压缩后旧测量值已失真（>阈值），
                // 不重置会导致下一轮基于陈旧值再次压缩（churn）
                this.lastPromptTokens = 0
                applied = true
            }
        } finally {
            this.compactLock.unlock()
        }
        return applied
    }

    // ==================== P1b：compaction 后台异步化 ====================
    //
    // 主循环每轮结束检查真实 prompt token（lastPromptTokens），超阈值即后台 spawn
    // 摘要任务（读 messages 快照生成摘要，不阻塞主循环）；下一轮 LLM 请求前
    // tryGet 检查：已完成则换装 messages（主线程独占写，compactLock 守护），
    // 未完成则顺延（当前轮照常跑）；后台失败静默重试一次，再失败回退同步路径
    // （本 run 内 autoCompactMode 置 SyncFallback，后续按同步压缩，行为降级不崩）。

    /**
     * P1b：查询当前自动压缩模式（测试观测用）。
     * "None"=未触发；"Async"=后台摘要在跑；"AsyncApplied"=后台摘要已完成换装
     * （run 同步结束时后台必已完成，pending 已清，终态为 AsyncApplied）；
     * "SyncFallback"=后台曾失败已回退同步。
     */
    public func getCompactionMode(): String {
        if (this.pendingCompact.isSome()) {
            return "Async"
        }
        if (this.compactAppliedOnce) {
            return "AsyncApplied"
        }
        return this.autoCompactMode
    }

    /**
     * P1b：轮末触发后台摘要（不阻塞）。
     * 超阈值 且 无后台任务在跑 且 未处于同步回退模式 → spawn 摘要任务。
     * 触发点在主循环 lastPromptTokens 回填后、assistant 消息入历史前，
     * 快照边界 = 截至上一轮末尾的历史（干净，不含本轮响应）。
     */
    private func maybeTriggerBackgroundCompact(): Unit {
        if (this.config.compactThreshold <= 0 && this.config.compactTokenThreshold <= 0) {
            return
        }
        if (this.autoCompactMode == "SyncFallback") {
            return
        }
        if (this.pendingCompact.isSome()) {
            return
        }
        if (!this.compactionOverThreshold()) {
            return
        }
        let keep = if (this.config.compactKeep >= 2) { this.config.compactKeep } else { 2 }
        if (this.messages.size - keep <= 1) {
            return
        }
        // 在锁内取快照（快照必须与换装互斥：换装改 this.messages，
        // 快照读 this.messages，两者需串行以避免读到换装后的列表）。
        // 拷贝独立列表（非引用别名）：spawn 闭包只持有快照副本，
        // 主线程后续换装/增长 messages 不影响摘要输入
        var snapMsgs = ArrayList<ChatMessage>()
        this.compactLock.lock()
        try {
            let built = this.buildSummaryRequest(keep)
            for (m in built[2]) {
                snapMsgs.add(m)
            }
        } finally {
            this.compactLock.unlock()
        }
        if (snapMsgs.size == 0) {
            Log.info("compaction 跳过：可压缩区间没有可摘要的 assistant/tool 内容")
            return
        }
        // let 接住不可变快照（spawn 闭包只能捕获不可量：快照列表此刻起不再变化）
        let snapSummaryMsgs = snapMsgs
        // spawn 摘要任务：读快照生成摘要（失败静默重试一次，返回 ""=失败）
        this.compactTriggeredOnce = true
        this.compactPendingSince = Some(DateTime.now())
        this.onCompact(true)
        this.pendingCompact = Some(spawn {
            let sp = if (this.summaryProvider.isSome()) { this.summaryProvider.getOrThrow() } else { this.provider }
            var result = ""
            for (attempt in 0..2) {
                try {
                    let resp = sp.chatStream(snapSummaryMsgs, ArrayList<ToolSpec>(), { _ => }, { _ => }, { _ => }, { => false })
                    result = resp.text
                    if (result.size > 0) {
                        break
                    }
                } catch (e: Exception) {
                    Log.warn("compaction 后台摘要失败（第 ${attempt + 1} 次）: ${e}")
                }
            }
            result
        })
        Log.info("compaction 后台摘要已触发（pending）")
    }

    /**
     * P1b：每轮 LLM 请求前检查后台摘要任务。
     * 已完成（tryGet 非 None）→ 换装 messages（成功置 AsyncApplied，失败回退同步）；
     * 未完成（None）→ 顺延，当前轮照常跑。
     * 换装时按【当前】size 重算 compactEnd 与 kept：触发到换装之间历史已增长，
     * 用触发时的旧边界会丢消息；kept 重算则与摘要内容自然衔接不重复。
     */
    private func checkPendingCompact(): Unit {
        if (this.pendingCompact.isNone()) {
            return
        }
        let fut = this.pendingCompact.getOrThrow()
        // 超时回收：网关长时间无响应时后台 Future 永不完成，若不回收，
        // pendingCompact 永远 Some → 之后不再触发新压缩，状态也会一直挂着
        if (this.compactPendingSince.isSome()) {
            let idleMs = (DateTime.now() - this.compactPendingSince.getOrThrow()).toMilliseconds()
            if (compactPendingStale(idleMs, 120000)) {
                this.pendingCompact = None
                this.compactPendingSince = None
                Log.warn("compaction 后台摘要超时（>120s），放弃本次并允许重新触发")
                this.onCompact(false)
                return
            }
        }
        let res = fut.tryGet()
        if (res.isNone()) {
            // 未完成 → 顺延
            return
        }
        let summary = res.getOrThrow()
        this.pendingCompact = None
        if (summary.size == 0) {
            // 后台两次都失败 → 回退同步路径（本 run 内按同步压缩，行为降级不崩）
            Log.warn("compaction 后台摘要失败，本 run 回退同步压缩")
            this.autoCompactMode = "SyncFallback"
            this.maybeCompact()
            this.onCompact(false)
            return
        }
        // 成功 → 换装（主线程独占写，锁守护快照/换装互斥）
        let keep = if (this.config.compactKeep >= 2) { this.config.compactKeep } else { 2 }
        var compactEnd: Int64 = 0
        this.compactLock.lock()
        try {
            compactEnd = this.compactTailStart(keep)
            if (compactEnd <= 1) {
                // 当前历史不足（极端：run 期间被清空），丢弃摘要
                this.onCompact(false)
                return
            }
            var newMsgs = ArrayList<ChatMessage>()
            if (this.messages.size > 0) {
                newMsgs.add(this.messages[0])  // system
            }
            newMsgs.add(ChatMessage("user", "[历史摘要] ${summary}"))
            // kept（与同步路径同规则）：只保留用户消息（任务目标/中途追加任务）；
            // 旧工具链已进摘要，不再逐条保留。旧 [历史摘要] 不重复累积——本轮新摘要已包含它。
            for (i in 1..compactEnd) {
                let m = this.messages[i]
                if (isSummaryMessage(m)) {
                    continue
                }
                if (m.role == "user" && !m.isInternalNotice()) {
                    newMsgs.add(m)
                }
            }
            for (i in compactEnd..this.messages.size) {
                let m = this.messages[i]
                if (m.isInternalNotice()) {
                    continue
                }
                newMsgs.add(m)
            }
            let oldTokens = this.estimateMessagesTokens()
            let newTokens = this.estimateTokensFor(newMsgs)
            if (newTokens >= oldTokens) {
                Log.info("compaction 跳过：摘要无收益（${oldTokens} -> ${newTokens} tokens）")
                this.lastPromptTokens = 0
                this.onCompact(false)
                return
            }
            this.messages = newMsgs
            // 重置真实 prompt token 记录：压缩后旧测量值已失真（>阈值），
            // 不重置会导致下一轮基于陈旧值再次压缩（churn）
            this.lastPromptTokens = 0
        } finally {
            this.compactLock.unlock()
        }
        this.compactAppliedOnce = true
        // 压缩结束：状态栏恢复（聊天流不再插提示）
        this.onCompact(false)

        Log.info("compaction 后台摘要完成，已换装（${compactEnd} 条 → 摘要）")
    }

    /**
     * V2d 并发执行引擎：判断一批 tool_calls 是否全部 read-only
     * 全 read-only → 可并发执行；含 state-modifying → 整批串行
     */

    /**
     * V2d DAG 依赖分析：从 ToolCall 提取资源访问 (path, isWrite)
     *
     * 资源识别规则（对齐 builtin.cj 工具参数）：
     *   - read_file/grep/list_dir → path, read
     *   - write_file/append_file/edit → path, write
     *   - bash → 哨兵 "**", write（命令可能改任意路径；同批两个 bash 也不并发）
     *   - 其他工具 → 哨兵 "**", write（未知工具保守串行，空 path 会被当成无边并发）
     *
     * @return (resourcePath, isWrite)；path 为空表示无文件资源
     */
    private func extractResourceAccess(tc: ToolCall): (String, Bool) {
        let accesses = this.extractResourceAccesses(tc)
        if (accesses.size == 0) {
            return ("", false)  // explore task：无边无资源
        }
        return accesses[0]
    }

    /**
     * S6：多资源版资源提取。task 工具的 scope（逗号分隔 glob）每项一条写边；
     * 无 scope 的 worker 返回哨兵 ("**", true)——与所有 writer 串行（保守，防静默覆盖）。
     */
    internal func extractResourceAccesses(tc: ToolCall): ArrayList<(String, Bool)> {
        let out = ArrayList<(String, Bool)>()
        if (tc.name == "task") {
            // explore 只读：不产生写冲突，不建边（否则两路 explore 会被写哨兵串行化，
            // 并发审批/并发调查全部失效——pty 4b 回归根因）
            var isWorker = true
            match (tc.arguments.get("subagent_type")) {
                case Some(t) => isWorker = t.asString().getValue() == "worker"
                case None => ()
            }
            if (!isWorker) {
                return out
            }
            match (tc.arguments.get("scope")) {
                case Some(s) =>
                    let scopeStr = s.asString().getValue()
                    var hasScope = false
                    for (raw in scopeStr.split(",", -1)) {
                        let g = raw.trimAscii()
                        if (g.size > 0) {
                            // 与工具路径同一基准：DAG 资源键必须是绝对路径，
                            // 否则 `./src/a/*.cj` 与 `src/a/*.cj` 会被当成两个资源。
                            // 但显式 `**` 保留哨兵语义（全仓库写域，与所有 writer 串行），
                            // 不能被解析成 `/cwd/**` 后只和字面相同的键冲突。
                            let key = if (g == "**") { "**" } else { resolveFilePath(g) }
                            out.add((key, true))
                            hasScope = true
                        }
                    }
                    if (!hasScope) {
                        out.add(("**", true))
                    }
                case None => out.add(("**", true))
            }
            return out
        }
        match (tc.name) {
            case "read_file" | "grep" | "list_dir" | "glob" =>
                match (tc.arguments.get("path")) {
                    case Some(p) => out.add((resolveFilePath(p.asString().getValue()), false))
                    case None => out.add(("", false))
                }
            case "write_file" | "append_file" | "edit" | "hashline_edit" =>
                match (tc.arguments.get("path")) {
                    case Some(p) => out.add((resolveFilePath(p.asString().getValue()), true))
                    case None => out.add(("", true))
                }
            case "bash" =>
                // 命令字符串无法可靠解析出真实写集：`cd /tmp && rm -rf x`、`sed -i`、
                // `git checkout` 都能改任意文件。旧实现把整条命令当资源键，导致
                // bash 与 write_file 的路径永不相等 → 同批并发，写冲突/读到半成品。
                // 用全仓库写哨兵：bash 与所有写者、其它 bash 以及同批读操作都串行（命令可能
                // 改掉刚读的文件，保守优先）。
                out.add(("**", true))
            case "todo_write" =>
                // 进程内状态，没有文件路径可当资源键。返回空 path 会被 DAG 当作
                // "无边"→ 同批多个 add 并发执行，nextTodoId/ArrayList 竞态会丢任务、
                // 撞 id（模型随后 done 错项）。给进程内哨兵，让同批 todo 写按 LLM
                // 顺序串行；不同工具（read/bash/web）之间仍可并发。
                out.add(("#tool:todo_write", true))
            case _ =>
                // 空 path 在 DAG 中等于"无资源"→ 同批未知工具会并发。未知工具是否
                // 有副作用不可知，保守按全仓库写处理。
                out.add(("**", true))
        }
        return out
    }

    /**
     * DAG 资源冲突：写域是 glob 时必须按语义判重叠，不能只比字符串。
     *
     * 此前 `src/a/[star].cj` 与 `src/[star][star]` 键不相等 → 判无冲突 → 两个
     * worker 并发写同一批文件。规则（保守优先，宁可多串行不可漏串行）：
     * - 任一 `**` 写哨兵 → 与所有资源冲突
     * - 至少一方是写；两边都只读 → 无冲突
     * - 字面路径相等 → 冲突
     * - 一方 glob、一方字面路径 → 用 globMatch 判字面路径是否落在 glob 内
     * - 双方 glob → 静态前缀有包含关系即视为可能重叠（同目录不同扩展名会
     *   多串行一次，换取不漏并发写）
     *
     * 只对「路径形态」的资源启用 glob 语义；bash 命令里可能有 `*`，但它是
     * 普通字符串资源，仍只按完全相等判冲突。
     */
    private func resourceConflict(a: String, writeA: Bool, b: String, writeB: Bool): Bool {
        if ((a == "**" && writeA) || (b == "**" && writeB)) {
            return true
        }
        if (!(writeA || writeB)) {
            return false
        }
        if (a == b) {
            return true
        }
        if (!isPathResource(a) || !isPathResource(b)) {
            return false
        }
        let aGlob = hasGlobMeta(a)
        let bGlob = hasGlobMeta(b)
        if (aGlob && !bGlob) {
            return Capability.globMatch(a, b)
        }
        if (!aGlob && bGlob) {
            return Capability.globMatch(b, a)
        }
        if (aGlob && bGlob) {
            let pa = globStaticPrefix(a)
            let pb = globStaticPrefix(b)
            if (pa.size == 0 || pb.size == 0) {
                return true
            }
            return pa.startsWith(pb) || pb.startsWith(pa)
        }
        return false
    }

    private func isPathResource(p: String): Bool {
        if (p.startsWith("/")) {
            return true
        }
        // Windows 盘符；UNC 以 // 开头，已被 "/" 分支覆盖
        return p.size >= 2 && p[1] == UInt8(58)
    }

    private func hasGlobMeta(p: String): Bool {
        for (i in 0..p.size) {
            let c = p[i]
            if (c == 42u8 || c == 63u8) {  // * ?
                return true
            }
        }
        return false
    }

    /**
     * glob 第一个通配符之前的静态前缀（分隔符统一成 /，与 globMatch 一致）。
     * 例：`/w/src/a/[star].cj` → `/w/src/a/`；`/w/src/[star][star]` → `/w/src/`。
     */
    private func globStaticPrefix(p: String): String {
        let norm = if (p.contains("\\")) { p.replace("\\", "/") } else { p }
        var cut = norm.size
        for (i in 0..norm.size) {
            let c = norm[i]
            if (c == 42u8 || c == 63u8) {
                cut = i
                break
            }
        }
        return norm[0..cut]
    }

    /**
     * V2d DAG 依赖分析：构建工具调用之间的依赖图
     *
     * 依赖规则（文件资源级别）：
     *   - 同一 path 且至少一个 isWrite → 必须串行（写→读、写→写、读→写）
     *   - 不同 path → 可并发
     *   - bash 工具的 command 当 path 处理（不同 bash 命令可并发）
     *
     * @return deps[i] = 依赖 i 的工具调用索引列表（i 必须在 deps[i] 之后执行）
     */
    internal func buildDependencyGraph(toolCalls: ArrayList<ToolCall>): ArrayList<ArrayList<Int64>> {
        let n = toolCalls.size
        // deps[i] = i 依赖的工具调用索引列表（这些必须先完成，i 才能开始）
        var deps = ArrayList<ArrayList<Int64>>()
        for (_ in 0..n) {
            deps.add(ArrayList<Int64>())
        }

        // 提取每个工具调用的资源访问（S6：多资源——task 的 scope 每项一条）
        var accesses = ArrayList<ArrayList<(String, Bool)>>()
        for (_ in 0..n) {
            accesses.add(ArrayList<(String, Bool)>())
        }
        for (i in 0..n) {
            accesses[i] = this.extractResourceAccesses(toolCalls[i])
        }

        // 构建依赖边：i/j 存在共同资源键且至少一方是写 → 串行依赖。
        // task 无 scope 的哨兵 "**" 使无写域 worker 与所有 writer 串行（保守防静默覆盖）
        for (i in 0..n) {
            if (accesses[i].size == 0) {
                continue
            }
            // 只需与更早的调用比：依赖边只保留 j < i，反向半程不影响结果。
            for (j in 0..i) {
                if (accesses[j].size == 0) {
                    continue
                }
                var conflict = false
                for ((pathI, writeI) in accesses[i]) {
                    if (pathI.size == 0) {
                        continue
                    }
                    for ((pathJ, writeJ) in accesses[j]) {
                        if (pathJ.size == 0) {
                            continue
                        }
                        if (this.resourceConflict(pathI, writeI, pathJ, writeJ)) {
                            conflict = true
                            break
                        }
                    }
                    if (conflict) {
                        break
                    }
                }
                if (conflict && j < i) {
                    // 保留 LLM 原始顺序：j < i 时 i 依赖 j
                    deps[i].add(Int64(j))
                }
            }
        }
        return deps
    }

    /**
     * V2d DAG 拓扑排序：按依赖关系分组执行
     *
     * 同一组的工具调用可并发执行；下一组必须等当前组全部完成。
     * 组内顺序保持 LLM 原始顺序（结果回填顺序）。
     *
     * @return 每组包含可并发执行的工具调用索引
     */
    private func topologicalGroups(deps: ArrayList<ArrayList<Int64>>,
        n: Int64): ArrayList<ArrayList<Int64>> {
        // 入度：依赖的工具调用数量
        var inDegree = ArrayList<Int64>()
        for (_ in 0..n) {
            inDegree.add(0)
        }
        for (i in 0..n) {
            inDegree[i] = Int64(deps[i].size)
        }

        var groups = ArrayList<ArrayList<Int64>>()
        var completed = HashSet<Int64>()  // 已完成的工具调用索引

        // 迭代：每轮找入度为 0 的节点（无未完成依赖）作为一组
        var remaining = n
        while (remaining > 0) {
            var group = ArrayList<Int64>()
            for (i in 0..n) {
                if (completed.contains(Int64(i))) {
                    continue
                }
                // 检查所有依赖是否已完成
                var allDepsDone = true
                for (d in deps[i]) {
                    if (!completed.contains(d)) {
                        allDepsDone = false
                        break
                    }
                }
                if (allDepsDone) {
                    group.add(Int64(i))
                }
            }
            if (group.size == 0) {
                break  // 无可执行节点（可能有环），退出
            }
            groups.add(group)
            for (idx in group) {
                completed.add(idx)
                remaining -= 1
            }
        }
        return groups
    }

    /**
     * 只缓存“纯文件读取”工具：web_search/web_fetch 结果随时间变化，缓存会给出陈旧外部事实；
     * bash 声明为有副作用（isReadOnly=false），本来就不在候选内。
     */
    private func isCacheableReadTool(name: String): Bool {
        return name == "read_file" || name == "grep" || name == "glob" || name == "list_dir"
    }

    /**
     * 缓存键 = 工具名 + 参数原文 + 解析后的绝对路径。
     * 参数原文保留 offset/limit/pattern 等全部语义；绝对路径让同一文件的不同写法
     * （相对/绝对）落到同一键。参数 JSON 由同一模型按同一顺序生成，原文键足够稳定。
     */
    private func resolvedCachePath(args: JsonObject): String {
        if (let Some(pv) <- args.get("path")) {
            match (pv.kind()) {
                case JsonKind.JsString => return resolveFilePath(pv.asString().getValue())
                case _ => ()
            }
        }
        return ""
    }

    private func toolCacheKey(name: String, args: JsonObject): String {
        var key = StringBuilder()
        key.append(name)
        key.append("\u{0}")
        key.append(args.toString())
        if (let Some(pv) <- args.get("path")) {
            match (pv.kind()) {
                case JsonKind.JsString =>
                    key.append("\u{0}")
                    key.append(resolveFilePath(pv.asString().getValue()))
                case _ => ()
            }
        }
        return key.toString()
    }

    /** 缓存放取必须有锁：同一批只读工具可并发执行（V2d 并发引擎）。 */
    private func lookupToolCache(key: String): ?ToolResult {
        var entry: Option<ToolCacheEntry> = None
        this.toolCacheLock.lock()
        try {
            if (this.toolCache.contains(key)) {
                entry = Some(this.toolCache.get(key).getOrThrow())
            }
        } finally {
            this.toolCacheLock.unlock()
        }
        match (entry) {
            case None => return None
            case Some(e) =>
                // stat 放到锁外：同批只读工具并发命中时，不让磁盘元数据查询串行化。
                if (e.path.size > 0) {
                    var fresh = false
                    try {
                        let fi = FileInfo(e.path)
                        let mtimeSame = match (e.mtime) {
                            case Some(cached) => (fi.lastModificationTime - cached).toNanoseconds() == 0
                            case None => true
                        }
                        let sizeSame = match (e.size) {
                            case Some(cached) => fi.size == cached
                            case None => true
                        }
                        fresh = mtimeSame && sizeSame
                    } catch (err: Exception) {
                        fresh = false
                    }
                    if (!fresh) {
                        this.toolCacheLock.lock()
                        try {
                            this.toolCache.remove(key)
                        } finally {
                            this.toolCacheLock.unlock()
                        }
                        return None
                    }
                }
                return e.result
        }
    }

    private func recordToolCacheHit(): Unit {
        this.toolCacheLock.lock()
        try {
            this.toolCacheHits += 1
        } finally {
            this.toolCacheLock.unlock()
        }
    }

    private func storeToolCache(key: String, result: ToolResult, path: String): Unit {
        // 超大结果不缓存：read_file 全文可达数 MB，重复缓存只会吃内存，
        // 而“重复读超长文件”本身不是长任务的主要浪费点。
        if (result.content.size > 200_000) {
            return
        }
        var mtime: Option<DateTime> = None
        var size: Option<Int64> = None
        if (path.size > 0) {
            try {
                let fi = FileInfo(path)
                // 目录 mtime 只在直接子项增删时变，孙文件内容修改完全不动它：
                // 缓存 glob/list_dir/grep(dir) 结果会一直返回过期列表。目录类结果
                // 不缓存，交给工具每次遍历（只缓存常规文件结果）。
                if (fi.isDirectory()) {
                    return
                }
                mtime = Some(fi.lastModificationTime)
                size = Some(fi.size)
            } catch (e: Exception) {
                // 路径读不到就不缓存（下一次让工具自己给出准确错误）
                return
            }
        }
        this.toolCacheLock.lock()
        try {
            this.toolCache.add(key, ToolCacheEntry(result, path, mtime, size))
        } finally {
            this.toolCacheLock.unlock()
        }
    }

    /** 写工具执行后整表失效：任何文件都可能被写，逐路径失效既复杂又容易漏。 */
    private func invalidateToolCache(): Unit {
        this.toolCacheLock.lock()
        try {
            this.toolCache.clear()
        } finally {
            this.toolCacheLock.unlock()
        }
    }

    /** 回合开始重置缓存与命中计数（命中数是回合统计，不因中途失效而归零）。 */
    private func resetToolCache(): Unit {
        this.toolCacheLock.lock()
        try {
            this.toolCache.clear()
            this.toolCacheHits = 0
        } finally {
            this.toolCacheLock.unlock()
        }
    }

    /** 带安全护栏的工具执行：
     * 1. 工具域检查（白名单/拒绝/审批）
     * 2. bash 命令域检查（命令白名单 + 危险命令黑名单）
     * 3. 文件资源域检查（fs glob 白名单/排除，write 区分读写）
     * 未配置 capability 时（宽松模式）全部放行，行为与旧版一致
     */
    private func executeGuarded(name: String, args: JsonObject): ToolResult {
        if (this.isAbandoned()) {
            return ToolResult("子代理已被父回合放弃（超时收场），本次工具调用未执行：${name}", true)
        }
        let cap = this.config.capability
        // 后台任务三件套并到 bash 单一授权面（B-1）：用户配 tools: ["bash"] 即涵盖后台执行，
        // 无需为新工具补白名单条目；审批 reason 里出现的也是 bash（同一授权面才好解释）
        let capName = capabilityToolAlias(name)
        // 同一次工具调用只确认一次：capability.approval 命中工具名时，工具域已经
        // 问过用户；随后命令域/文件域再命中审批时不应重复弹窗（实测 bash 一次
        // 命令被问两次，用户以为陷入循环）。**Deny 仍然逐层执行**——已确认的是
        // “允许该工具”，不是“放弃后续安全规则”。
        var approvalGranted = false
        // 1. 工具域
        match (cap.checkTool(capName)) {
            case CapDecision.Allow => ()
            case CapDecision.Deny(reason) =>
                return ToolResult("被安全策略拒绝: ${reason}", true)
            case CapDecision.NeedApproval(reason) =>
                if (!this.onApproval(name, args, reason)) {
                    return ToolResult("操作被用户拒绝（${reason}）", true)
                }
                approvalGranted = true
        }
        // S6 写域：scope 模式下，任何无法从参数静态证明写路径落在域内的执行面都拒绝。
        // bash 命令可 `cd`/`sed -i`/`git checkout` 改任意文件；声明式技能工具的命令模板
        // 同样不可分析；MCP / 插件工具把参数交给进程外脚本/服务，schema 里没有写路径，
        // 即使自报 readOnly 也不能证明不会写。只靠 path 参数检查会被这些工具整段绕过。
        if (this.config.writeScope.size > 0) {
            var unsafeSurface = name == "bash" || name == "bash_start"
            if (!unsafeSurface) {
                match (this.tools.getTool(name)) {
                    case Some(t) =>
                        if (isUnscopedExecSurface(t)) {
                            unsafeSurface = true
                        }
                    case None => ()
                }
            }
            if (unsafeSurface) {
                return ToolResult(
                    "超出本子代理写域 (scope): ${name} 可执行任意路径写入，scope 模式下不可用。" +
                    "请改用 write_file/edit 等带 path 参数的写工具，或由父代理执行 shell。", true)
            }
        }
        // 2/3. 命令域 + 资源域检查（按工具类型检查参数）
        let cmd = args.get("command")
        // bash_start 的 command 与 bash 同等受命令域约束——黑名单不能靠"换个工具"绕过
        if (cmd.isSome() && (name == "bash" || name == "bash_start")) {
            let c = cmd.getOrThrow().asString().getValue()
            match (cap.checkCommand(c)) {
                case CapDecision.Allow => ()
                case CapDecision.Deny(reason) =>
                    return ToolResult("被安全策略拒绝: ${reason}", true)
                case CapDecision.NeedApproval(reason) =>
                    if (!approvalGranted && !this.onApproval(name, args, reason)) {
                        return ToolResult("操作被用户拒绝（${reason}）", true)
                    }
                    approvalGranted = true
            }
        }
        let path = args.get("path")
        // 资源域检查覆盖全部带 path 参数的工具：
        // 读：read_file/grep/list_dir/glob；写：write_file/append_file/edit/hashline_edit
        // （原实现漏掉 append_file/edit/hashline_edit/glob，写文件只按读检查——安全缺口）
        if (path.isSome() && (name == "read_file" || name == "write_file" || name == "grep" ||
            name == "list_dir" || name == "glob" || name == "append_file" ||
            name == "edit" || name == "hashline_edit")) {
            let p = resolveFilePath(path.getOrThrow().asString().getValue())
            let isWrite = (name == "write_file" || name == "append_file" ||
                name == "edit" || name == "hashline_edit")
            match (cap.checkPath(p, isWrite)) {
                case CapDecision.Allow => ()
                case CapDecision.Deny(reason) =>
                    return ToolResult("被安全策略拒绝: ${reason}", true)
                case CapDecision.NeedApproval(reason) =>
                    if (!approvalGranted && !this.onApproval(name, args, reason)) {
                        return ToolResult("操作被用户拒绝（${reason}）", true)
                    }
                    approvalGranted = true
            }
            // S6：writeScope 收窄（AND 语义：capability 放行后仍须落在写域内；空=不限）。
            // 只收窄、绝不放宽——红线：不触碰 Capability 默认宽松语义
            if (isWrite) {
                let ws = this.config.writeScope
                if (ws.size > 0) {
                    var inScope = false
                    for (g in ws) {
                        // 工具路径已解析成工作区根的绝对路径；scope 仍是模型给的相对 glob，
                        // 两边不统一就会把合法写全部误判越界。绝对 scope 原样保留。
                        if (Capability.globMatch(resolveFilePath(g), p)) {
                            inScope = true
                            break
                        }
                    }
                    if (!inScope) {
                        var scopeStr = StringBuilder()
                        for (g in ws) {
                            scopeStr.append(g)
                            scopeStr.append(" ")
                        }
                        return ToolResult(
                            "超出本子代理写域 (scope: ${scopeStr.toString()}): ${p}。请只在给定写域内修改。",
                            true)
                    }
                }
            }
        }
        // 测试契约门禁：修改测试断言必须经用户批准。
        // 无头模式 onApproval 默认 false，直接拒绝；TUI/Web 弹出审批。
        // 位置在 capability 之后：先让安全策略拒绝，再谈测试契约。
        var autoApprovedTest = false
        if (let Some(testReason) <- testContractChangeReason(name, args)) {
            if (this.config.unattendedApproveTests) {
                // 无人值守显式策略：批准但留痕。结果前缀进消息历史与 JSON tool_calls，
                // 最终答复必须解释改了哪条断言及原因。
                autoApprovedTest = true
                Log.warn("unattended_approval=tests 自动批准测试契约修改: ${testReason}")
            } else if (!this.onApproval(name, args, testReason)) {
                return ToolResult(
                    "操作被用户拒绝（${testReason}）。不要通过改写测试断言让测试变绿：" +
                    "优先修实现；若确需变更测试契约，先向用户说明冲突并取得同意。", true)
            }
        }
        // 全部通过：只读结果命中则直接回填（审批/能力门禁已在上面逐次执行过，
        // 缓存不会绕过任何安全检查）。缓存只在同一回合内有效，写工具执行后整表失效。
        let cacheable = this.isCacheableReadTool(name) && this.tools.isReadOnly(name)
        let cacheKey = if (cacheable) {
            this.toolCacheKey(name, args)
        } else {
            ""
        }
        if (cacheable) {
            match (this.lookupToolCache(cacheKey)) {
                case Some(hit) =>
                    this.recordToolCacheHit()
                    Log.info("工具结果缓存命中: ${name}")
                    return hit
                case None => ()
            }
        }
        // 全部通过：正常执行（兜底异常，避免单工具崩溃带垮整个 Agent 循环）
        try {
            let result = this.tools.execute(name, args)
            if (!this.tools.isReadOnly(name)) {
                // 写/外部副作用工具（bash、write_file、edit_file…）执行后，任何旧读结果都可能过期
                this.invalidateToolCache()
            } else if (cacheable && !result.isError) {
                this.storeToolCache(cacheKey, result, this.resolvedCachePath(args))
            }
            if (autoApprovedTest) {
                var target = name
                if (let Some(pv) <- args.get("path")) {
                    match (pv.kind()) {
                        case JsonKind.JsString => target = pv.asString().getValue()
                        case _ => ()
                    }
                }
                return ToolResult(
                    "[无人值守审批] 已按 unattended_approval=tests 自动批准测试契约修改（${target}）。" +
                    "最终答复必须说明改了哪条断言及原因。\n" + result.content, result.isError)
            }
            return result
        } catch (e: Exception) {
            return ToolResult("工具执行异常: ${e}", true)
        }
    }

    /**
     * 生成项目记忆摘要（P1-6，Hindsight 式）：
     * 从消息历史提取结构化关键信息（最后任务/结果/涉及文件/工具统计），
     * 无 LLM 调用（快），供跨会话注入。
     */
    public func summarizeForMemory(): String {
        return this.summarizeFrom(this.messages)
    }

    /**
     * 任务简报上下文块（方案 §5 / 决策 D1）：触碰文件表 + 会话摘要。
     * spawnSubagent fork 子代理时调用——子代理不共享父历史，靠此块显式传递上下文。
     */
    public func taskBriefContext(): String {
        // 后台摘要任务可能正在换装 messages（compactLock 保护）：锁内重取引用，
        // 保证拿到的是换装前/后完整列表之一（旧列表换装后冻结不再追加）
        var msgs = this.messages
        this.compactLock.lock()
        try {
            msgs = this.messages
        } finally {
            this.compactLock.unlock()
        }
        var sb = StringBuilder()
        sb.append("--- 父会话上下文（父代理自动附带）---\n")
        this.touchedLock.lock()
        try {
            if (this.touchedFiles.size > 0) {
                sb.append("- 本会话已触碰文件:")
                var first = true
                var n: Int64 = 0
                for (f in this.touchedFiles) {
                    if (n >= 8) {
                        break
                    }
                    if (!first) {
                        sb.append(",")
                    }
                    sb.append(" ${f}")
                    first = false
                    n += 1
                }
                sb.append("\n")
            }
        } finally {
            this.touchedLock.unlock()
        }
        sb.append("- 会话摘要:\n")
        let mem = this.summarizeFrom(msgs)
        // 简报整体上限 ~1500 字符：防止上下文块本身成为新的 token 爆点（方案 §5）
        sb.append(if (mem.size > 1500) { truncateUtf8(mem, 1500) + "…" } else { mem })
        return sb.toString()
    }

    /**
     * 记录本会话触碰的文件路径（复用 V2d DAG 资源提取；供子代理简报）
     */
    private func recordTouchedPaths(toolCalls: ArrayList<ToolCall>): Unit {
        this.touchedLock.lock()
        try {
            for (tc in toolCalls) {
                let (path, _) = this.extractResourceAccess(tc)
                // "#tool:..." 是进程内状态哨兵（如 todo_write），不是文件路径，
                // 不能进子代理简报的触碰文件表。
                if (path.size > 0 && !path.startsWith("#tool:")) {
                    this.touchedFiles.add(path)
                }
            }
        } finally {
            this.touchedLock.unlock()
        }
    }

    /**
     * 摘要主体（对传入快照提取；summarizeForMemory 与子代理简报共用）
     */
    private func summarizeFrom(msgs: ArrayList<ChatMessage>): String {
        var task = ""
        var files = HashSet<String>()
        var toolCount: Int64 = 0
        var lastReply = ""
        for (m in msgs) {
            if (m.role == "user" && task.size == 0) {
                task = m.content
            }
            if (m.role == "tool") {
                toolCount += 1
                // 从工具消息内容提取路径（read/write/edit 结果含路径或内容）
                if (m.name == "read_file" || m.name == "write_file" || m.name == "edit" ||
                    m.name == "append_file" || m.name == "hashline_edit" || m.name == "grep" || m.name == "glob") {
                    // 常见格式："Written <path> ..." / "<path>:<line>: ..." / "=== <path> ==="
                    // 跨平台（Cangjie 1.2.0 迁移）：POSIX `/` 与 Windows `\` 都要认，
                    // 且 Windows 路径要带上盘符（C:\...）——原实现只找 '/'，Windows 上
                    // 一个路径都提取不到（子代理简报因此丢上下文）
                    let c = m.content
                    var i: Int64 = 0
                    while (i < c.size) {
                        let b = c[i]
                        if (b != 47u8 && b != 92u8) {  // 非 '/' 也非 '\'
                            i += 1
                            continue
                        }
                        // 起点回退到 token 边界（空白/换行/括号/引号/冒号即停）
                        var s = i
                        while (s > 0) {
                            let pb = c[s - 1]
                            if (pb == 32u8 || pb == 10u8 || pb == 13u8 || pb == 9u8 ||
                                pb == 40u8 || pb == 34u8 || pb == 39u8 || pb == 58u8) {
                                break
                            }
                            s -= 1
                        }
                        // 冒号前一位是盘符字母（C:）时把「C:」两字节一起补进来
                        if (s >= 1 && c[s - 1] == 58u8) {
                            s -= 1
                            if (s >= 1 &&
                                ((c[s - 1] >= 65u8 && c[s - 1] <= 90u8) ||
                                (c[s - 1] >= 97u8 && c[s - 1] <= 122u8))) {
                                s -= 1
                            }
                        }
                        // 终点：空白/换行/右括号
                        var j = i
                        while (j < c.size && c[j] != 32u8 && c[j] != 10u8 && c[j] != 13u8 &&
                            c[j] != 9u8 && c[j] != 41u8 && (j - s) < 200) {
                            j += 1
                        }
                        let p = c[s..j]
                        if (p.size > 4 && (p.contains(".") || p.contains("/") || p.contains("\\"))) {
                            files.add(p)
                        }
                        i = j
                    }
                }
            }
            if (m.role == "assistant" && m.content.size > 0) {
                lastReply = m.content
            }
        }
        var sb = StringBuilder()
        sb.append("- 最后任务: ")
        // truncateUtf8：仓颉 String 按字节切片且校验 UTF-8 边界，task[0..60] 在中文（3 字节/字）
        // 密集内容上切点 60 落在字符中间会抛 IllegalArgumentException: Invalid utf8 byte sequence。
        // 该调用在 TUI spawn 收尾路径（entries.cj）且历史上位于 try 之外，未捕获异常会静默杀死
        // 收尾线程 → setAgentRunning(false) 永不执行 → TUI 僵尸"Streaming…"态、排队永不发送。
        sb.append(if (task.size > 60) { truncateUtf8(task, 60) + "…" } else { task })
        sb.append("\n")
        sb.append("- 工具调用: ${toolCount} 次\n")
        if (files.size > 0) {
            sb.append("- 涉及文件:")
            var first: Bool = true
            var n: Int64 = 0
            for (f in files) {
                if (n >= 8) {
                    break
                }
                if (!first) {
                    sb.append(",")
                }
                sb.append(" ${f}")
                first = false
                n += 1
            }
            sb.append("\n")
        }
        let reply = lastReply.trimAscii()
        if (reply.size > 0) {
            sb.append("- 结果: ")
            // 同 task 切片：中文回复切点 200 可能落在多字节字符中间
            sb.append(if (reply.size > 200) { truncateUtf8(reply, 200) + "…" } else { reply })
            sb.append("\n")
        }
        return sb.toString()
    }

    /**
     * 热刷新 system prompt（技能正文 / AGENTS.md / 项目记忆由装配层重新组装）。
     *
     * 回合运行中不改 messages（provider 正在读同一列表，且中途换 system 会让
     * 本轮上下文前后不一致），只记 pending，下回合开始前换装。
     */
    public func refreshSystemPrompt(prompt: String): Unit {
        var running = false
        this.interruptLock.lock()
        try {
            match (this.roundState) {
                case RoundState.Running => running = true
                case _ => ()
            }
        } finally {
            this.interruptLock.unlock()
        }
        this.compactLock.lock()
        try {
            if (running) {
                this.pendingSystemPrompt = Some(prompt)
            } else {
                this.replaceSystemMessage(prompt)
            }
        } finally {
            this.compactLock.unlock()
        }
    }

    /** 调用方必须已持 compactLock */
    private func replaceSystemMessage(prompt: String): Unit {
        if (this.messages.size > 0 && this.messages[0].role == "system") {
            this.messages[0] = ChatMessage("system", prompt)
        } else {
            this.messages.add(ChatMessage("system", prompt), at: 0)
        }
    }

    /** 回合开始前换装 pending prompt；调用方不持锁 */
    private func applyPendingSystemPrompt(): Unit {
        this.compactLock.lock()
        try {
            match (this.pendingSystemPrompt) {
                case Some(prompt) =>
                    this.pendingSystemPrompt = None
                    this.replaceSystemMessage(prompt)
                case None => ()
            }
        } finally {
            this.compactLock.unlock()
        }
    }

    /**
     * 获取当前消息历史（供会话持久化）
     */
    public func history(): ArrayList<ChatMessage> {
        return this.messages
    }

    /**
     * 注入历史消息（恢复会话；跳过 system 由构造器管理）
     */
    public func loadHistory(history: ArrayList<ChatMessage>): Unit {
        // 注意：这里**不做**历史修复——加载侧保留原始历史（TUI 回看、摘要、compaction
        // 都按真实内容工作）；配对整形只在发上游前做（见 run 循环的 repairHistory）。
        for (m in history) {
            if (m.role != "system") {
                this.messages.add(m)
            }
        }
    }
}
