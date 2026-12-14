package cjh.agent

import std.collection.*
import stdx.encoding.json.*
import cjllm.*
import cjh.tools.*
import cjcfg.*
import cjutil.*

/**
 * 「任务没做完就收场」防护（continuation guard）测试
 *
 * 实测背景（用户 h5 小游戏会话，日志 `Agent.run 正常结束: 2 rounds, 1 tools`）：
 * 模型回一条**只有文本、没有工具调用**的答复（"测试已重写，现在运行验证："），
 * agent 便把它当回合正常结束；待办 #3 还挂在 InProgress，用户不得不追问
 * "结束了吗"才继续跑。这类"静默收场"不是看门狗、不是轮次上限，是退出判定缺一道闸。
 *
 * 契约（本文件锁定）：
 *  1. 回合以纯文本收束时，若**有待办处于 InProgress**（模型自己声明"正在做"）→ 注入
 *     续跑指令并要求模型继续调用工具，不算回合结束
 *  2. 待办全部 Completed → 立即正常结束（不得凭空续跑）
 *  3. 没有任何待办、但文本以冒号收尾（"现在运行验证："这种承接句）→ 也注入续跑
 *  4. 续跑有硬预算（maxContinuationNudges），预算耗尽必须结束，不能自旋
 *  5. 历史遗留的 Pending 待办（本轮没碰过、也没声明进行中）不触发续跑——
 *     否则用户在同一会话里问无关的新问题会被强行拉回旧任务
 *  6. 轮次软顶已注入收尾指令（wrapUp）时**不得**再续跑，避免"要求收尾"与
 *     "要求继续"两条指令打架
 *
 * 仓颉测试坑遵守：零参 lambda { => }；字符串迭代给 Byte；ArrayList 逐项 add 不假定拷贝构造。
 */

/** 脚本化 provider：每轮返回一条纯文本（无工具调用），记录调用次数与收到的消息 */
class TextOnlyProvider <: LlmProvider {
    public var callCount: Int64 = 0
    public var lastMessages: ArrayList<ChatMessage> = ArrayList<ChatMessage>()
    private let replies: ArrayList<String>

    public init(replies: ArrayList<String>) {
        this.replies = replies
    }

    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        this.callCount += 1
        this.lastMessages = ArrayList<ChatMessage>()
        for (m in messages) {
            this.lastMessages.add(m)
        }
        var idx = this.callCount - 1
        if (idx >= this.replies.size) {
            idx = this.replies.size - 1
        }
        let text = this.replies[idx]
        if (text.size > 0) {
            onDelta(text)
        }
        return ModelResponse(text, ArrayList<ToolCall>())
    }
}

/** 必失败探针工具：模拟 bash 非零退出（isError=true，正是实测贪吃蛇自测 `exit code: 1` 的形态） */
class FailingProbeTool <: CjhTool {
    public override func spec(): ToolSpec {
        return ToolSpec("failingprobe", "总是失败的测试探针", JsonObject())
    }

    public override func execute(args: JsonObject): ToolResult {
        return ToolResult("exit code: 1\nstdout:\n❌ spawnWalls 段数 6~9 got=4\n结果: 14 通过, 1 失败", true)
    }

    public override func isReadOnly(): Bool {
        return false
    }
}

/** 成功探针工具（防误触发的对照） */
class OkProbeTool <: CjhTool {
    public override func spec(): ToolSpec {
        return ToolSpec("okprobe", "总是成功的测试探针", JsonObject())
    }

    public override func execute(args: JsonObject): ToolResult {
        return ToolResult("exit code: 0\nstdout:\n15 通过, 0 失败", false)
    }

    public override func isReadOnly(): Bool {
        return false
    }
}

/**
 * 脚本化 provider：第 1 次调用返回一个 tool_call，之后一律纯文本。
 * 文本刻意**不**以冒号收尾、也**不**建待办——模拟真实模型的"承诺句"收场：
 * 「发现真实 bug，修复 spawnWalls。」
 */
