package cjh

import cjutil.*

import std.collection.*
import std.env.*
import std.fs.*
import std.net.*
import std.process.*
import std.time.*
import stdx.encoding.json.*
import cjllm.*
import cjcfg.*
import cjutil.*
import cjh.tools.*
import cjh.agent.*
import cjh.tui.*
import cjterm.*
import stdx.crypto.keys.*

/**
 * 根包（cjh）纯函数单元测试：
 * - Skills 子系统：frontmatter 解析、工具计数、白名单过滤、技能加载
 * - tool_format：工具参数紧凑显示
 * - TaskTool：子代理派发校验
 *
 * 注意：cjh 是 executable 根包，测试文件必须放本包内（cjh.tests 无法 import 根包）。
 */

func coreTestTempDir(name: String): String {
    let dir = tmpPath("cjh_ut_") + name
    removeTreeForTest(dir)
    Directory.create(dir, recursive: true)
    return dir
}

func coreWriteTextFile(path: String, content: String): Unit {
    File.writeTo(path, content.toArray())
}

func removeTreeForTest(path: String): Unit {
    // Cangjie 1.2.0 迁移 + 跨平台：原实现 shell 出去调 `/bin/bash -c "rm -rf"`，
    // Windows 上没有 /bin/bash、异常被吞 → 清理静默失败，下一次 Directory.create
    // 报 "path is already exists"（skills/trust 等用例因此 ERROR）
    try {
        removeIfExists(path, recursive: true)
    } catch (e: Exception) {
        // 忽略清理失败
    }
}

@Test
public class CoreSkillsTest {

    @TestCase
    public func testParseFrontmatterScalars(): Unit {
        let fm = "name: my-skill\ndescription: 这是一个技能\nenabled: true\n"
        let fields = parseFrontmatter(fm)
        @Assert(fields.get("name").getOrThrow(), "my-skill")
        @Assert(fields.get("description").getOrThrow(), "这是一个技能")
        @Assert(fields.get("enabled").getOrThrow(), "true")
    }

    @TestCase
    public func testParseFrontmatterMultilineBlock(): Unit {
        let fm = "name: skill\n" +
            "tools:\n" +
            "  [\n" +
            "    {\"name\": \"a\"},\n" +
            "    {\"name\": \"b\"}\n" +
            "  ]\n" +
            "other: x\n"
        let fields = parseFrontmatter(fm)
        @Assert(fields.get("name").getOrThrow(), "skill")
        let tools = fields.get("tools").getOrThrow()
        @Assert(tools.contains("\"name\": \"a\""), true)
        @Assert(tools.contains("\"name\": \"b\""), true)
        @Assert(fields.get("other").getOrThrow(), "x")
    }

    @TestCase
    public func testParseFrontmatterCommentsAndEmpty(): Unit {
        let fm = "# 注释行\n\nname: skill\n"
        let fields = parseFrontmatter(fm)
        @Assert(fields.get("name").getOrThrow(), "skill")
        @Assert(fields.size, 1)
    }

    @TestCase
    public func testParseFrontmatterEmptyInput(): Unit {
        @Assert(parseFrontmatter("").size, 0)
    }

    @TestCase
    public func testParseFrontmatterColonInValue(): Unit {
        let fields = parseFrontmatter("description: 修复: 缓存问题\n")
        @Assert(fields.get("description").getOrThrow(), "修复: 缓存问题")
    }

    @TestCase
    public func testCountSkillTools(): Unit {
        @Assert(countSkillTools("[{\"name\":\"a\"},{\"name\":\"b\"},{\"name\":\"c\"}]"), 3)
        @Assert(countSkillTools("[]"), 0)
        @Assert(countSkillTools("not json"), 0)
        @Assert(countSkillTools("{\"name\":\"not array\"}"), 0)
    }

    @TestCase
    public func testSkillEnabledWhitelist(): Unit {
        var enabled = ArrayList<String>()
        enabled.add("a")
        enabled.add("b")
        @Assert(skillEnabled("a", enabled), true)
        @Assert(skillEnabled("c", enabled), false)
        var empty = ArrayList<String>()
        @Assert(skillEnabled("anything", empty), true)
    }

    @TestCase
    public func testSkillIndexContainsNamesAndDescriptionsNotBodies(): Unit {
        let dir = coreTestTempDir("skills")
        coreWriteTextFile(dir + "/one.md",
            "---\nname: skill-one\ndescription: 第一个\n---\n技能一指令")
        coreWriteTextFile(dir + "/two.md",
            "---\nname: skill-two\ndescription: 第二个\n---\n技能二指令")
        var enabled = ArrayList<String>()
        let allResult = loadSkillIndexWithBudget(dir, enabled, Int64.Max)
        let (all, statuses) = allResult
        @Assert(all.contains("- **skill-one**: 第一个"), true)
        @Assert(all.contains("- **skill-two**: 第二个"), true)
        // 渐进披露：正文绝不进入 system prompt 索引
        @Assert(all.contains("技能一指令"), false)
        @Assert(all.contains("技能二指令"), false)
        @Assert(all.contains("### Skill:"), false)
        @Assert(statuses.size, 2)
        @Assert(statuses[0].name, "skill-one")
        @Assert(statuses[0].bodyBytes > 0, true)
        @Assert(statuses[0].indexBytes, all.split("\n", -1)[0].size)
        var whitelist = ArrayList<String>()
        whitelist.add("skill-one")
        let filteredResult = loadSkillIndexWithBudget(dir, whitelist, Int64.Max)
        let (filtered, filteredStatuses) = filteredResult
        @Assert(filtered.contains("skill-one"), true)
        @Assert(filtered.contains("skill-two"), false)
        @Assert(filteredStatuses.size, 2)
        @Assert(filteredStatuses[1].reason, "disabled")
    }

    @TestCase
    public func testLoadSkillIndexNonexistentDir(): Unit {
        var enabled = ArrayList<String>()
        let result = loadSkillIndexWithBudget(tmpPath("cjh_ut_no_such_skills_dir"), enabled, Int64.Max)
        let (text, statuses) = result
        @Assert(text, "")
        @Assert(statuses.size, 0)
    }

    @TestCase
    public func testScanSkillsBodyTrimmedAndToolsKept(): Unit {
        let dir = coreTestTempDir("skills2")
        coreWriteTextFile(dir + "/t.md",
            "---\nname: t\ndescription: 测试\ntools: [{\"name\":\"x\"}]\n---\n  正文内容  \n")
        var enabled = ArrayList<String>()
        let skills = scanSkills(dir, enabled)
        @Assert(skills.size, 1)
        @Assert(skills[0].name, "t")
        @Assert(skills[0].description, "测试")
        @Assert(skills[0].body, "正文内容")
        @Assert(countSkillTools(skills[0].toolsJson), 1)
    }

    @TestCase
    public func testSkillIndexBudgetSkipsWholeEntryAndKeepsLaterSmallOne(): Unit {
        // 索引按整行取舍：长描述整条跳过，不能截断；后面的短条目仍要列出
        let dir = coreTestTempDir("skills_budget")
        let bigDesc = coreRepeatText("A", 500)
        coreWriteTextFile(dir + "/a-big.md", "---\nname: a-big\ndescription: ${bigDesc}\n---\nBIG-BODY")
        coreWriteTextFile(dir + "/z-small.md", "---\nname: z-small\ndescription: S\n---\nSMALL-BODY")
        var enabled = ArrayList<String>()
        let result = loadSkillIndexWithBudget(dir, enabled, 80)
        let (text, statuses) = result
        @Assert(text.contains("- **z-small**: S"), true)
        @Assert(text.contains("a-big"), false)
        @Assert(text.contains("AAAA"), false)
        @Assert(text.contains("BIG-BODY"), false)
        @Assert(statuses.size, 2)
        @Assert(statuses[0].name, "a-big")
        @Assert(statuses[0].injected, false)
        @Assert(statuses[0].reason, "over_budget")
        @Assert(statuses[0].bodyBytes, 8)
        @Assert(statuses[1].name, "z-small")
        @Assert(statuses[1].injected, true)
        @Assert(statuses[1].reason, "")
    }

    @TestCase
    public func testLoadSkillIndexDisabledReportedNotInjected(): Unit {
        let dir = coreTestTempDir("skills_disabled")
        coreWriteTextFile(dir + "/one.md", "---\nname: one\ndescription: d\n---\nONE")
        var whitelist = ArrayList<String>()
        whitelist.add("other")
        let result = loadSkillIndexWithBudget(dir, whitelist, Int64.Max)
        let (text, statuses) = result
        @Assert(text, "")
        @Assert(statuses.size, 1)
        @Assert(statuses[0].injected, false)
        @Assert(statuses[0].reason, "disabled")
    }

    @TestCase
    public func testSkillLoadToolReturnsBodyOnDemand(): Unit {
        let dir = coreTestTempDir("skills_load")
        coreWriteTextFile(dir + "/one.md",
            "---\nname: skill-one\ndescription: 第一个\n---\n技能一指令\n第二行")
        let tool = SkillLoadTool(dir, ArrayList<String>())
        @Assert(tool.isReadOnly(), true)
        @Assert(tool.spec().name, "skill_load")
        var args = JsonObject()
        args.put("name", JsonString("skill-one"))
        let r = tool.execute(args)
        @Assert(r.isError, false)
        @Assert(r.content.contains("# Skill: skill-one"), true)
        @Assert(r.content.contains("技能一指令\n第二行"), true)
        @Assert(r.content.contains(dir + "/one.md"), true)
    }