class ToolThenTextProvider <: LlmProvider {
    public var callCount: Int64 = 0
    public var lastMessages: ArrayList<ChatMessage> = ArrayList<ChatMessage>()
    private let toolName: String
    private let text: String

    public init(toolName: String, text: String) {
        this.toolName = toolName
        this.text = text
    }

    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        this.callCount += 1
        this.lastMessages = ArrayList<ChatMessage>()
        for (m in messages) {
            this.lastMessages.add(m)
        }
        if (this.callCount == 1) {
            let calls = ArrayList<ToolCall>()
            calls.add(ToolCall("t1", this.toolName, JsonObject()))
            return ModelResponse("", calls)
        }
        onDelta(this.text)
        return ModelResponse(this.text, ArrayList<ToolCall>())
    }
}

/** 只发推理增量、不发正文的 provider：第 1 次调用只吐思考（正文空），之后给正文 */
class ReasoningOnlyThenTextProvider <: LlmProvider {
    public var callCount: Int64 = 0
    public var lastMessages: ArrayList<ChatMessage> = ArrayList<ChatMessage>()
    private let reasoning: String
    private let text: String

    public init(reasoning: String, text: String) {
        this.reasoning = reasoning
        this.text = text
    }

    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        this.callCount += 1
        this.lastMessages = ArrayList<ChatMessage>()
        for (m in messages) {
            this.lastMessages.add(m)
        }
        if (this.callCount == 1) {
            // 思考模式：整轮花在思维链上，正文为空、也没有 tool_calls
            onReasoning(this.reasoning)
            return ModelResponse("", ArrayList<ToolCall>())
        }
        onDelta(this.text)
        return ModelResponse(this.text, ArrayList<ToolCall>())
    }
}

/** 真·空响应 provider：第 1 次调用连推理都不发，之后给正文（对照用例用） */
class EmptyThenTextProvider <: LlmProvider {
    public var callCount: Int64 = 0
    public var lastMessages: ArrayList<ChatMessage> = ArrayList<ChatMessage>()
    private let text: String

    public init(text: String) {
        this.text = text
    }

    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        this.callCount += 1
        this.lastMessages = ArrayList<ChatMessage>()
        for (m in messages) {
            this.lastMessages.add(m)
        }
        if (this.callCount == 1) {
            return ModelResponse("", ArrayList<ToolCall>())
        }
        onDelta(this.text)
        return ModelResponse(this.text, ArrayList<ToolCall>())
    }
}

/** 每轮都调工具的 provider：模拟模型无视"收尾"指令继续干活，用于验证硬顶 */
class AlwaysToolProvider <: LlmProvider {
    public var callCount: Int64 = 0
    public var lastMessages: ArrayList<ChatMessage> = ArrayList<ChatMessage>()
    private let toolName: String

    public init(toolName: String) {
        this.toolName = toolName
    }

    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        this.callCount += 1
        this.lastMessages = ArrayList<ChatMessage>()
        for (m in messages) {
            this.lastMessages.add(m)
        }
        let calls = ArrayList<ToolCall>()
        calls.add(ToolCall("always_${this.callCount}", this.toolName, JsonObject()))
        return ModelResponse("", calls)
    }
}

/** 前 N 轮调工具，之后纯文本：用于验证续段后的续跑额度 */
class ToolRoundsThenTextProvider <: LlmProvider {
    public var callCount: Int64 = 0
    public var lastMessages: ArrayList<ChatMessage> = ArrayList<ChatMessage>()
    private let toolName: String
    private let toolRounds: Int64
    private let text: String

    public init(toolName: String, toolRounds: Int64, text: String) {
        this.toolName = toolName
        this.toolRounds = toolRounds
        this.text = text
    }

    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        this.callCount += 1
        this.lastMessages = ArrayList<ChatMessage>()
        for (m in messages) {
            this.lastMessages.add(m)
        }
        if (this.callCount <= this.toolRounds) {
            let calls = ArrayList<ToolCall>()
            calls.add(ToolCall("tr_${this.callCount}", this.toolName, JsonObject()))
            return ModelResponse("", calls)
        }
        onDelta(this.text)
        return ModelResponse(this.text, ArrayList<ToolCall>())
    }
}

@Test
public class ContinuationGuardTest {

    private func buildAgent(provider: LlmProvider, maxIter: Int64): Agent {
        let registry = ToolRegistry()
        let config = AgentConfig("test system", maxIter, Capability(), 0, 0, 6, 6000, "", "contguard")
        return Agent(provider, registry, config)
    }

    private func replies(items: Array<String>): ArrayList<String> {
        let list = ArrayList<String>()
        for (s in items) {
            list.add(s)
        }
        return list
    }

    /** 最后一次 user 消息内容（续跑指令就注在这里） */
    private func lastUserText(messages: ArrayList<ChatMessage>): String {
        var text = ""
        for (m in messages) {
            if (m.role == "user") {
                text = m.content
            }
        }
        return text
    }

    /** 契约 1：InProgress 待办未完成 → 注入续跑指令；待办始终没标完成 → 用满预算才收场 */
    @TestCase
    public func testInProgressTodoKeepsRunning(): Unit {
        let provider = TextOnlyProvider(this.replies(["现在运行验证：", "全部通过，任务完成"]))
        let agent = this.buildAgent(provider, 10)
        agent.clearTodos()
        let id = agent.addTask("跑测试验证合并规则")
        agent.updateTaskStatus(id, TodoStatus.InProgress)
        agent.run("生成 h5 小游戏")
        // 1 次原始答复 + MAX_NUDGES 次续跑（待办一直 InProgress，预算用完才结束）
        @Assert(provider.callCount, 1 + ContinuationPolicy.MAX_NUDGES)      // 不会自旋
        @Assert(this.lastUserText(provider.lastMessages).contains("还没有完成"), true)   // 指令确实注入
        agent.clearTodos()
    }

    /** 契约 2：待办全部 Completed → 立即正常结束，不凭空续跑 */
    @TestCase
    public func testAllTodosCompletedEndsImmediately(): Unit {
        let provider = TextOnlyProvider(this.replies(["任务完成，19/20 通过"]))
        let agent = this.buildAgent(provider, 10)
        agent.clearTodos()
        let id = agent.addTask("跑测试验证合并规则")
        agent.updateTaskStatus(id, TodoStatus.Completed)
        let summary = agent.run("生成 h5 小游戏")
        @Assert(provider.callCount, 1)
        @Assert(summary.reply, "任务完成，19/20 通过")
        agent.clearTodos()
    }

    /** 契约 3：无待办但文本以冒号收尾（承接句）→ 也续跑 */
    @TestCase
    public func testLeadInColonNudgesContinuation(): Unit {
        let provider = TextOnlyProvider(this.replies(["现在运行验证：", "跑完了，全绿"]))
        let agent = this.buildAgent(provider, 10)
        agent.clearTodos()
        agent.run("跑一下测试")
        @Assert(provider.callCount, 2)
        @Assert(this.lastUserText(provider.lastMessages).contains("还没有完成"), true)
        agent.clearTodos()
    }

    /** 契约 4：续跑预算有上限——模型一直交承接句也必须收场，不得自旋 */
    @TestCase
    public func testNudgeBudgetIsBounded(): Unit {
        let provider = TextOnlyProvider(this.replies(["现在运行验证："]))
        let agent = this.buildAgent(provider, 10)
        agent.clearTodos()
        let id = agent.addTask("跑测试")
        agent.updateTaskStatus(id, TodoStatus.InProgress)
        agent.run("生成 h5 小游戏")
        @Assert(provider.callCount, 1 + ContinuationPolicy.MAX_NUDGES)
        agent.clearTodos()
    }

    /** 契约 5：历史遗留 Pending 待办（本轮没碰）不触发续跑，避免拽回旧任务 */
    @TestCase
    public func testStalePendingTodoDoesNotNudge(): Unit {
        let provider = TextOnlyProvider(this.replies(["郑州今天多云，18~25℃"]))
        let agent = this.buildAgent(provider, 10)
        agent.clearTodos()
        agent.addTask("旧的未完成任务（上一轮遗留）")   // 保持 Pending，本轮不碰
        let summary = agent.run("郑州天气怎么样")
        @Assert(provider.callCount, 1)
        @Assert(summary.reply.contains("郑州"), true)
        agent.clearTodos()
    }