    @TestCase
    public func testSkillLoadToolRejectsMissingUnknownDisabledAndTraversal(): Unit {
        let dir = coreTestTempDir("skills_load_errors")
        coreWriteTextFile(dir + "/one.md", "---\nname: one\ndescription: d\n---\nONE")
        var whitelist = ArrayList<String>()
        whitelist.add("other")
        let tool = SkillLoadTool(dir, whitelist)
        var missing = JsonObject()
        let missingResult = tool.execute(missing)
        @Assert(missingResult.isError, true)
        @Assert(missingResult.content.contains("name"), true)
        var unknown = JsonObject()
        unknown.put("name", JsonString("no-such"))
        let unknownResult = tool.execute(unknown)
        @Assert(unknownResult.isError, true)
        @Assert(unknownResult.content.contains("未知技能"), true)
        // 目录里的 one 被白名单禁用：不能被路径/名称绕过
        var disabled = JsonObject()
        disabled.put("name", JsonString("one"))
        let disabledResult = tool.execute(disabled)
        @Assert(disabledResult.isError, true)
        @Assert(disabledResult.content.contains("已禁用"), true)
        var traversal = JsonObject()
        traversal.put("name", JsonString("../one"))
        let traversalResult = tool.execute(traversal)
        @Assert(traversalResult.isError, true)
        @Assert(traversalResult.content.contains("未知技能"), true)
    }

    @TestCase
    public func testLoadSkillToolsRegistersLoaderEvenWithMissingDir(): Unit {
        let registry = ToolRegistry()
        loadSkillTools(tmpPath("cjh_ut_no_such_skills_dir"), registry, ArrayList<String>())
        @Assert(registry.has("skill_load"), true)
    }

    @TestCase
    public func testListSkillsShowsWhyNotInjected(): Unit {
        // /skills 与 buildSystemPrompt 同源：超预算/禁用要可见，且明确正文仍可 skill_load
        let dir = coreTestTempDir("skills_list_status")
        let bigDesc = coreRepeatText("d", 200)
        coreWriteTextFile(dir + "/big-skill.md",
            "---\nname: big-skill\ndescription: ${bigDesc}\n---\nBIG-BODY")
        coreWriteTextFile(dir + "/small-skill.md",
            "---\nname: small-skill\ndescription: S\n---\nSMALL-BODY")
        coreWriteTextFile(dir + "/off-skill.md",
            "---\nname: off-skill\ndescription: O\n---\nOFF-BODY")
        var whitelist = ArrayList<String>()
        whitelist.add("big-skill")
        whitelist.add("small-skill")
        let app = TuiApp()
        listSkills(dir, whitelist, 60, app)
        let out = app.testOutputText()
        @Assert(out.contains("索引预算 60B"), true)
        @Assert(out.contains("big-skill"), true)
        @Assert(out.contains("索引超预算（未注入）"), true)
        @Assert(out.contains("仍可 skill_load"), true)
        @Assert(out.contains("small-skill"), true)
        @Assert(out.contains("已注入索引"), true)
        @Assert(out.contains("off-skill"), true)
        @Assert(out.contains("禁用"), true)
        @Assert(out.contains("超预算只影响索引注入"), true)
        removeTreeForTest(dir)
    }
}

@Test
public class CoreToolFormatTest {

    @TestCase
    public func testFormatToolArgsBash(): Unit {
        var args = JsonObject()
        args.put("command", JsonString("ls -la"))
        @Assert(formatToolArgs("bash", args), "ls -la")
    }

    @TestCase
    public func testFormatToolArgsReadFile(): Unit {
        var args = JsonObject()
        args.put("path", JsonString("src/main.cj"))
        @Assert(formatToolArgs("read_file", args), "src/main.cj")
    }

    @TestCase
    public func testFormatToolArgsMultiField(): Unit {
        var args = JsonObject()
        args.put("path", JsonString("src"))
        args.put("pattern", JsonString("TODO"))
        let result = formatToolArgs("grep", args)
        @Assert(result.contains("src"), true)
        @Assert(result.contains("pattern: TODO"), true)
    }

    @TestCase
    public func testFormatToolArgsTruncation(): Unit {
        var args = JsonObject()
        args.put("path", JsonString(coreRepeatStr("x", 200)))
        let result = formatToolArgs("read_file", args)
        @Assert(result.endsWith("…"), true)
        @Assert(result.size <= 125, true)
    }

    @TestCase
    public func testFormatToolArgsEmpty(): Unit {
        @Assert(formatToolArgs("bash", JsonObject()), "")
    }

    private func coreRepeatStr(s: String, n: Int64): String {
        var sb = StringBuilder()
        for (i in 0..n) {
            sb.append(s)
        }
        return sb.toString()
    }
}

@Test
public class CoreTaskToolTest {

    @TestCase
    public func testTaskToolSpawn(): Unit {
        let tool = TaskTool({ description, prompt, subagentType, _ =>
            TaskSpawnResult("子代理结果: ${prompt}", 3, 100, 50)
        })
        var args = JsonObject()
        args.put("description", JsonString("测试任务"))
        args.put("prompt", JsonString("做某事"))
        args.put("subagent_type", JsonString("worker"))
        let result = tool.execute(args)
        @Assert(result.isError, false)
        @Assert(result.content.contains("├─ [worker] 测试任务 · ok · 迭代 3"), true)
        @Assert(result.content.contains("↑100 ↓50"), true)
        @Assert(result.content.contains("└─ (task 结束)"), true)
    }

    @TestCase
    public func testTaskToolMissingParams(): Unit {
        let tool = TaskTool({ _, _, _, _ => TaskSpawnResult("", 0, 0, 0) })
        var args = JsonObject()
        args.put("description", JsonString("只有描述"))
        let result = tool.execute(args)
        @Assert(result.isError, true)
    }

    @TestCase
    public func testTaskToolInvalidSubagentType(): Unit {
        let tool = TaskTool({ _, _, _, _ => TaskSpawnResult("", 0, 0, 0) })
        var args = JsonObject()
        args.put("description", JsonString("d"))
        args.put("prompt", JsonString("p"))
        args.put("subagent_type", JsonString("hacker"))
        let result = tool.execute(args)
        @Assert(result.isError, true)
        @Assert(result.content.contains("无效的 subagent_type"), true)
    }

    @TestCase
    public func testTaskToolEmptyPrompt(): Unit {
        let tool = TaskTool({ _, _, _, _ => TaskSpawnResult("", 0, 0, 0) })
        var args = JsonObject()
        args.put("description", JsonString("d"))
        args.put("prompt", JsonString(""))
        let result = tool.execute(args)
        @Assert(result.isError, true)
    }
}

// ==================== P1a：makeProvider 接线 ====================
// 注意：makeProvider 对 OpenAiProvider 会后台 spawn warmup（内部异常静默）；
// 测试断言的是装配结果（provider 类型 + 采样参数），不依赖 warmup 完成。

@Test
public class P1aMakeProviderTest {
    /** makeProvider 后清理 provider 环境变量，防止污染后续用例 */
    func cleanupProviderEnv(): Unit {
        removeVariable("CJH_PROVIDER")
        removeVariable("ANTHROPIC_BASE_URL")
        removeVariable("ANTHROPIC_API_KEY")
    }

    @TestCase
    public func testMakeProviderOpenAiWiring(): Unit {
        // baseUrl 不能含 localhost/127.0.0.1（makeProvider 会据此误判为 Ollama）；
        // 用不可解析主机名：warmup 是后台 spawn 且内部异常静默，不影响断言
        cleanupProviderEnv()
        let cfg = CjhConfig()
        cfg.baseUrl = "http://openai.mock:18210"
        cfg.apiKey = "k"
        cfg.model = "m"
        cfg.temperature = 0.3
        cfg.maxTokens = 4096
        cfg.reasoningEffort = "medium"
        let p = makeProvider(cfg)
        let isOa = match (p) {
            case _: OpenAiProvider => true
            case _ => false
        }
        @Assert(isOa, true)
        match (p) {
            case oa: OpenAiProvider =>
                @Assert(oa.reasoningEffort, "medium")
                @Assert(oa.temperature, 0.3)
                @Assert(oa.maxTokens, 4096)
            case _ => ()
        }
    }

    @TestCase
    public func testMakeProviderAnthropicWiring(): Unit {
        cleanupProviderEnv()
        setVariable("CJH_PROVIDER", "anthropic")
        setVariable("ANTHROPIC_BASE_URL", "http://127.0.0.1:18211")
        setVariable("ANTHROPIC_API_KEY", "ak")
        let cfg = CjhConfig()
        cfg.apiKey = "ignored"
        cfg.model = "claude-x"
        cfg.reasoningEffort = "high"
        let p = makeProvider(cfg)
        let isAp = match (p) {
            case _: AnthropicProvider => true
            case _ => false
        }
        @Assert(isAp, true)
        match (p) {
            case ap: AnthropicProvider =>
                // high → 8192；maxTokens 默认 16384 > 8192 无降级
                @Assert(ap.thinkingBudget, 8192)
                @Assert(ap.model, "claude-x")
            case _ => ()
        }
        cleanupProviderEnv()
    }

    @TestCase
    public func testMakeProviderOllamaWiring(): Unit {
        cleanupProviderEnv()
        setVariable("CJH_PROVIDER", "ollama")
        let cfg = CjhConfig()
        cfg.baseUrl = "http://127.0.0.1:11434"
        cfg.model = "llama"
        cfg.reasoningEffort = "low"
        let p = makeProvider(cfg)
        let isOp = match (p) {
            case _: OllamaProvider => true
            case _ => false
        }
        @Assert(isOp, true)
        match (p) {
            case op: OllamaProvider =>
                @Assert(op.model, "llama")
            case _ => ()
        }
        cleanupProviderEnv()
    }
}

// ==================== V3 Step 3：信任列表（trusted-publishers）====================

/**
 * 构造带真实 SM2 签名的插件（复用 signed-demo 的签名流程：
 * checksum → SM2 密钥对 → 公钥 DER hex → 签 checksum → 写 plugin.json）。
 * 工具脚本放插件目录根（sha256DirExcluding 用非递归 walk，resolveScript 禁止 ..）。
 */
func coreMakeSignedPlugin(base: String, pluginName: String, publisher: String): Unit {
    let pluginDir = base + "/" + pluginName
    Directory.create(pluginDir, recursive: true)
    File.writeTo(pluginDir + "/run.sh", stringToBytes("echo hi"))
    // 1. checksum（排除 plugin.json）
    let checksum = sha256DirExcluding(pluginDir, "plugin.json")
    // 2. SM2 密钥对（测试用，真实场景私钥离线保管）
    let privateKey = SM2PrivateKey()
    let publicKey = SM2PublicKey(privateKey)
    // 3. 公钥 DER → hex
    let pubkeyHex = bytesToHex(publicKey.encodeToDer().body)
    // 4. 用私钥签 checksum 字节
    let signatureHex = bytesToHex(signSm2(privateKey, hexToBytes(checksum)))
    // 5. 组装 plugin.json（四字段齐全 + 一个工具）
    var tool = JsonObject()
    tool.put("name", JsonString(pluginName + "_tool"))
    tool.put("description", JsonString("trust test tool"))
    tool.put("command", JsonString("run.sh"))
    let tools = JsonArray()
    tools.add(tool)
    var obj = JsonObject()
    obj.put("name", JsonString(pluginName))
    obj.put("publisher", JsonString(publisher))
    obj.put("checksum", JsonString(checksum))
    obj.put("pubkey", JsonString(pubkeyHex))
    obj.put("signature", JsonString(signatureHex))
    obj.put("tools", tools)
    File.writeTo(pluginDir + "/plugin.json", stringToBytes(obj.toJsonString()))
}

/**
 * 构造无签名插件
 */
func coreMakePlainPlugin(base: String, pluginName: String): Unit {
    let pluginDir = base + "/" + pluginName
    Directory.create(pluginDir, recursive: true)
    File.writeTo(pluginDir + "/run.sh", stringToBytes("echo hi"))
    var tool = JsonObject()
    tool.put("name", JsonString(pluginName + "_tool"))
    tool.put("command", JsonString("run.sh"))
    let tools = JsonArray()
    tools.add(tool)
    var obj = JsonObject()
    obj.put("name", JsonString(pluginName))
    obj.put("tools", tools)
    File.writeTo(pluginDir + "/plugin.json", stringToBytes(obj.toJsonString()))
}

@Test
public class CoreTrustTest {

    @TestCase
    public func testParseTrustList(): Unit {
        let text = "# comment\n\n  alice  \nbob\n#another\n"
        let list = parseTrustList(text)
        @Assert(list.size, 2)
        @Assert(list.contains("alice"), true)
        @Assert(list.contains("bob"), true)
    }

    @TestCase
    public func testTrustAdd(): Unit {
        let dir = coreTestTempDir("trust_add")
        let path = dir + "/trusted-publishers"
        // @Assert 对 enum 泛型推断失败，用 match 转 Bool 断言
        let isAdded = match (trustAdd(path, "alice")) {
            case TrustResult.Added => true
            case _ => false
        }
        @Assert(isAdded, true)
        let isDup = match (trustAdd(path, "alice")) {
            case TrustResult.AlreadyTrusted => true
            case _ => false
        }
        @Assert(isDup, true)
        let isEmpty = match (trustAdd(path, "")) {
            case TrustResult.EmptyEntry => true
            case _ => false
        }
        @Assert(isEmpty, true)
        let list = readTrustList(path)
        @Assert(list.size, 1)
        @Assert(list.contains("alice"), true)
        removeTreeForTest(dir)
    }

    @TestCase
    public func testTrustRemove(): Unit {
        let dir = coreTestTempDir("trust_rm")
        let path = dir + "/trusted-publishers"
        trustAdd(path, "alice")
        trustAdd(path, "bob")
        let isRemoved = match (trustRemove(path, "bob")) {
            case TrustResult.Removed => true
            case _ => false
        }
        @Assert(isRemoved, true)
        let isMissing = match (trustRemove(path, "bob")) {
            case TrustResult.NotTrusted => true
            case _ => false
        }
        @Assert(isMissing, true)
        let isEmpty = match (trustRemove(path, "")) {
            case TrustResult.EmptyEntry => true
            case _ => false
        }
        @Assert(isEmpty, true)
        let list = readTrustList(path)
        @Assert(list.size, 1)
        @Assert(list.contains("alice"), true)
        removeTreeForTest(dir)
    }

    @TestCase
    public func testIsTrusted(): Unit {
        var list = ArrayList<String>()
        list.add("github:alice")
        list.add("ABCDEF01")
        // publisher 命中
        @Assert(isTrusted(list, "github:alice", ""), true)
        // publisher 未命中但 pubkey 命中
        @Assert(isTrusted(list, "someone-else", "ABCDEF01"), true)
        // 都未命中
        @Assert(isTrusted(list, "someone-else", "FFFF"), false)
        // 空列表（开放模式前置：isTrusted 本身恒 false，由加载逻辑按 size>0 把关）
        let empty = ArrayList<String>()
        @Assert(isTrusted(empty, "x", "y"), false)
    }

    @TestCase
    public func testReadTrustListMissing(): Unit {
        @Assert(readTrustList(tmpPath("cjh_ut_no_such/trusted-publishers")).size, 0)
    }

    // 端到端：签名插件在开放/严格模式下的加载行为
    @TestCase
    public func testTrustEnforcementEndToEnd(): Unit {
        let base = coreTestTempDir("trust_e2e")
        coreMakeSignedPlugin(base, "signed-p", "github:alice")
        coreMakePlainPlugin(base, "plain-p")

        // 开放模式（空信任列表）：签名 + 无签名插件都加载
        let reg1 = ToolRegistry()
        let pm1 = PluginManager(base)
        pm1.loadAll(reg1, ArrayList<String>(), false, ArrayList<String>())
        @Assert(reg1.has("signed-p_tool"), true)
        @Assert(reg1.has("plain-p_tool"), true)

        // 严格模式：信任 alice → 签名插件加载，无签名插件拒绝
        var trusted = ArrayList<String>()
        trusted.add("github:alice")
        let reg2 = ToolRegistry()
        let pm2 = PluginManager(base)
        pm2.loadAll(reg2, ArrayList<String>(), false, trusted)
        @Assert(reg2.has("signed-p_tool"), true)
        @Assert(reg2.has("plain-p_tool"), false)

        // 严格模式：信任别人 → 签名插件也拒绝
        var untrusted = ArrayList<String>()
        untrusted.add("github:mallory")
        let reg3 = ToolRegistry()
        let pm3 = PluginManager(base)
        pm3.loadAll(reg3, ArrayList<String>(), false, untrusted)
        @Assert(reg3.has("signed-p_tool"), false)

        removeTreeForTest(base)
    }
}

// ---------------------------------------------------------------------------
// /ref 面板纯函数（TUI 斜杠命令解析 + 联网闸门，见 src/slash_command.cj）
// ---------------------------------------------------------------------------

@Test
public func testRefPanelSubDefaultsToStatus(): Unit {
    @Assert(refPanelSub(["/ref"]), "status")
    @Assert(refPanelSub(["/ref", ""]), "status")
    @Assert(refPanelSub(["/ref", "verify"]), "verify")
    @Assert(refPanelSub(["/ref", "search", "ArrayList"]), "search")
}

@Test
public func testRefPanelStripDropsYesGate(): Unit {
    let a = refPanelStrip(["/ref", "update", "--yes", "--dry-run"])
    @Assert(a.size, 3)
    @Assert(a[0], "ref")
    @Assert(a[1], "update")
    @Assert(a[2], "--dry-run")
    let b = refPanelStrip(["/ref"])
    @Assert(b.size, 1)
    @Assert(b[0], "ref")
}

@Test
public func testRefPanelNeedsConfirmOnlyForNetworkUpdate(): Unit {
    // 只有「未指定离线来源、也未经人确认」的 update 才拦一道
    @Assert(refPanelNeedsConfirm(["/ref", "update"]), true)
    @Assert(refPanelNeedsConfirm(["/ref", "update", "--branch", "b"]), true)
    @Assert(refPanelNeedsConfirm(["/ref", "update", "--yes"]), false)
    @Assert(refPanelNeedsConfirm(["/ref", "update", "--source", tmpPath("x")]), false)
    @Assert(refPanelNeedsConfirm(["/ref", "update", "--source", tmpPath("x"), "--dry-run"]), false)
    // 纯本地动作一律不拦
    @Assert(refPanelNeedsConfirm(["/ref", "status"]), false)
    @Assert(refPanelNeedsConfirm(["/ref", "search", "ArrayList"]), false)
    @Assert(refPanelNeedsConfirm(["/ref", "rebuild"]), false)
    @Assert(refPanelNeedsConfirm(["/ref", "verify"]), false)
}

@Test
public func testRefPanelOptionOfReadsValueOrDefault(): Unit {
    let a = ["/ref", "update", "--repo", "https://example.com/r", "--branch", "dev"]
    @Assert(refPanelOptionOf(a, "--repo", "d"), "https://example.com/r")
    @Assert(refPanelOptionOf(a, "--branch", "d"), "dev")
    @Assert(refPanelOptionOf(a, "--source", "fallback"), "fallback")
    // 选项在末尾但没有值时退回默认
    @Assert(refPanelOptionOf(["/ref", "update", "--repo"], "--repo", "dft"), "dft")
}

@Test
public func testRefPanelConfirmTextShowsPlanAndGate(): Unit {
    let t = refPanelConfirmText(["/ref", "update"], tmpPath("corpus"))
    @Assert(t.contains(tmpPath("corpus")), true)
    @Assert(t.contains("CangjieSkills"), true)
    @Assert(t.contains("cangjie-1.0.5"), true)
    @Assert(t.contains("--yes"), true)
    let t2 = refPanelConfirmText(["/ref", "update", "--repo", "https://x/y", "--branch", "b9"], "/d")
    @Assert(t2.contains("https://x/y"), true)
    @Assert(t2.contains("b9"), true)
}