    /** 契约 6：轮次软顶已要求收尾时不得再续跑（两条指令不能打架） */
    @TestCase
    public func testNoNudgeAtSoftCap(): Unit {
        let provider = TextOnlyProvider(this.replies(["现在运行验证："]))
        let agent = this.buildAgent(provider, 1)     // 软顶 1 轮：本轮结束即到软顶
        agent.clearTodos()
        let id = agent.addTask("跑测试")
        agent.updateTaskStatus(id, TodoStatus.InProgress)
        agent.run("生成 h5 小游戏")
        // 到软顶就直接收场：只 1 次调用，不再续跑
        @Assert(provider.callCount, 1)
        agent.clearTodos()
    }

    /**
     * 契约 7：只有 Pending 待办（模型先列计划再干活）不算"未收尾"。
     *
     * 这条专门锁 `--mock` 端到端：mock 先 todo_write 三条 Pending 再派子代理，
     * 收尾是纯文本答复——若把 Pending 当未完成，每轮会多续跑两次，
     * pty 断言的 `4 rounds` 全部失真。
     */
    @TestCase
    public func testPendingOnlyTodosDoNotNudge(): Unit {
        let provider = TextOnlyProvider(this.replies(["所有工具已执行完毕，任务完成。"]))
        let agent = this.buildAgent(provider, 10)
        agent.clearTodos()
        agent.addTask("汇总1：项目结构和主要模块")
        agent.addTask("汇总2：配置文件的组成")
        agent.addTask("汇总3：测试的组织方式")
        let summary = agent.run("跑 mock 端到端")
        @Assert(provider.callCount, 1)
        @Assert(summary.reply.contains("任务完成"), true)
        agent.clearTodos()
    }

    /**
     * 契约 8：最后一次工具调用**失败**、随后只回纯文本 → 必须续跑。
     *
     * 真实会话铁证（2026-11-06 贪吃蛇 E2E，真实 provider）：模型跑自测拿到
     * `exit code: 1`（`❌ spawnWalls 段数 6~9 got=4`），随后只回一句
     * 「发现真实 bug：…修复 spawnWalls，要求整段有效才计入并重试。」就收场——
     * 工具没再调、bug 没修、也没给用户最终答复。
     *
     * 它同时漏过旧判据的两条腿：本轮模型**从未建待办**（推理型模型常态），
     * 那句承诺句又以**句号**收尾而非冒号。所以要有一条不依赖措辞的
     * 结构性判据：**上一批工具结果里有失败，模型却只回文本 → 视为未收尾**。
     */
    @TestCase
    public func testToolFailureThenTextNudges(): Unit {
        let provider = ToolThenTextProvider("failingprobe", "发现真实 bug，修复 spawnWalls。")
        let registry = ToolRegistry()
        registry.register(FailingProbeTool())
        let config = AgentConfig("test system", 10, Capability(), 0, 0, 6, 6000, "", "contguard")
        let agent = Agent(provider, registry, config)
        agent.clearTodos()
        agent.run("做一个贪吃蛇小游戏并自测")
        // 1 次工具轮 + 1 次纯文本收束 + MAX_NUDGES 次续跑（失败信号未消除，用满预算才收场）
        @Assert(provider.callCount, 2 + ContinuationPolicy.MAX_NUDGES)
        @Assert(this.lastUserText(provider.lastMessages).contains("还没有完成"), true)   // 指令确实注入
        @Assert(this.lastUserText(provider.lastMessages).contains("工具"), true)         // 且点明了"工具失败"
        agent.clearTodos()
    }