@Test
public func testCliVersionTextMatchesLogoVersion(): Unit {
    // 防漂移：--version 输出与 cjterm 的 Logo.VERSION 同源。
    // 发版只改 cjpm.toml 而漏改 Logo.VERSION（或反之）时这两处会打架，
    // 与 WebVersionSyncTest 一样靠测试兜住。
    let text = cliVersionText()
    @Assert(text, "cjh " + Logo.VERSION)
    // Logo.VERSION 带 v 前缀（titlebar 展示用），--version 沿用同一形态
    @Assert(text.startsWith("cjh v"), true)
    @Assert(text.size > 6, true)
}

@Test
public func testCliVersionTextIsSingleLine(): Unit {
    // --version 必须是单行、无多余空白，脚本可直接解析比较
    let text = cliVersionText()
    @Assert(text.contains("\n"), false)
    @Assert(text.contains("  "), false)
    @Assert(text.endsWith(" "), false)
}

@Test
public func testCliHelpTextCoversDispatchFlags(): Unit {
    // 帮助文本要与 main() 的参数分派一一对应：新增入口漏写帮助会被这条挡住
    let help = cliHelpText()
    let flags = [
        "--version", "--help", "--resume", "--list", "--cli",
        "--mode", "--mock", "web", "ref", "trust", "untrust", "trust-list"
    ]
    for (f in flags) {
        @Assert(help.contains(f), true)
    }
}

@Test
public func testCliHelpTextMentionsConfigAndCredentialPaths(): Unit {
    // 凭据只写 auth.json 是项目硬约束，帮助里必须点明这两个路径
    let help = cliHelpText()
    @Assert(help.contains("~/.cjh/config.json"), true)
    @Assert(help.contains("~/.cjh/auth.json"), true)
    @Assert(help.contains("https://github.com/yangyongzhen/cjh"), true)
}

// ==================== 并行子代理 + 上下文隔离（方案 §5-§7） ====================

/**
 * 父代理脚本 provider（S2 后父与子不再共享实例）：
 * call 1 → 派 task 工具调用；call 2+ → 最终答复。
 * spawnTwice=true 时 call 2 再派一个 task（供"每子代理独立 provider"用例）。
 */
class SubagentScriptProvider <: LlmProvider {
    public var spawnTwice: Bool = false
    public var callCount: Int64 = 0

    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        callCount += 1
        if (callCount == 1 || (this.spawnTwice && callCount == 2)) {
            var calls = ArrayList<ToolCall>()
            var a = JsonObject()
            a.put("description", JsonString("调查任务"))
            a.put("prompt", JsonString("查一下"))
            a.put("subagent_type", JsonString("explore"))
            calls.add(ToolCall("t1", "task", a))
            return ModelResponse("派发子代理", calls)
        }
        return ModelResponse("parent done", ArrayList<ToolCall>())
    }
}

/**
 * 子代理脚本 provider（S2：由工厂每次派生新建实例，模拟真实接线）：
 * 首次调用捕获简报（最后一条 user 消息），按 childBehavior 行动：
 * 0=正常文本答复；1=调 read_file（配 capability 触发审批）；2=抛异常。
 */
class SubChildProvider <: LlmProvider {
    public var childBehavior: Int64 = 0
    public var callCount: Int64 = 0
    public var lastChildUser: String = ""
    public var aborted: Bool = false
    public var lastToolObserved: String = ""  // S6：子代理看到的最后一条 tool 结果（越界写拒绝断言）

    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        callCount += 1
        // S6：捕获子代理看到的最后一条 tool 结果（供"越界写被拒"断言）
        var i = messages.size - 1
        while (i >= 0) {
            if (messages[i].role == "tool") {
                this.lastToolObserved = messages[i].content
                break
            }
            i -= 1
        }
        var j = messages.size - 1
        while (j >= 0) {
            if (messages[j].role == "user") {
                this.lastChildUser = messages[j].content
                break
            }
            j -= 1
        }
        match (this.childBehavior) {
            case 1 =>
                var calls = ArrayList<ToolCall>()
                var a = JsonObject()
                a.put("path", JsonString(tmpPath("cjh_ut_sub/x.cj")))
                calls.add(ToolCall("s1", "read_file", a))
                return ModelResponse("读一下", calls)
            case 2 =>
                throw LlmException("子代理模拟异常")
            case 3 =>
                // S4 超时用例：每轮 300ms（> 测试超时上限 100ms）
                sleep(Duration.millisecond * 300)
                return ModelResponse("child done slow", ArrayList<ToolCall>())
            case 4 =>
                // S6 越界写用例：call1 写域外文件；call2（收到拒绝结果后）收场
                if (callCount == 1) {
                    var calls = ArrayList<ToolCall>()
                    var w = JsonObject()
                    w.put("path", JsonString(tmpPath("cjh_ut_scope/outside/x.cj")))
                    w.put("content", JsonString("boom"))
                    calls.add(ToolCall("w1", "write_file", w))
                    return ModelResponse("写一下", calls)
                }
                return ModelResponse("child saw denial", ArrayList<ToolCall>())
            case 5 =>
                // S7 转录用例：第 1 轮 read_file（制造触碰文件），第 2 轮起正常收场
                if (callCount == 1) {
                    var calls = ArrayList<ToolCall>()
                    var a = JsonObject()
                    a.put("path", JsonString(tmpPath("cjh_ut_sub/x.cj")))
                    calls.add(ToolCall("s5", "read_file", a))
                    return ModelResponse("读一下", calls)
                }
                return ModelResponse("child done", ArrayList<ToolCall>())
            case 6 =>
                // S3 复核 #8 超时归账用例：第 1 轮带"阶段性结论"文本 + read_file
                // （文本进 history），第 2 轮拖住 → 墙钟超时后父应拿到"已产出部分"
                if (callCount == 1) {
                    var calls = ArrayList<ToolCall>()
                    var a = JsonObject()
                    a.put("path", JsonString(tmpPath("cjh_ut_sub/x.cj")))
                    calls.add(ToolCall("s6", "read_file", a))
                    return ModelResponse("阶段性结论：已定位问题在 loop.cj", calls)
                }
                sleep(Duration.millisecond * 400)
                return ModelResponse("child done late", ArrayList<ToolCall>())
            case _ =>
                return ModelResponse("child done", ArrayList<ToolCall>())
        }
    }

    public override func abort(): Unit {
        this.aborted = true
    }
}

/** 子代理 provider 工厂（S2 测试用）：每次派生新建实例并记录，供实例隔离断言 */
class SubChildFactory {
    public var childBehavior: Int64 = 0
    public let created = ArrayList<SubChildProvider>()

    public func make(): LlmProvider {
        let p = SubChildProvider()
        p.childBehavior = this.childBehavior
        this.created.add(p)
        return p
    }
}

/**
 * 回合收尾清中断门的 provider（issue #17 回归）：
 * 模拟"全局中断门被外部在回合中途置位"——web 端对空闲会话 cancel、或同进程
 * 另一会话的 cancel，都会置位进程级 InterruptGate 而不经过本 Agent.interrupt()。
 */
class GateSetterProvider <: LlmProvider {
    public func chatStream(messages: ArrayList<ChatMessage>, tools: ArrayList<ToolSpec>,
        onDelta: (String) -> Unit, onReasoning: (String) -> Unit,
        onTokenEstimate: (Int64) -> Unit, isCancelled: () -> Bool): ModelResponse {
        InterruptGate.request()
        return ModelResponse("done", ArrayList<ToolCall>())
    }
}

@Test
public class SubagentIsolationTest {

    // 组装父 agent + 全量 registry（含 task / todo_write），TaskTool 已接线 spawnSubagent
    private func buildParent(provider: LlmProvider, cap: Capability):
        (Agent, ToolRegistry, AgentConfig) {
        return this.buildParent(provider, cap, SubChildFactory())
    }

    // S2 重载：子代理 provider 由工厂每次派生新建（模拟真实接线），created 供隔离断言
    private func buildParent(provider: LlmProvider, cap: Capability, factory: SubChildFactory):
        (Agent, ToolRegistry, AgentConfig) {
        let registry = ToolRegistry()
        registry.register(ReadTool())
        registry.register(GrepTool())
        registry.register(WriteTool())
        registry.register(BashTool())
        registry.register(TodoWriteTool(
            { _ => 1 }, { _ => () }, { _ => () }, { _, _ => () }, { => () }, { => "Tasks:" },
            { => ArrayList<TodoRef>() }))
        let config = AgentConfig("parent system", 5, cap, 0, 0, 6, 6000,
            tmpPath("cjh_ut_sub_spill"), "sess-sub")
        let agent = Agent(provider, registry, config)
        registry.register(TaskTool({ d, p, t, s =>
            spawnSubagent(factory.make(), registry, agent, config, d, p, t, s, 5, "")
        }))
        return (agent, registry, config)
    }

    private func lastToolResult(msgs: ArrayList<ChatMessage>, name: String): String {
        var found = ""
        for (m in msgs) {
            if (m.role == "tool" && m.name == name) {
                found = m.content
            }
        }
        return found
    }

    @TestCase
    public func testSubagentRegistryView(): Unit {
        // G2/G3/G4：explore 只读视图物理不可达写工具；worker 全量但剥离 task/todo_write
        let (_, registry, _) = this.buildParent(SubagentScriptProvider(), Capability())
        let explore = buildSubagentRegistry(registry, "explore")
        @Assert(explore.has("read_file"), true)
        @Assert(explore.has("grep"), true)
        @Assert(explore.has("write_file"), false)
        @Assert(explore.has("bash"), false)
        @Assert(explore.has("task"), false)
        @Assert(explore.has("todo_write"), false)
        let worker = buildSubagentRegistry(registry, "worker")
        @Assert(worker.has("read_file"), true)
        @Assert(worker.has("write_file"), true)
        @Assert(worker.has("bash"), true)
        @Assert(worker.has("task"), false)
        @Assert(worker.has("todo_write"), false)
    }