    /**
     * 契约 9：最后一次工具调用**成功**、随后纯文本收束 → 照旧正常结束，不得凭空续跑。
     *
     * 没有这条对照，契约 8 可以靠"无条件续跑"作弊，`--mock` 与 pty 的轮数全失真。
     */
    @TestCase
    public func testToolSuccessThenTextDoesNotNudge(): Unit {
        let provider = ToolThenTextProvider("okprobe", "文件已写入，任务完成。")
        let registry = ToolRegistry()
        registry.register(OkProbeTool())
        let config = AgentConfig("test system", 10, Capability(), 0, 0, 6, 6000, "", "contguard")
        let agent = Agent(provider, registry, config)
        agent.clearTodos()
        let summary = agent.run("做一个贪吃蛇小游戏并自测")
        @Assert(provider.callCount, 2)          // 工具轮 + 收尾答复，没有多余续跑
        @Assert(summary.reply.contains("任务完成"), true)
        agent.clearTodos()
    }

    /**
     * 契约 10：**只吐推理、正文为空**的响应不得被判成"空响应"。
     *
     * 真实实测（2026-11-06 贪吃蛇 E2E，推理型模型 `glm-5.3-flash`）：
     * 回合内记了两次 `LLM 返回空响应，重试 1/3`、`重试 2/3`（间隔 79s），
     * 而埋点显示 `deltas=17480 chars=63909` —— 响应里明明有增量，只是全在**思维链**里，
     * 正文空、也没有 tool_calls。旧判定只认 `text` 和 `tool_calls`，于是把整轮当空响应重跑：
     * 既让模型把同一段长思考重做一遍（590s 里约 158s 空转），
     * 又用"你上一条回复为空"这种不准确的措辞去质问它。
     *
     * 契约：推理有增量 → 不算空响应（不计 emptyRetries），改为注入"只给正文/直接调工具"的
     * 针对性续写指令。
     */
    @TestCase
    public func testReasoningOnlyIsNotEmptyResponse(): Unit {
        let provider = ReasoningOnlyThenTextProvider("先看下配置怎么解析，再决定改哪里……", "已改好，任务完成。")
        let agent = this.buildAgent(provider, 10)
        agent.clearTodos()
        let summary = agent.run("改一下配置")
        @Assert(provider.callCount, 2)                                   // 续写一轮后拿到正文
        let last = this.lastUserText(provider.lastMessages)
        @Assert(last.contains("只输出了思考内容"), true)                   // 注入的是针对性指令
        @Assert(last.contains("previous response was empty"), false)      // 不是旧的空响应提示
        @Assert(summary.reply.contains("任务完成"), true)
        agent.clearTodos()
    }

    /** 契约 11：连推理都没有的真·空响应，照旧走空响应重试（别把老路径改坏） */
    @TestCase
    public func testTrulyEmptyStillRetried(): Unit {
        let provider = EmptyThenTextProvider("任务完成。")
        let agent = this.buildAgent(provider, 10)
        agent.clearTodos()
        let summary = agent.run("改一下配置")
        @Assert(provider.callCount, 2)
        @Assert(this.lastUserText(provider.lastMessages).contains("previous response was empty"), true)
        @Assert(summary.reply.contains("任务完成"), true)
        agent.clearTodos()
    }

    /**
     * 契约 12：续段后的续跑额度按**本段累计预算**判断，而不是死写 maxIterations。
     *
     * maxIterations=2：前两轮工具调用撞软顶 → 因有 InProgress 待办续到第 2 段
     * （segCap=4）；第 3 轮纯文本（承接句）发生在 iterations=3，旧条件
     * `iterations < maxIterations`（3<2）直接把续跑额度吞掉，任务当场收场。
     */
    @TestCase
    public func testNudgeWorksInsideExtendedSegment(): Unit {
        let provider = ToolRoundsThenTextProvider("okprobe", 2, "现在运行验证：")
        let registry = ToolRegistry()
        registry.register(OkProbeTool())
        let config = AgentConfig("test system", 2, Capability(), 0, 0, 6, 6000, "", "contguard")
        let agent = Agent(provider, registry, config)
        agent.clearTodos()
        let id = agent.addTask("跑测试验证合并规则")
        agent.updateTaskStatus(id, TodoStatus.InProgress)
        agent.run("生成 h5 小游戏")
        // 2 轮工具 + 第 2 段纯文本承接句 + 续跑后的文本收尾（旧代码只有前三次）
        @Assert(provider.callCount, 4)
        @Assert(this.lastUserText(provider.lastMessages).contains("还没有完成"), true)
        agent.clearTodos()
    }

    /**
     * 契约 13：收尾窗口从**实际收尾点**起算，不是从全部段数用尽处起算。
     *
     * maxIterations=2、无待办：第 2 轮撞软顶即 WrapUp，硬顶应为 2+10=12；
     * 旧算法 `2*3+10=16` 会允许模型在收尾后继续干 14 轮（收尾窗口被放大）。
     */
    @TestCase
    public func testHardCapTiedToWrapUp(): Unit {
        let provider = AlwaysToolProvider("okprobe")
        let registry = ToolRegistry()
        registry.register(OkProbeTool())
        let config = AgentConfig("test system", 2, Capability(), 0, 0, 6, 6000, "", "contguard")
        let agent = Agent(provider, registry, config)
        agent.clearTodos()
        let summary = agent.run("一直调工具，不要收尾")
        @Assert(provider.callCount, 12)     // 2 轮正常预算 + 10 轮收尾窗口
        @Assert(summary.reply.contains("12"), true)
        agent.clearTodos()
    }
}

/**
 * 轮次预算续段（capAction / segmentNotice）
 *
 * 实测 2026-11-06 16:30（用户十平台发文任务）：`Agent.run 正常结束: 51 rounds, 69 tools`，
 * 50 轮预算里 59 次 bash 几乎全是 `sed -n '595,645p' src/oschina.cj` 这类分段扫源码——
 * 预算被**探索**吃光，第 51 轮模型按老软顶指令交了「任务中止·任务未完成」，
 * 用户看到的就是"异常结束"。
 *
 * 契约：
 *  1. 撞软顶时还有未完成待办 + 段数没用尽 → Extend（续一段预算接着做）
 *  2. 待办全部 Completed → WrapUp（活干完了，正常收尾，不得凭空续段）
 *  3. 段数用尽 → WrapUp（哪怕还有活：预算必须有界，不能自旋）
 *  4. MAX_SEGMENTS=1 等价于老行为（任何情况下都收尾）
 *  5. 续段指令必须点名未完成待办，并明确禁止"用 bash 的 sed 分段扫源码"
 */
@Test
public class CapActionTest {

    // 枚举不能 ==（仓颉约束），用 match 取名比较
    private func actionName(a: CapAction): String {
        match (a) {
            case CapAction.Extend => return "Extend"
            case CapAction.WrapUp => return "WrapUp"
        }
    }

    @TestCase
    public func testExtendsWhenTodosUnfinished(): Unit {
        // 首段撞顶 + 3 项待办未完成 + 还有段数 → 续
        @Assert(this.actionName(ContinuationPolicy.capAction(1, 3, 3)), "Extend")
    }

    @TestCase
    public func testWrapsUpWhenAllTodosDone(): Unit {
        // 活干完了就收尾：不能因为"撞顶"这个事实本身而续段
        @Assert(this.actionName(ContinuationPolicy.capAction(1, 3, 0)), "WrapUp")
    }

    @TestCase
    public func testWrapsUpWhenSegmentsExhausted(): Unit {
        // 段数用尽：还有 5 项没做完也必须收尾（预算有界，防自旋）
        @Assert(this.actionName(ContinuationPolicy.capAction(3, 3, 5)), "WrapUp")
        // 单段配置 = 老行为
        @Assert(this.actionName(ContinuationPolicy.capAction(1, 1, 2)), "WrapUp")
    }

    @TestCase
    public func testLastSegmentBoundary(): Unit {
        // 3 段预算：第 2 段撞顶还能续（2<3），第 3 段撞顶必须收尾
        @Assert(this.actionName(ContinuationPolicy.capAction(2, 3, 1)), "Extend")
        @Assert(this.actionName(ContinuationPolicy.capAction(3, 3, 1)), "WrapUp")
    }