    @TestCase
    public func testSubagentConfigInheritsCapabilityAndIsolatesSpill(): Unit {
        // G1 capability 继承（子 ⊆ 父）+ G6 spill 落盘按 /sub-<type> 隔离
        let cap = Capability()
        cap.enabled = true
        cap.tools.add("read_file")
        let (_, _, config) = this.buildParent(SubagentScriptProvider(), cap)
        let sub = buildSubagentConfig(config, "explore", 8)
        @Assert(sub.capability.enabled == true, true)
        @Assert(sub.capability.tools.size == 1, true)
        @Assert(sub.capability.tools[0] == "read_file", true)
        // explore 可配轮次（默认 8），compaction 关闭
        @Assert(sub.maxIterations == 8, true)
        @Assert(sub.compactThreshold == 0, true)
        @Assert(sub.compactTokenThreshold == 0, true)
        @Assert(sub.sessionId == "sess-sub/sub-explore", true)
        @Assert(sub.spillDir == tmpPath("cjh_ut_sub_spill"), true)
        @Assert(sub.toolResultMaxChars == config.toolResultMaxChars, true)
    }

    // issue #17 回归：回合收尾必须清全局中断门。
    // 场景：门被外部在回合内置位（不经本 Agent.interrupt()），回合正常跑完——
    // 旧实现只在 beginRound() 清门，残留在下次 beginRound 前把每条 bash 判成中断。
    @TestCase
    public func testEndRoundClearsInterruptGate(): Unit {
        InterruptGate.clear()
        let (agent, _, _) = this.buildParent(GateSetterProvider(), Capability())
        try {
            let _ = agent.run("跑一个正常回合")
            @Assert(InterruptGate.requested(), false)
        } finally {
            InterruptGate.clear()
        }
    }

    @TestCase
    public func testSpawnSubagentOkStatusAndBrief(): Unit {
        let provider = SubagentScriptProvider()
        let factory = SubChildFactory()
        let (agent, _, _) = this.buildParent(provider, Capability(), factory)
        // 预置父历史（assistant toolCalls 与 tool 结果配对，否则 repairHistory 会剥孤儿
        // tool 消息）→ 简报摘要应携带该路径（D1 上下文块）
        var history = ArrayList<ChatMessage>()
        history.add(ChatMessage("user", "主任务"))
        let mainPath = tmpPath("cjh_ut_sub/main.cj")
        var hc = ArrayList<ToolCall>()
        var ha = JsonObject()
        ha.put("path", JsonString(mainPath))
        hc.add(ToolCall("h1", "read_file", ha))
        history.add(ChatMessage("assistant", "读主文件", hc))
        history.add(ChatMessage("tool", "已读取 ${mainPath} 的内容", "h1", "read_file"))
        agent.loadHistory(history)

        let summary = agent.run("派个子任务")
        @Assert(summary.reply.contains("parent done"), true)
        // 简报：子任务 prompt + 父会话上下文块（摘要里的涉及文件）
        @Assert(factory.created.size, 1)
        @Assert(factory.created[0].lastChildUser.contains("查一下"), true)
        @Assert(factory.created[0].lastChildUser.contains("--- 父会话上下文"), true)
        @Assert(factory.created[0].lastChildUser.contains(mainPath), true)
        // 树状结果：ok 状态 + 树形头尾（#8）
        let taskResult = this.lastToolResult(agent.getMessages(), "task")
        @Assert(taskResult.contains("├─ [explore] 调查任务 · ok · 迭代 1"), true)
        @Assert(taskResult.contains("└─ (task 结束)"), true)
        // S5(c) 事后纠偏：1 轮完成 + 结论 10 字符（<200）→ 尾部挂 [路由提示]
        @Assert(taskResult.contains("[路由提示]"), true)
        @Assert(taskResult.contains("请直接处理"), true)
    }

    @TestCase
    public func testTaskToolFailureStatusIsError(): Unit {
        // 失败矩阵 failed/timeout/budget_exceeded → isError=true，父代理下一轮能区分
        let tool = TaskTool({ d, p, t, s =>
            TaskSpawnResult("子代理执行失败（run_failed）：HTTP 500", 0, 0, 0, "failed")
        })
        var a = JsonObject()
        a.put("description", JsonString("失败任务"))
        a.put("prompt", JsonString("做点什么"))
        a.put("subagent_type", JsonString("explore"))
        let r = tool.execute(a)
        @Assert(r.isError, true)
        @Assert(r.content.contains("· failed"), true)
        @Assert(r.content.contains("HTTP 500"), true)
    }

    @TestCase
    public func testTaskToolRoutingOff(): Unit {
        // S5(d)：/parallel off → task 派发物理关闭（execute 直接拒绝，不进 spawnFn）
        let old = SubagentRouting.current()
        SubagentRouting.set("off")
        // 仓颉 lambda 不能捕获可变局部变量：ArrayList 包装哨兵
        let spawned = ArrayList<Bool>()
        spawned.add(false)
        let tool = TaskTool({ _, _, _, _ =>
            spawned[0] = true
            TaskSpawnResult("不应到达", 0, 0, 0, "ok")
        })
        var a = JsonObject()
        a.put("description", JsonString("x"))
        a.put("prompt", JsonString("y"))
        a.put("subagent_type", JsonString("explore"))
        let r = tool.execute(a)
        SubagentRouting.set(old)  // 恢复（静态状态，别的用例还要用）
        @Assert(r.isError, false)
        @Assert(r.content.contains("并行子代理已关闭"), true)
        @Assert(spawned[0], false)
    }

    @TestCase
    public func testSpawnSubagentFailedStatus(): Unit {
        // 子代理 LLM 调用抛异常 → 结构化 failed 回传，父回合不受影响继续完成
        let provider = SubagentScriptProvider()
        let factory = SubChildFactory()
        factory.childBehavior = 2
        let (agent, _, _) = this.buildParent(provider, Capability(), factory)
        let summary = agent.run("派失败子任务")
        @Assert(summary.reply.contains("parent done"), true)
        let taskResult = this.lastToolResult(agent.getMessages(), "task")
        @Assert(taskResult.contains("· failed"), true)
        @Assert(taskResult.contains("子代理执行失败"), true)
        @Assert(taskResult.contains("子代理模拟异常"), true)
        // 失败派发不能挂"外包不划算"路由提示：短文本是故障态，不是低效完成
        @Assert(taskResult.contains("[路由提示]"), false)
        @Assert(taskResult.contains("└─ (task 结束)"), true)
    }

    @TestCase
    public func testSpawnSubagentApprovalPropagation(): Unit {
        // G5：子代理审批经父通道，reason 带 [task:label] 前缀（TUI/WS 展示 reason，协议零变更）
        let cap = Capability()
        cap.enabled = true
        cap.tools.add("task")
        cap.tools.add("read_file")
        cap.approval.add("read_file")
        let provider = SubagentScriptProvider()
        let factory = SubChildFactory()
        factory.childBehavior = 1
        let (agent, _, _) = this.buildParent(provider, cap, factory)
        let seen = ArrayList<String>()
        agent.onApproval = { _, _, reason =>
            seen.add(reason)
            false
        }
        let summary = agent.run("派审批子任务")
        @Assert(summary.reply.contains("parent done"), true)
        @Assert(seen.size > 0, true)
        @Assert(seen[0].contains("[task:调查任务]"), true)
        @Assert(seen[0].contains("read_file"), true)
    }

    @TestCase
    public func testSpawnSubagentProvidersNotShared(): Unit {
        // S2（评审 P0-2）：每次派生新建 provider 实例——OpenAiProvider.currentTransport
        // 是单槽，共享实例时并发子代理的 abort() 会关到别人的连接
        let provider = SubagentScriptProvider()
        provider.spawnTwice = true
        let factory = SubChildFactory()
        let (agent, _, _) = this.buildParent(provider, Capability(), factory)
        let summary = agent.run("连派两个子任务")
        @Assert(summary.reply.contains("parent done"), true)
        // 两次派生 → 工厂创建 2 个实例（互不共享），父 provider 不被子代理调用
        @Assert(factory.created.size, 2)
        @Assert(factory.created[0].callCount, 1)
        @Assert(factory.created[1].callCount, 1)
        @Assert(provider.callCount, 3)  // 父：task → task → final
    }

    @TestCase
    public func testSpawnSubagentBudgetExceeded(): Unit {
        // S4：本回合派生上限触顶 → 后续派生结构化 budget_exceeded（子代理不运行）
        let provider = SubagentScriptProvider()
        provider.spawnTwice = true
        let factory = SubChildFactory()
        let (agent, _, _) = this.buildParent(provider, Capability(), factory)
        agent.subagentScheduler = Some(SubagentScheduler(4, 1, 0, 0))  // 每回合只许派 1 个
        let summary = agent.run("连派两个子任务")
        @Assert(summary.reply.contains("parent done"), true)
        let taskResult = this.lastToolResult(agent.getMessages(), "task")
        @Assert(taskResult.contains("· budget_exceeded"), true)
        @Assert(taskResult.contains("请直接处理本任务"), true)
        // factory.make() 是 spawnSubagent 的实参（求值先于闸门），实例会建但子代理不运行：
        @Assert(factory.created.size, 2)
        @Assert(factory.created[1].callCount, 0)  // 第二个派生被闸门拦下，LLM 一次未调
    }

    @TestCase
    public func testSpawnSubagentTimeout(): Unit {
        // S4：墙钟超时 → 结构化 timeout（子代理 300ms/轮 > 100ms 上限）
        let provider = SubagentScriptProvider()
        let factory = SubChildFactory()
        factory.childBehavior = 3
        let (agent, _, _) = this.buildParent(provider, Capability(), factory)
        agent.subagentScheduler = Some(SubagentScheduler(4, 0, 0, 100))
        let summary = agent.run("派慢子任务")
        @Assert(summary.reply.contains("parent done"), true)
        let taskResult = this.lastToolResult(agent.getMessages(), "task")
        @Assert(taskResult.contains("· timeout"), true)
        @Assert(taskResult.contains("已中断并回收引用"), true)
    }

    @TestCase
    public func testSpawnSubagentTimeoutCarriesPartialOutput(): Unit {
        // S3 复核 #8：方案C §6 要求超时回父文本带上"已产出部分：<最后文本>"——
        // 此前只回一句"已超时"，子代理已经做出来的半截结论被丢弃（白烧 token），
        // 且超时路径轮次不归账（面板恒 0）
        let provider = SubagentScriptProvider()
        let factory = SubChildFactory()
        factory.childBehavior = 6  // 第 1 轮：文本+read_file（文本进 history）；第 2 轮拖住
        let (agent, _, _) = this.buildParent(provider, Capability(), factory)
        agent.subagentScheduler = Some(SubagentScheduler(4, 0, 0, 150))
        let summary = agent.run("派一个会超时的子任务")
        @Assert(summary.reply.contains("parent done"), true)
        let taskResult = this.lastToolResult(agent.getMessages(), "task")
        @Assert(taskResult.contains("· timeout"), true)
        @Assert(taskResult.contains("已产出部分"), true)
        @Assert(taskResult.contains("阶段性结论"), true)
    }

    @TestCase
    public func testSpawnSubagentWriteScopeDenied(): Unit {
        // S6：task scope 限定写域 → 域外写被拒（AND 收窄，只收窄绝不放宽；
        // 红线核对：Capability 默认宽松语义未动——本用例未配置 capability）
        let provider = SubagentScriptProvider()
        let factory = SubChildFactory()
        factory.childBehavior = 4
        let (agent, _, config) = this.buildParent(provider, Capability(), factory)
        // 父 config 不设 writeScope（父不受限）；scope 仅经 task 参数传给子代理
        @Assert(config.writeScope.size, 0)
        var a = JsonObject()
        a.put("description", JsonString("越界写"))
        a.put("prompt", JsonString("写文件"))
        a.put("subagent_type", JsonString("worker"))
        a.put("scope", JsonString(tmpPath("cjh_ut_scope/allowed/*")))
        let tool = TaskTool({ d, p, t, s =>
            spawnSubagent(factory.make(), ToolRegistry(), agent, config, d, p, t, s, 5, "")
        })
        let r = tool.execute(a)
        @Assert(r.isError, false)
        // 子代理第二轮应观察到 write_file 被写域拒绝
        @Assert(factory.created[0].lastToolObserved.contains("超出本子代理写域"), true)
        @Assert(factory.created[0].lastToolObserved.contains(tmpPath("cjh_ut_scope/outside/x.cj")), true)
    }

    @TestCase
    public func testSpawnSubagentTranscriptAndFilesTouched(): Unit {
        // S7：转录落盘（spillDir/<sid>/sub-<type>/transcript-<agentId>.md，
        // 含子代理完整过程）+ 触碰文件导出（子代理 read_file → filesTouched）
        let spillDir = tmpPath("cjh_ut_s7_transcript")
        try { removeIfExists(spillDir, recursive: true) } catch (e: Exception) { () }
        let provider = SubagentScriptProvider()
        let factory = SubChildFactory()
        factory.childBehavior = 5  // 第 1 轮 read_file（触碰文件），第 2 轮收场
        let (agent, _, _) = this.buildParent(provider, Capability(), factory)
        // buildParent 的 spillDir = /tmp/cjh_ut_sub_spill（sess-sub）；清理后断言
        try { removeIfExists(tmpPath("cjh_ut_sub_spill"), recursive: true) } catch (e: Exception) { () }
        // 子代理要读的目标文件必须存在——否则它 5 轮耗尽在重试读上，产不出最终结论
        // （Directory.create 不幂等：已存在目录会抛 FSException，先清再建）
        try { removeIfExists(tmpPath("cjh_ut_sub"), recursive: true) } catch (e: Exception) { () }
        Directory.create(tmpPath("cjh_ut_sub"), recursive: true)
        File.writeTo(tmpPath("cjh_ut_sub/x.cj"), "hello sub".toArray())
        let summary = agent.run("派转录子任务")
        @Assert(summary.reply.contains("parent done"), true)
        let taskResult = this.lastToolResult(agent.getMessages(), "task")
        // 转录路径在树尾，文件真实存在且含子代理过程
        // （期望值用 tmpPath 拼并归一成 `/`：转录路径的输出统一正斜杠）
        let spillExpect = tmpPath("cjh_ut_sub_spill").replace("\\", "/")
        @Assert(taskResult.contains("转录: " + spillExpect + "/sess-sub/sub-explore/transcript-"), true)
        @Assert(taskResult.contains("触碰文件: " + tmpPath("cjh_ut_sub/x.cj")), true)
        let line = taskResult.split("\n", -1)
        var transcriptPath = ""
        for (l in line) {
            if (l.contains("转录: ")) {
                transcriptPath = l.replace("转录: ", "")
            }
        }
        @Assert(transcriptPath.size > 0, true)
        @Assert(exists(transcriptPath), true)
        let content = String.fromUtf8(File.readFrom(transcriptPath))
        @Assert(content.contains("## user"), true)
        @Assert(content.contains("child done"), true)
        try { removeIfExists(tmpPath("cjh_ut_sub_spill"), recursive: true) } catch (e: Exception) { () }
    }
}

/**
 * 后台任务存活提示文案（B-2）：回合总结条的追加后缀
 *
 * 0 个必须返回空串——否则总结条会平白多出 "· 0 个后台任务仍在跑" 的噪声，
 * 而这条总结条每回合都渲染，噪声会一直跟着。
 */
@Test
public class BgSurvivalSuffixTest {

    @TestCase
    public func testZeroReturnsEmpty(): Unit {
        @Assert(bgSurvivalSuffix(0), "")
    }

    @TestCase
    public func testNegativeReturnsEmpty(): Unit {
        @Assert(bgSurvivalSuffix(-1), "")
    }

    @TestCase
    public func testPositiveCarriesCount(): Unit {
        @Assert(bgSurvivalSuffix(1).contains("1 个后台任务仍在跑"), true)
        @Assert(bgSurvivalSuffix(8).contains("8 个后台任务仍在跑"), true)
        // 分隔符与总结条其它字段一致（" · "）
        @Assert(bgSurvivalSuffix(3).startsWith(" · "), true)
    }
}

/**
 * 后台任务在会话流里的标题（面板退役后）：工具名、三件套判定、三级回退
 *
 * 面板退役后，用户对后台任务的唯一感知就是这两行文本——标题取错或取空，
 * 等于"看不出这次调用在干嘛"，所以每级回退都单独断言。
 */
@Test
public class BgStreamTitleTest {

    @TestCase
    public func testDisplayToolName(): Unit {
        @Assert(displayToolName("bash_start"), "BashStart")
        @Assert(displayToolName("bash_poll"), "BashPoll")
        @Assert(displayToolName("bash_kill"), "BashKill")
        // 其余工具维持原名：工具名本身可读，改名只会让人对不上文档与日志
        @Assert(displayToolName("read_file"), "read_file")
        @Assert(displayToolName("bash"), "bash")
    }

    @TestCase
    public func testIsBgTool(): Unit {
        @Assert(isBgTool("bash_start"), true)
        @Assert(isBgTool("bash_poll"), true)
        @Assert(isBgTool("bash_kill"), true)
        // 前台 bash 与普通工具仍走单行卡片，不进两行式
        @Assert(isBgTool("bash"), false)
        @Assert(isBgTool("read_file"), false)
    }

    @TestCase
    public func testTitlePrefersIntent(): Unit {
        var args = JsonObject()
        args.put("command", JsonString("ls -la"))
        args.put("label", JsonString("列目录"))
        args.put("intent", JsonString("看看仓库根有什么"))
        // intent 优先于 label 与命令：它是模型对"目的"的自述
        @Assert(bgToolTitle("bash_start", args), "看看仓库根有什么")
    }

    @TestCase
    public func testTitleFallsBackToLabelThenCommand(): Unit {
        var withLabel = JsonObject()
        withLabel.put("command", JsonString("cjpm build"))
        withLabel.put("label", JsonString("全量构建"))
        @Assert(bgToolTitle("bash_start", withLabel), "全量构建")
        // 无 label 无 intent：取命令首条非空行（多行命令不能整段塞进标题）
        var cmdOnly = JsonObject()
        cmdOnly.put("command", JsonString("\n   cjpm build 2>&1\ncd /tmp"))
        @Assert(bgToolTitle("bash_start", cmdOnly), "cjpm build 2>&1")
        // 三样都没有：兜底模板，标题不能空
        @Assert(bgToolTitle("bash_start", JsonObject()), "后台执行命令")
    }

    @TestCase
    public func testTitlePollKillTemplates(): Unit {
        var poll = JsonObject()
        poll.put("task_id", JsonString("bg-3"))
        @Assert(bgToolTitle("bash_poll", poll), "取 bg-3 的新增输出")
        var kill = JsonObject()
        kill.put("task_id", JsonString("bg-3"))
        @Assert(bgToolTitle("bash_kill", kill), "结束 bg-3")
        // 漏 task_id：退到无 id 模板，不能渲染成"取  的新增输出"
        @Assert(bgToolTitle("bash_poll", JsonObject()), "取后台任务输出")
        @Assert(bgToolTitle("bash_kill", JsonObject()), "结束后台任务")
    }

    @TestCase
    public func testTitleTruncatesLongIntent(): Unit {
        var sb = StringBuilder()
        for (i in 0..200) {
            sb.append("等")
        }
        var args = JsonObject()
        args.put("intent", JsonString(sb.toString()))
        let title = bgToolTitle("bash_start", args)
        // 120 字节上限 + 省略号（中文 3 字节 → 40 字）
        @Assert(title.size <= 125, true)
        @Assert(title.endsWith("…"), true)
    }
}