    @TestCase
    public func testDefaultBudgetIsBounded(): Unit {
        // 默认最多 3 段（含首段）——上限写死，避免"续段"把 maxIterations 变成摆设
        @Assert(ContinuationPolicy.MAX_SEGMENTS, 3)
    }

    @TestCase
    public func testEarlyBudgetWarningWindow(): Unit {
        // 50 轮预算：45 轮起提示（剩 5），之前不吵
        @Assert(ContinuationPolicy.shouldWarnRoundBudget(44, 50), false)
        @Assert(ContinuationPolicy.shouldWarnRoundBudget(45, 50), true)
        @Assert(ContinuationPolicy.shouldWarnRoundBudget(49, 50), true)
        // 已到软顶交给 capAction 收尾，不重复提示；0 轮不提示
        @Assert(ContinuationPolicy.shouldWarnRoundBudget(50, 50), false)
        @Assert(ContinuationPolicy.shouldWarnRoundBudget(0, 50), false)
        // 小预算不提示：5 轮窗口会覆盖大半程，只有长预算（≥20）才提前收束
        @Assert(ContinuationPolicy.shouldWarnRoundBudget(3, 8), false)
        @Assert(ContinuationPolicy.shouldWarnRoundBudget(15, 20), true)
        @Assert(ContinuationPolicy.shouldWarnRoundBudget(14, 19), false)
    }

    @TestCase
    public func testEarlyBudgetWarningNoticeIsActionable(): Unit {
        let n = ContinuationPolicy.budgetWarningNotice(4, 50)
        @Assert(n.contains("只剩 4 轮"), true)
        @Assert(n.contains("不要再开启新的探索"), true)
        @Assert(n.contains("剩余步骤"), true)
        // 提示不得让模型提前收场时谎称完成
        @Assert(n.contains("不要假装完成"), true)
    }

    @TestCase
    public func testSegmentNoticeListsOpenTodos(): Unit {
        let a = TodoItem(1, "读完 cspub 源码")
        a.status = TodoStatus.InProgress
        let b = TodoItem(2, "写文章")
        let open = ArrayList<TodoItem>()
        open.add(a)
        open.add(b)
        let n = ContinuationPolicy.segmentNotice(open, 2, 3, 100)
        @Assert(n.contains("第 2/3 段"), true)
        // 段预算要写清楚，模型才知道本段还能干多少
        @Assert(n.contains("100 轮"), true)
        // 未完成待办要逐条点名（含状态），否则模型不知道还剩什么
        @Assert(n.contains("#1 [in_progress] 读完 cspub 源码"), true)
        @Assert(n.contains("#2 [pending] 写文章"), true)
        // 吃一堑长一智：明确引导 read_file，别再拿 sed 分段扫
        @Assert(n.contains("read_file"), true)
        @Assert(n.contains("sed"), true)
    }

    /**
     * issue #20 回归：bash_start 起了后台任务但模型直接纯文本收尾 → 必须续跑。
     *
     * 真实会话（wait 基准场景）：模型调 bash_start 后只回一句「后台任务已启动」就结束，
     * done.txt 永远不被读取。旧判据只看待办/工具失败/承接句，漏掉"存在未收割后台任务"。
     */
    @TestCase
    public func testUnfinishedBgTaskNudges(): Unit {
        // 纯函数判据：hasUnfinishedBgTask=true 时必续跑，与文本内容无关
        @Assert(ContinuationPolicy.needsContinuation("后台任务已启动。", false, false, true), true)
        // 对照：无后台任务、无待办、无工具失败、文本不以冒号收尾 → 不续跑
        @Assert(ContinuationPolicy.needsContinuation("任务完成。", false, false, false), false)
        // 优先级：hasInProgress 仍优先于后台任务判据（两者任一为 true 即续跑）
        @Assert(ContinuationPolicy.needsContinuation("完成。", true, false, false), true)
    }
}