/**
 * 终态补记：没人 poll 的任务跑完了，也要在会话流里留痕
 *
 * 回归背景：面板退役后，任务跑完如果没人 bash_poll，流里就一个字都没有——
 * 用户只看到 bash_start 那一行，永远不知道它结束了没有。
 */
@Test
public class BgStreamNoticeTest {

    @TestCase
    public func testSucceededNotice(): Unit {
        let ev = BgTaskEventInfo("bg-2", "shell", "全量测试", BgSucceeded, 0, 42000, 1024)
        @Assert(bgStreamNotice(ev), "✔ 全量测试 完成 · 42s")
    }

    @TestCase
    public func testFailedNoticeCarriesExitCode(): Unit {
        // 失败最要紧的是 exit code：没有它只看得到"失败了"，查不出原因
        let ev = BgTaskEventInfo("bg-2", "shell", "npm test", BgFailed, 2, 8000, 0)
        @Assert(bgStreamNotice(ev), "✘ npm test 失败（exit 2） · 8s")
    }

    @TestCase
    public func testTimeoutAndKilledNotices(): Unit {
        let t = BgTaskEventInfo("bg-9", "shell", "sleep", BgTimedOut, 0, 120000, 0)
        @Assert(bgStreamNotice(t), "⏱ sleep 超时 · 2m")
        // 被取消不报耗时：那不是任务自己跑完的时长，报出来只会误导
        let k = BgTaskEventInfo("bg-9", "shell", "sleep", BgKilled, 0, 5000, 0)
        @Assert(bgStreamNotice(k), "⊘ sleep 已取消")
    }

    @TestCase
    public func testRunningProducesNoNotice(): Unit {
        // 启动不补记：bash_start 的工具行已经写了「● 标题 + └ BashStart(...)」
        let ev = BgTaskEventInfo("bg-2", "shell", "x", BgRunning, 0, 0, 0)
        @Assert(bgStreamNotice(ev), "")
    }

    @TestCase
    public func testEmptyLabelFallsBackToTaskId(): Unit {
        let ev = BgTaskEventInfo("bg-7", "shell", "   ", BgSucceeded, 0, 1000, 0)
        @Assert(bgStreamNotice(ev), "✔ bg-7 完成 · 1s")
    }

    @TestCase
    public func testDurationFormatting(): Unit {
        @Assert(fmtBgDuration(0), "0s")
        @Assert(fmtBgDuration(-5), "0s")
        @Assert(fmtBgDuration(42000), "42s")
        // 补零：1m02s 不会被读成 1m2s 的歧义
        @Assert(fmtBgDuration(62000), "1m02s")
        @Assert(fmtBgDuration(60000), "1m")
        @Assert(fmtBgDuration(3720000), "1h02m")
        @Assert(fmtBgDuration(3600000), "1h")
    }
}

func coreRepeatText(ch: String, n: Int64): String {
    var sb = StringBuilder()
    for (_ in 0..n) {
        sb.append(ch)
    }
    return sb.toString()
}

/**
 * system prompt 组装：环境块 + 项目上下文上限。
 */
@Test
public class CorePromptAssemblyTest {
    @TestCase
    public func testEnvironmentBlockInjected(): Unit {
        let skillsDir = coreTestTempDir("prompt_env_skills")
        let memDir = coreTestTempDir("prompt_env_mem")
        let s = buildSystemPrompt("BASE", skillsDir, ArrayList<String>(), memDir, 6000, 6000, 4000)
        @Assert(s.startsWith("BASE"), true)
        // 环境块置底：稳定前缀（基础规则/项目上下文）尽量长，缓存才有命中
        @Assert(s.contains("## Current environment"), true)
        @Assert(s.indexOf("## Current environment").getOrThrow() > s.indexOf("## Tool result truncation").getOrThrow(), true)
        @Assert(s.contains("- Working directory: ${getWorkingDirectory()}"), true)
        @Assert(s.contains("- Platform: "), true)
        @Assert(s.contains("- Shell: "), true)
        // 日期只到天：同一项目跨会话前缀不变
        @Assert(s.contains("- Date: ${promptDateOf(DateTime.now().toString())}"), true)
        removeTreeForTest(skillsDir)
        removeTreeForTest(memDir)
    }

    @TestCase
    public func testPromptDateIsStableToDay(): Unit {
        @Assert(promptDateOf("2026-11-23T13:22:45.123Z"), "2026-11-23")
        @Assert(promptDateOf("2026-11-23"), "2026-11-23")
        @Assert(promptDateOf("short"), "short")
    }

    @TestCase
    public func testAgentsInstructionsAreCapped(): Unit {
        let path = findProjectInstructionsPath()
        if (path.size == 0) {
            return
        }
        let raw = File.readFrom(path)
        if (raw.size <= 6000) {
            return
        }
        let skillsDir = coreTestTempDir("prompt_agents_skills")
        let memDir = coreTestTempDir("prompt_agents_mem")
        let s = buildSystemPrompt("BASE", skillsDir, ArrayList<String>(), memDir, 6000, 6000, 4000)
        @Assert(s.contains("## Project instructions (AGENTS.md)"), true)
        @Assert(s.contains("Source: ${path}"), true)
        @Assert(s.contains("exceeds ${6000} bytes"), true)
        removeTreeForTest(skillsDir)
        removeTreeForTest(memDir)
    }

    @TestCase
    public func testSkillsAndMemoryAreCapped(): Unit {
        let skillsDir = coreTestTempDir("prompt_cap_skills")
        let memDir = coreTestTempDir("prompt_cap_mem")
        // 渐进披露后技能正文不再进 prompt；预算约束的是索引行本身
        let bigDesc = coreRepeatText("d", 300)
        coreWriteTextFile(skillsDir + "/big.md",
            "---\nname: big-skill\ndescription: ${bigDesc}\n---\nBIG-SKILL-BODY")
        coreWriteTextFile(skillsDir + "/small.md",
            "---\nname: small-skill\ndescription: small\n---\nSMALL-SKILL-BODY")
        coreWriteTextFile(memDir + "/" + currentProjectName() + ".md", coreRepeatText("m", 5000))
        let s = buildSystemPrompt("BASE", skillsDir, ArrayList<String>(), memDir, 6000, 120, 4000)
        // 超预算索引行整条跳过；小技能索引仍列出，正文一律不注入
        @Assert(s.contains("- **big-skill**"), false)
        @Assert(s.contains("- **small-skill**: small"), true)
        @Assert(s.contains("BIG-SKILL-BODY"), false)
        @Assert(s.contains("SMALL-SKILL-BODY"), false)
        @Assert(s.contains("## Available skills (progressive disclosure)"), true)
        @Assert(s.contains("call `skill_load`"), true)
        // 项目记忆仍走小节压缩，保留截断提示
        @Assert(s.contains("## Project memory (previous session, stale context)"), true)
        @Assert(s.contains("exceeds ${4000} bytes"), true)
        removeTreeForTest(skillsDir)
        removeTreeForTest(memDir)
    }

    @TestCase
    public func testClipKeepsSourceHint(): Unit {
        let clipped = clipPromptSection(coreRepeatText("x", 10000), 100, "/tmp/AGENTS.md")
        @Assert(clipped.contains("[truncated by cjh:"), true)
        @Assert(clipped.contains("/tmp/AGENTS.md"), true)
        @Assert(clipped.size < 10000, true)
    }

    @TestCase
    public func testAgentsCompactionKeepsPrioritySection(): Unit {
        var raw = "# 项目背景\n" + coreRepeatText("背景说明", 1200) + "\n"
        raw += "## 普通附录\n" + coreRepeatText("附录内容", 1200) + "\n"
        raw += "## 强制安全门禁\nMUST NOT 跳过测试。\n" + coreRepeatText("安全规则", 400) + "\n"
        let out = compactProjectInstructions(raw, 6000, "/tmp/AGENTS.md")
        @Assert(out.size < raw.size, true)
        // 后半段的高优先级小节必须留下，低优先级附录被丢弃
        @Assert(out.contains("## 强制安全门禁"), true)
        @Assert(out.contains("MUST NOT 跳过测试"), true)
        @Assert(out.contains("omitted"), true)
        @Assert(out.contains("read the source file"), true)
        // 不把多字节字符切坏（输出可正常还原为 String）
        @Assert(out.size > 0, true)
    }

    @TestCase
    public func testSmallAgentsFileUntouched(): Unit {
        let raw = "# 规则\nMUST pass.\n"
        @Assert(compactProjectInstructions(raw, 6000, "/tmp/AGENTS.md"), raw)
    }
}

/**
 * 版本单一来源：VERSION（无 v）↔ cjpm.toml ↔ Logo.VERSION。
 */
@Test
public class CoreVersionSourceTest {
    @TestCase
    public func testVersionFilesStayInSync(): Unit {
        let ver = String.fromUtf8(File.readFrom("VERSION")).trimAscii()
        @Assert(ver.size > 0, true)
        @Assert(Logo.VERSION, "v${ver}")
        let toml = String.fromUtf8(File.readFrom("cjpm.toml"))
        @Assert(toml.contains("version = \"${ver}\""), true)
    }
}

/**
 * 斜杠命令输入归一化（中文输入法全角斜杠 / 行首空白）。
 */
@Test
public class SlashCommandNormalizeTest {
    @TestCase
    public func testFullWidthSlashBecomesAscii(): Unit {
        @Assert(normalizeSlashCommand("／theme"), "/theme")
        @Assert(normalizeSlashCommand("／"), "/")
    }

    @TestCase
    public func testLeadingWhitespaceStripped(): Unit {
        @Assert(normalizeSlashCommand(" /theme"), "/theme")
        @Assert(normalizeSlashCommand("\t／new"), "/new")
        @Assert(normalizeSlashCommand("　/theme"), "/theme")  // 全角空格
        @Assert(normalizeSlashCommand("\u{00A0}/theme"), "/theme")  // NBSP
    }

    @TestCase
    public func testNormalMessageUnaffected(): Unit {
        @Assert(normalizeSlashCommand("hello"), "hello")
        @Assert(normalizeSlashCommand("  hello"), "hello")
        @Assert(normalizeSlashCommand("/theme "), "/theme ")
        @Assert(normalizeSlashCommand("   "), "")
    }
}

/**
 * --mode json 输出契约：成功/失败都必须是可解析、可判定的结构化结果。
 * stdout 纯净性（提示走 stderr）由 CLI 端到端用例覆盖。
 */
@Test
public class JsonResultContractTest {
    @TestCase
    public func testSuccessCarriesUsageAndExitZero(): Unit {
        var s = RunSummary()
        s.reply = "done"
        s.rounds = 3
        s.toolCalls = 2
        s.durationMs = 1234
        s.modelMs = 900
        s.toolMs = 200
        s.promptTokens = 1000
        s.completionTokens = 50
        s.cachedTokens = 800
        var calls = ArrayList<JsonToolCall>()
        var call = JsonToolCall("bash", "{\"command\":\"true\"}")
        call.result = "exit code: 0"
        call.durationMs = 42
        call.isError = false
        call.bytes = 11
        call.done = true
        calls.add(call)
        let out = jsonResultOf(s, "s1", calls)
        let parsed = JsonValue.fromStr(out.toJsonString())
        let obj = parsed.asObject()
        @Assert(obj.get("error").getOrThrow().asString().getValue(), "")
        @Assert(obj.get("error_code").getOrThrow().asString().getValue(), "")
        @Assert(obj.get("retryable").getOrThrow().asBool().getValue(), false)
        @Assert(obj.get("tool_calls").getOrThrow().asArray().size(), 1)
        let tc = obj.get("tool_calls").getOrThrow().asArray()[0].asObject()
        @Assert(tc.get("duration_ms").getOrThrow().asInt().getValue(), 42)
        @Assert(tc.get("is_error").getOrThrow().asBool().getValue(), false)
        @Assert(tc.get("bytes").getOrThrow().asInt().getValue(), 11)
        let usage = obj.get("usage").getOrThrow().asObject()
        @Assert(usage.get("prompt_tokens").getOrThrow().asInt().getValue(), 1000)
        @Assert(usage.get("cached_tokens").getOrThrow().asInt().getValue(), 800)
        @Assert(usage.get("rounds").getOrThrow().asInt().getValue(), 3)
        @Assert(usage.get("model_ms").getOrThrow().asInt().getValue(), 900)
        @Assert(usage.get("tool_ms").getOrThrow().asInt().getValue(), 200)
        @Assert(jsonExitCodeOf(s), 0)
    }

    @TestCase
    public func testFailureCarriesCodeAndExitOne(): Unit {
        var s = RunSummary()
        s.reply = "[LLM 调用异常: HTTP 500]"
        s.errorCode = "run_failed"
        s.errorMessage = "HTTP 500"
        s.errorRetryable = true
        let out = jsonResultOf(s, "s2", ArrayList<JsonToolCall>())
        let obj = JsonValue.fromStr(out.toJsonString()).asObject()
        @Assert(obj.get("error_code").getOrThrow().asString().getValue(), "run_failed")
        @Assert(obj.get("error").getOrThrow().asString().getValue(), "HTTP 500")
        @Assert(obj.get("retryable").getOrThrow().asBool().getValue(), true)
        @Assert(obj.get("tool_calls").getOrThrow().asArray().size(), 0)
        @Assert(jsonExitCodeOf(s), 1)
    }

    @TestCase
    public func testEmptyPromptIsStructuredFailure(): Unit {
        var s = RunSummary()
        s.errorCode = "empty_prompt"
        s.errorMessage = "empty prompt"
        let out = jsonResultOf(s, "s3", ArrayList<JsonToolCall>())
        let obj = JsonValue.fromStr(out.toJsonString()).asObject()
        @Assert(obj.get("error_code").getOrThrow().asString().getValue(), "empty_prompt")
        @Assert(jsonExitCodeOf(s), 1)
    }
}

/**
 * --mode json 长任务心跳：stdout 之外的进度行必须可读、带秒数。
 * 真实故障：无头模式下 agent 跑了 17 分钟，stderr 只有启动横幅，
 * 调用方无从判断是卡死还是在思考/跑工具。
 */
@Test
public class JsonHeartbeatTest {
    @TestCase
    public func testHeartbeatCarriesElapsedSeconds(): Unit {
        let line = jsonHeartbeatLine(0)
        @Assert(line.contains("json mode"), true)
        @Assert(line.contains("0s"), true)
        @Assert(line.contains("stderr"), true)
    }

    @TestCase
    public func testHeartbeatUpdatesElapsed(): Unit {
        @Assert(jsonHeartbeatLine(65).contains("65s"), true)
        @Assert(jsonHeartbeatLine(65).contains("0s"), false)
    }

    @TestCase
    public func testToolDoneCarriesElapsedAndBytes(): Unit {
        let line = jsonToolDoneLine("bash", 2300, 1536, false)
        @Assert(line.contains("tool done: bash"), true)
        @Assert(line.contains("2.3s"), true)
        @Assert(line.contains("1.5KB"), true)
        @Assert(line.contains("(error)"), false)
        // 亚秒与纯字节边界：不能让长任务心跳只显示 0s/0KB
        @Assert(jsonToolDoneLine("read_file", 7, 12, true).contains("7ms"), true)
        @Assert(jsonToolDoneLine("read_file", 7, 12, true).contains("12B"), true)
        @Assert(jsonToolDoneLine("read_file", 7, 12, true).contains("(error)"), true)
        @Assert(fmtBytesShort(1024 * 1024 + 512 * 1024).contains("1.5MB"), true)
    }
}

/**
 * 恢复会话时的工作区偏差提示：只提示，不自动 chdir。
 * 自动切换会让相对路径与权限边界静默漂移（实测恢复后 write_file 落到错误项目）。
 */
@Test
public class ResumeCwdWarningTest {
    @TestCase
    public func testDifferentCwdWarnsWithBothPaths(): Unit {
        let w = resumeCwdWarning("/proj/a", "/proj/b")
        @Assert(w.contains("/proj/a"), true)
        @Assert(w.contains("/proj/b"), true)
        @Assert(w.contains("--resume"), true)
    }

    @TestCase
    public func testSameOrMissingCwdIsSilent(): Unit {
        @Assert(resumeCwdWarning("/proj/a", "/proj/a"), "")
        @Assert(resumeCwdWarning("", "/proj/b"), "")
        @Assert(resumeCwdWarning("/proj/a", ""), "")
    }
}

/** capability 宽松提示只显示一次；marker 存在后不再打扰。 */
@Test
public class CapabilityNoticeOnceTest {
    @TestCase
    public func testNoticeShownOnlyOncePerConfigDir(): Unit {
        let dir = coreTestTempDir("cap_notice")
        try {
            @Assert(shouldShowCapabilityNotice(dir), true)
            markCapabilityNoticeShown(dir)
            @Assert(shouldShowCapabilityNotice(dir), false)
        } finally {
            removeTreeForTest(dir)
        }
    }
}

/**
 * explore 子代理模型路由：只读调查可配独立模型/端点/密钥；
 * 未配置任何 explore_* 时返回 None（复用主 provider，不偷偷换模型）。
 */
@Test
public class ExploreProviderRouteTest {
    @TestCase
    public func testUnconfiguredFallsBackToMain(): Unit {
        let dir = coreTestTempDir("explore_route_none")
        try {
            File.writeTo("${dir}/settings.json",
                "{\"model\": \"main\", \"base_url\": \"https://main/v1\", \"api_key\": \"k1\"}".toArray())
            let cfg = CjhConfig(dir)
            match (exploreProviderConfig(cfg)) {
                case None => ()
                case Some(_) => @Assert("unconfigured", "routed")
            }
        } finally {
            removeTreeForTest(dir)
        }
    }

    @TestCase
    public func testExploreModelReusesMainEndpointAndKey(): Unit {
        let dir = coreTestTempDir("explore_route_model")
        try {
            File.writeTo("${dir}/settings.json",
                ("{\"model\": \"main\", \"base_url\": \"https://main/v1\", \"api_key\": \"k1\", " +
                "\"explore_model\": \"fast\"}").toArray())
            let cfg = CjhConfig(dir)
            // settings.json 的 api_key 不入配置（凭据只在 auth.json），显式给主 key 验证复用。
            cfg.apiKey = "k1"
            match (exploreProviderConfig(cfg)) {
                case Some((model, base, key)) =>
                    @Assert(model, "fast")
                    @Assert(base, "https://main/v1")
                    @Assert(key, "k1")
                case None => @Assert("Some", "None")
            }
        } finally {
            removeTreeForTest(dir)
        }
    }

    @TestCase
    public func testExploreEndpointAndKeyOverride(): Unit {
        let dir = coreTestTempDir("explore_route_all")
        try {
            File.writeTo("${dir}/settings.json",
                ("{\"model\": \"main\", \"base_url\": \"https://main/v1\", \"api_key\": \"k1\", " +
                "\"explore_model\": \"fast\", \"explore_base_url\": \"https://fast/v1\", " +
                "\"explore_api_key\": \"k2\"}").toArray())
            let cfg = CjhConfig(dir)
            match (exploreProviderConfig(cfg)) {
                case Some((model, base, key)) =>
                    @Assert(model, "fast")
                    @Assert(base, "https://fast/v1")
                    @Assert(key, "k2")
                case None => @Assert("Some", "None")
            }
        } finally {
            removeTreeForTest(dir)
        }
    }
}
