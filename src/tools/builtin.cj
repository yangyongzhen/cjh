package cjh.tools

import std.collection.*
import stdx.encoding.json.*
import stdx.encoding.base64.*
import std.process.*
import std.fs.*
import std.env.*
import cjutil.*
import std.regex.*
import std.convert.*
import std.sync.*
import cjllm.ToolSpec
import cjterm.*

/**
 * bash 工具：执行 shell 命令并捕获输出
 *
 * 持久会话（P1-3）：默认走 BashSession（跨命令保留 cwd/env），
 * 超时（P0-1）：默认 60s——git pull/构建/网络命令卡死不会挂起 agent。
 */
public class BashTool <: CjhTool {
    // 默认超时秒数（0=不超时；可用 env CJH_BASH_TIMEOUT 覆盖）
    public let timeoutSecs: Int64
    // 持久会话（P1-3）：true=跨命令保留 cwd/env；false=每次独立 bash -c
    public let useSession: Bool
    // 会话（跨实例共享？registry 单例，实例字段即可）
    private let session: BashSession = BashSession()

    public init() {
        this.timeoutSecs = 60
        this.useSession = true
    }

    public init(timeoutSecs: Int64) {
        this.timeoutSecs = timeoutSecs
        this.useSession = true
    }

    public init(timeoutSecs: Int64, useSession: Bool) {
        this.timeoutSecs = timeoutSecs
        this.useSession = useSession
    }

    public func isReadOnly(): Bool {
        return false  // 有副作用：V2d 并发执行引擎分类
    }

    /**
     * 重置持久会话（工作区切换时调用）：关闭现有 bash 进程，
     * 下次执行在新 cwd 下重建（持久 bash 的 cwd 独立于进程 chdir）。
     */
    public func resetSession(): Unit {
        this.session.close()
    }

    /**
     * 关闭持久 bash 会话（程序退出时调用）：terminate + wait 回收进程，
     * 避免退出后残留泄漏的会话 bash / 僵尸子进程（2026-09-03 事故）。
     */
    public func close(): Unit {
        this.session.close()
    }

    public func spec(): ToolSpec {
        var props = HashMap<String, JsonValue>()
        props.add("command", JsonSchema.str("Shell command to execute"))
        // 可选超时（秒）：cargo build / hvigor 这类分钟级命令必须能自己调大，
        // 否则单条命令一超时，回合就停在"已发起、结果没回"，agent 既改不动也推不下去
        // （灵渠迁移台 0.39.2 实测：发起 lingqu-cli build 后卡死，aiPortPolls=127 但落档不动）。
        props.add("timeout", JsonSchema.str(
            "Optional per-command timeout in SECONDS (default ${this.timeoutSecs}, max 3600). " +
            "Pass it for minutes-long commands (cargo build, hvigor, npm install), e.g. timeout=\"600\". " +
            "Precedence: this arg > env CJH_BASH_TIMEOUT > default."))
        let schema = JsonSchema.object(props, ArrayList<String>(["command"]))
        // 把**当前 shell 模式**写进工具描述：没装 Git Bash 的机器会降级成 PowerShell，
        // 模型不知道这件事就会继续写 bash 语法然后全失败（`&&`、`$VAR`、重定向、`{ cmd; }`）。
        // 工具描述是模型唯一能看到的"环境自述"，这一句比任何事后错误提示都值钱。
        let mode = if (ShellProvider().isBash) {
            "bash (POSIX shell)"
        } else {
            "Windows PowerShell (Git Bash not detected — use PowerShell syntax; avoid && / $VAR / bash redirects)"
        }
        return ToolSpec("bash",
            "Run a shell command (git, build, test, package manager). Current shell: ${mode}. " +
            "Do NOT use bash to read files — use read_file; sed/awk/head/tail are slower and less reliable. " +
            "cwd and env persist across commands (heredocs included). " +
            "`| tail`/`| head` are fine for finite commands that leave no background children (tests, builds). " +
            "Avoid them for servers/background jobs: descendants keep the pipe open and the call hangs; " +
            "redirect instead (`<cmd> > build.log 2>&1`) and read_file the log. "+
            "Commands are killed after ${this.timeoutSecs}s; pass timeout (seconds, max 3600) for minutes-long " +
            "commands. Independent commands can run as multiple bash calls in one response.", schema)
    }

    public func execute(args: JsonObject): ToolResult {
        if (!args.containsKey("command")) {
            return ToolResult("Missing parameter: command", true)
        }
        let cmd = args.get("command").getOrThrow().asString().getValue()
        // 超时配置：参数 > env CJH_BASH_TIMEOUT > 构造默认
        var secs = this.timeoutSecs
        let envTimeout = getVariable("CJH_BASH_TIMEOUT")
        if (envTimeout.isSome() && envTimeout.getOrThrow().size > 0) {
            try {
                secs = Int64.parse(envTimeout.getOrThrow())
            } catch (e: Exception) {
                ()  // 非法值忽略，用默认
            }
        }
        // 单次调用覆盖（字符串或数字都认，和 read_file 的 offset/limit 一样宽松）
        match (args.get("timeout")) {
            case Some(v) => match (v.kind()) {
                case JsonKind.JsString =>
                    let s = v.asString().getValue().trimAscii()
                    if (s.size > 0) {
                        try {
                            secs = Int64.parse(s)
                        } catch (e: Exception) {
                            ()
                        }
                    }
                case JsonKind.JsInt =>
                    secs = v.asInt().getValue()
                case _ => ()
            }
            case None => ()
        }
        // 夹住范围：太小没意义，太大等于把回合挂死
        if (secs < 1) {
            secs = 1
        }
        if (secs > 3600) {
            secs = 3600
        }
        try {
            // **不再按命令内容自动分流**（0.39.7 删掉 `needsFreshShell`）。三次修补的结论：
            //
            // a) 0.39.5 曾把「含 | 或 >」判成要走非会话路径 —— 误判。实测
            //    `{ printf 'a\nb\n'; } 2>&1 | tail -1; echo MARKER` 的 MARKER **正常到达**：
            //    包装里的 echo 在管道外面，管道/重定向吞不掉它；`> file` 更是立即返回。
            //    那次真凶是「右端 tail 等 stdin EOF，而左端命令留下的后代握着写端」
            //    （实测 6 秒的 sleep 让 tail 多等 6 秒）——与走哪条路径无关，分流治不了。
            // b) 0.39.4 的 heredoc 分流同样治的是症状：根因是收尾 `}` 与终止符挤在一行，
            //    0.39.7 把 `}` 挪到独占一行后，heredoc 在会话里就能正常跑（见 BashSession）。
            // c) 因此现在**只有显式 `useSession=false`** 才走下面这条非会话路径，
            //    它保留的是另一套语义：stderr 与 stdout 分开返回、不共享会话状态
            //    （`src/tests/bash_test.cj` 覆盖）。它不是"某种命令的逃生口"。
            //
            // 卡死的正解在纪律 + 兜底：长命令写 `<cmd> > build.log 2>&1` 再 read_file 看日志，
            // 并显式传 timeout（见 spec 的工具描述、BashSession 的超时现场快照）。
            if (this.useSession) {
                // 持久会话（P1-3）：跨命令保留 cwd/env
                let (code, output) = this.session.execute(cmd, secs)
                if (code < 0) {
                    // 超时不再只是一个"⚠ 命令超时"：要告诉模型**下一步怎么自救**——
                    // 否则它会原样重试同一条命令，再等一个同样的超时（0.39.2 实测就是这样卡死的）
                    var msg = output
                    if (output.contains("超时")) {
                        msg = output + "\n提示：这是分钟级命令吗（cargo build / hvigor / npm install）？" +
                            "重试时请显式传 timeout（秒，本次用了 ${secs}s，上限 3600），例如 " +
                            "{\"command\":\"…\",\"timeout\":\"600\"}；或者把长任务改成后台执行，再用读落档/日志的方式轮询。" +
                            "\n若命令里用了 `| tail` / `| head` 之类的管道，请改成 `<cmd> > build.log 2>&1`" +
                            "（重定向立即返回），再用 read_file 看 build.log —— 管道右端要等 stdin EOF，" +
                            "左端命令留下的子进程会握着管道让它一直等，这类卡住跟超时设多大无关。"
                    }
                    return ToolResult(msg, true)
                }
                let pipelineFailed = output.contains("ERROR_CODE: pipeline_stage_failed")
                return ToolResult("exit code: ${code}\nstdout:\n${output}", code != 0 || pipelineFailed)
            }
            // 非会话路径（仅 useSession=false）：timeout 命令包装，base64 传命令
            // v1.3.17：shell 路径由 ShellProvider 按平台选择（Windows Git Bash / Linux /bin/bash）
            let provider = ShellProvider()
            let shellPath = provider.shellPath
            if (!provider.isBash) {
                // PowerShell 模式：历史实现算出 b64 却**没用**，effective 被换成了
                // "cmd /c timeout /t N & taskkill & echo __CJH_TIMEOUT__" —— 命令本体被丢掉，
                // 调用方只会「静默等到超时、拿不到任何输出」（0.39.6 修正）。
                // 宁可明确失败，也不要假装在跑：模型看得懂这句，会自己改写法或改用别的手段。
                return ToolResult(
                    "⚠ 当前 shell 模式为 PowerShell（未检测到 Git Bash），暂不支持非会话路径（heredoc 命令）。" +
                    "请安装 Git Bash（推荐），或把命令改写成不含 << 的单行形式。", true)
            }
            var argv = Array<String>(2, repeat: "")
            argv[0] = "-c"
            var effective = cmd
            if (secs > 0) {
                // 非会话路径同样补一次 PATH（幂等片段）；否则 `cat`/`sed` 一样是 127
                let payload = shellPathFix(shellPath, provider.isBash) + cmd
                let b64 = toBase64String(payload.toArray())
                // bash 路径：GNU timeout + bash -c base64 解码（换行/引号原样保留）
                effective = "timeout --kill-after=2s ${secs}s bash -c \"\$(echo ${b64} | base64 -d)\""
            }
            argv[1] = effective
            let (code, stdoutBytes, stderrBytes) = executeWithOutput(shellPath, argv)
            var out = safeFromUtf8(stdoutBytes)
            var err = safeFromUtf8(stderrBytes)
            if (code == 124 && secs > 0) {
                var result = "⚠ 命令超时（${secs}s 未完成，已强制终止）\n"
                result += "exit code: 124 (timeout)\n"
                if (out.size > 0) {
                    result += "stdout:\n${out}\n"
                }
                if (err.size > 0) {
                    result += "stderr:\n${err}\n"
                }
                result += "建议：检查命令是否卡死/需交互；必要时拆分为更短步骤或加更长超时（CJH_BASH_TIMEOUT）"
                return ToolResult(result, true)
            }
            var result = "exit code: ${code}\n"
            if (out.size > 0) {
                result += "stdout:\n${out}\n"
            }
            if (err.size > 0) {
                result += "stderr:\n${err}\n"
            }
            return ToolResult(result, code != 0)
        } catch (e: Exception) {
            return ToolResult("命令执行异常: ${e}", true)
        }
    }
}

/**
 * read 工具：读取文件内容（P1 结构化摘要 + 按需展开）
 *
 * 默认行为：返回结构化摘要（函数名/类名/重要注释），省一半 Token
 *   - 摘要格式：`<line>: <symbol_type> <name>`（symbol_type ∈ func/class|struct|enum|interface|prop|var|let|public|private）
 *   - 大文件（>200 行）只返回摘要；小文件返回全文
 *
 * 按需展开：`offset` + `limit` 参数指定行段
 *   - offset=1, limit=50 → 返回第 1-50 行
 *   - 不带 offset/limit → 返回结构化摘要（大文件）或全文（小文件）
 *
 * 效率收益（omp 实测）：省一半上下文 Token
 */
public class ReadTool <: CjhTool {
    // 重复读追踪：path → 已读次数（静态共享，跨工具实例）
    static let readCountMap: HashMap<String, Int64> = HashMap<String, Int64>()
    static let readCountLock: Mutex = Mutex()

    public init() {}

    public func isReadOnly(): Bool {
        return true  // 纯读：V2d 并发执行引擎分类
    }

    public func spec(): ToolSpec {
        var props = HashMap<String, JsonValue>()
        props.add("path", JsonSchema.str("Absolute file path to read (relative paths resolve against the workspace root)"))
        props.add("offset", JsonSchema.str("Start line (1-based, default 1)"))
        props.add("limit", JsonSchema.str("Number of lines to return (default: 200 for large files, full for small)"))
        let schema = JsonSchema.object(props, ArrayList<String>(["path"]))
        return ToolSpec("read_file",
            "Read a file or slice. PRIMARY file reader; never use bash sed/awk/head/tail. " +
            "Returns line-numbered content (`<N>\\t<content>`). " +
            "Without offset/limit loads the whole file; for >500 lines use offset+limit " +
            "(offset=50 limit=20 reads lines 50-69). Issue independent reads in the same response.",
            schema)
    }

    public func execute(args: JsonObject): ToolResult {
        if (!args.containsKey("path")) {
            return ToolResult("缺少参数: path", true)
        }
        let rawPath = args.get("path").getOrThrow().asString().getValue()
        let path = resolveFilePath(rawPath)
        let pathNotice = pathResolutionNotice(rawPath, path)
        // 解析 offset/limit（可选）
        var offset: Int64 = 0
        var limit: Int64 = 0
        if (let Some(o) <- args.get("offset")) {
            match (o.kind()) {
                case JsonKind.JsString => offset = parseInt(o.asString().getValue())
                case JsonKind.JsInt => offset = o.asInt().getValue()
                case _ => ()
            }
        }
        if (let Some(l) <- args.get("limit")) {
            match (l.kind()) {
                case JsonKind.JsString => limit = parseInt(l.asString().getValue())
                case JsonKind.JsInt => limit = l.asInt().getValue()
                case _ => ()
            }
        }
        // 重复读计数 + 提示
        let repeatHint = trackReadCount(path, offset > 0 || limit > 0)
        // 默认 limit：无 offset/limit 时读前 500 行（够覆盖大多数源文件，省轮次）
        let defaultLimit: Int64 = 500
        // SQLite 数据库：P1-7 统一读取接口——.db/.sqlite/.sqlite3 走 sqlite3 CLI
        if (path.endsWith(".db") || path.endsWith(".sqlite") || path.endsWith(".sqlite3")) {
            return withPathNotice(this.readSqlite(path, repeatHint), pathNotice)
        }
        try {
            // 大文件优化：用 FileInfo.size 判断，避免 File.readFrom 全文加载
            let fi = FileInfo(path)
            let fileSize = fi.size
            // 大文件阈值：256KB（约 5000-8000 行源码）
            let largeThreshold: Int64 = 262144
            if (fileSize > largeThreshold) {
                // 大文件：流式逐行读取，不加载全文到 Array<String>
                let result = readLargeFile(path, offset, limit)
                return withPathNotice(appendHints(result, repeatHint, offset, limit, 0, 0, 0), pathNotice)
            }
            // 小文件：一次读完
            let bytes = File.readFrom(path)
            let content = safeFromUtf8(bytes)
            let lines = content.split("\n", -1)
            let totalLines = Int64(lines.size)
            // 有 offset 或 limit → 按需展开行段
            if (offset > 0 || limit > 0) {
                let result = readRange(lines, offset, limit)
                let readEnd = if (limit > 0) { offset + limit - 1 } else { totalLines }
                return withPathNotice(appendHints(result, repeatHint, offset, limit, totalLines, offset, readEnd), pathNotice)
            }
            // 无 offset/limit：大文件默认读前 defaultLimit 行，小文件返回全文
            if (totalLines > defaultLimit) {
                let result = readRange(lines, 1, defaultLimit)
                return withPathNotice(appendHints(result, repeatHint, 0, 0, totalLines, 1, defaultLimit), pathNotice)
            }
            // 小文件全文（带行号前缀，与 readRange 格式统一）
            var numbered = StringBuilder()
            var i: Int64 = 0
            while (i < totalLines) {
                numbered.append("${i + 1}\t${lines[i]}\n")
                i += 1
            }
            return withPathNotice(appendHints(ToolResult(numbered.toString(), false), repeatHint, 0, 0, totalLines, 1, totalLines), pathNotice)
        } catch (e: Exception) {
            return ToolResult(pathNotice + "读取失败: ${path}: ${e}", true)
        }
    }

    /**
     * SQLite 数据库读取（P1-7，对齐 omp"一切皆路径"）：
     * 返回表列表 + 每表前 sampleRows 行，供模型快速了解库结构。
     * 依赖系统 sqlite3 CLI；不可用时返回明确错误。
     */
    private func readSqlite(path: String, repeatHint: String): ToolResult {
        if (!exists(path)) {
            return ToolResult("读取失败: ${path} 不存在", true)
        }
        let sampleRows: Int64 = 20
        try {
            // 1. 表列表
            var args = Array<String>(2, repeat: "")
            args[0] = path
            args[1] = ".tables"
            let (code1, out1, err1) = executeWithOutput("sqlite3", args)
            if (code1 != 0) {
                let err = safeFromUtf8(err1)
                if (err.contains("not found") || err.contains("No such file")) {
                    return ToolResult("读取 SQLite 失败：系统未安装 sqlite3 CLI。用 bash 安装（apt install sqlite3）或改用其他方式读取。", true)
                }
                return ToolResult("sqlite3 失败: ${err}", true)
            }
            let tablesStr = safeFromUtf8(out1).trimAscii()
            if (tablesStr.size == 0) {
                return ToolResult("数据库无表（${path}）", false)
            }
            var result = StringBuilder()
            result.append("[SQLite 数据库 ${path}]\n表：${tablesStr}\n\n")
            // 2. 每表前 sampleRows 行
            for (t in tablesStr.split(" ")) {
                let table = t.trimAscii()
                if (table.size == 0) {
                    continue
                }
                var qargs = Array<String>(3, repeat: "")
                qargs[0] = path
                qargs[1] = "SELECT * FROM \"${table}\" LIMIT ${sampleRows};"
                qargs[2] = "-header"
                let (code2, out2, err2) = executeWithOutput("sqlite3", qargs)
                if (code2 != 0) {
                    result.append("-- ${table}: 读取失败 ${safeFromUtf8(err2)}\n")
                    continue
                }
                result.append("-- ${table}（前 ${sampleRows} 行）：\n${safeFromUtf8(out2)}\n")
            }
            result.append("\n提示：可继续用 bash sqlite3 查询具体数据")
            if (repeatHint.size > 0) {
                result.append(repeatHint)
            }
            return ToolResult(result.toString(), false)
        } catch (e: Exception) {
            // sqlite3 命令缺失（exec 失败）等：给出可操作的提示
            return ToolResult("SQLite 读取失败：sqlite3 CLI 不可用（${e}）。安装：apt install sqlite3，或用其他工具读取。", true)
        }
    }

    /**
     * 重复读追踪：同一文件全量读 ≥5 次时返回提示
     * 对齐 omp REPEAT_READ_HINT_THRESHOLD（分段读不计数——offset+limit
     * 是正常高效操作，只有"无参数全量重读"才是 token 浪费）
     * @param segmented 本次是否 offset/limit 分段读（分段不计数不提示）
     */
    private func trackReadCount(path: String, segmented: Bool): String {
        if (segmented) {
            return ""  // 分段读：正常操作，不打扰
        }
        readCountLock.lock()
        var count: Int64 = 0
        match (readCountMap.get(path)) {
            case Some(v) => count = v
            case None => count = 0
        }
        readCountMap[path] = count + 1
        readCountLock.unlock()
        if (count + 1 >= 5) {
            return "\n[提示] 该文件已全量读取 ${count + 1} 次。如需某段内容，用 offset+limit 指定行范围。"
        }
        return ""
    }

    /**
     * 在工具结果末尾追加提示
     * - 重复读提示（repeatHint）
     * - 截断提示：文件总行数 + 已读范围 + 剩余行数 + 下一段 offset
     *
     * 参数：
     *   totalLines  文件总行数（0 表示未知，如大文件流式扫描）
     *   readStart   本次已读起始行（1-based）
     *   readEnd     本次已读结束行（1-based，含）
     */
    private func appendHints(result: ToolResult, repeatHint: String,
        _: Int64, _: Int64, totalLines: Int64,
        _: Int64, readEnd: Int64): ToolResult {
        var hints = repeatHint
        // 分段读取提示：已读范围未覆盖全文时，告知剩余行数 + 下一段 offset
        // 注意：这是 LLM 自己传 offset/limit 导致的分段，不是 read_file 截断
        // 精简：仅剩较多（>50 行）时提示，快读完时模型自然收尾
        if (totalLines > 0 && readEnd < totalLines) {
            let remaining = totalLines - readEnd
            if (remaining > 50) {
                hints += "\n[提示] 剩余 ${remaining} 行，下一段 offset=${readEnd + 1}"
            }
        }
        if (hints.size > 0) {
            return ToolResult(result.content + hints, result.isError)
        }
        return result
    }

    /**
     * 大文件流式读取：逐行扫描，不加载全文到内存
     *
     * 三种模式：
     *   1. 有 offset+limit → 只读 offset..offset+limit 行段
     *   2. 有 offset 无 limit → 从 offset 读到文件末尾
     *   3. 无 offset 无 limit → 流式扫描生成结构化摘要
     */
    private func readLargeFile(path: String, offset: Int64, limit: Int64): ToolResult {
        let f = File(path, OpenMode.Read)
        // 逐字节读取，遇 \n 切行
        var lineBuf = ArrayList<Byte>()
        var lineNum: Int64 = 0
        var result = StringBuilder()
        // 确定起始/结束行
        let startLine = if (offset > 0) { offset - 1 } else { 0 }  // 0-based
        let endLine = if (limit > 0) { startLine + limit } else { Int64(9223372036854775807) }  // Int64.MAX
        // 摘要模式标志
        let summaryMode = (offset == 0 && limit == 0)
        if (summaryMode) {
            result.append("[结构化摘要：大文件流式扫描]\n")
        }
        let readBuf = Array<Byte>(8192, repeat: 0)
        var done: Bool = false
        while (!done) {
            let n = f.read(readBuf)
            if (n <= 0) {
                // EOF：处理最后一行
                if (lineBuf.size > 0) {
                    this.processLine(lineBuf, lineNum, startLine, endLine, summaryMode, result)
                }
                done = true
                break
            }
            for (i in 0..n) {
                let b = readBuf[i]
                if (b == 10u8) {  // \n
                    this.processLine(lineBuf, lineNum, startLine, endLine, summaryMode, result)
                    lineBuf = ArrayList<Byte>()
                    lineNum += 1
                    // 行段模式：超过 endLine 提前结束
                    if (!summaryMode && lineNum >= endLine) {
                        done = true
                        break
                    }
                } else {
                    lineBuf.add(b)
                }
            }
        }
        f.close()
        return ToolResult(result.toString(), false)
    }

    /**
     * 处理单行：根据模式决定收集或跳过
     */
    private func processLine(lineBuf: ArrayList<Byte>, lineNum: Int64,
        startLine: Int64, endLine: Int64, summaryMode: Bool, result: StringBuilder): Unit {
        if (summaryMode) {
            // 摘要模式：提取符号定义行 + 重要注释
            let line = safeFromUtf8(lineBuf.toArray())
            let trimmed = line.trimAscii()
            if (trimmed.size == 0) { return }
            if (isSymbolDefinition(trimmed)) {
                result.append("${lineNum + 1}\t${line}\n")
            } else if (trimmed.startsWith("///") || isImportantComment(trimmed)) {
                result.append("${lineNum + 1}\t${line}\n")
            }
        } else {
            // 行段模式：startLine <= lineNum < endLine 时收集
            if (lineNum >= startLine && lineNum < endLine) {
                let line = safeFromUtf8(lineBuf.toArray())
                result.append("${lineNum + 1}\t${line}\n")
            }
        }
    }

    /**
     * 按需展开：返回 offset..offset+limit 行段
     */
    private func readRange(lines: Array<String>, offset: Int64, limit: Int64): ToolResult {
        let start = if (offset > 0) { offset - 1 } else { 0 }  // 1-based → 0-based
        let end = if (limit > 0) { start + limit } else { Int64(lines.size) }
        let actualEnd = if (end > Int64(lines.size)) { Int64(lines.size) } else { end }
        if (start >= Int64(lines.size)) {
            return ToolResult("offset ${offset} 超出文件行数 ${lines.size}", true)
        }
        var result = StringBuilder()
        var i = start
        while (i < actualEnd) {
            result.append("${i + 1}\t${lines[i]}\n")
            i += 1
        }
        return ToolResult(result.toString(), false)
    }

    /**
     * 判断是否为符号定义行
     * 匹配：func/class|struct|enum|interface|prop|var|let/public|private + name
     */
    private func isSymbolDefinition(line: String): Bool {
        // 仓颉/Cangjie 关键字
        let keywords = ["func ", "class ", "struct ", "enum ", "interface ", "prop ", "var ", "let ", "public func", "public class", "public struct", "public enum", "public interface", "public prop", "private func", "private class", "private struct", "private enum", "private interface", "private prop", "override func", "static func", "static var", "static let"]
        for (kw in keywords) {
            if (line.startsWith(kw) || line.contains(" ${kw}")) {
                return true
            }
        }
        // 通用语言：def (Python), function (JS), fn (Rust), void|int|bool (C/Java 方法)
        let genericKws = ["def ", "function ", "fn ", "void ", "int ", "bool ", "string ", "export function", "export const", "export default"]
        for (kw in genericKws) {
            if (line.startsWith(kw) || line.contains(" ${kw}")) {
                return true
            }
        }
        return false
    }

    /**
     * 判断是否为重要注释
     * 匹配：// TODO, // FIXME, // HACK, // NOTE, // WARNING
     */
    private func isImportantComment(line: String): Bool {
        let markers = ["// TODO", "// FIXME", "// HACK", "// NOTE", "// WARNING", "// XXX", "/* TODO", "/* FIXME"]
        for (m in markers) {
            if (line.contains(m)) {
                return true
            }
        }
        return false
    }

    /**
     * 字符串转 Int64（解析失败返回 0）
     */
    private func parseInt(s: String): Int64 {
        try {
            return Int64.parse(s)
        } catch (e: Exception) {
            return 0
        }
    }
}

/**
 * write 工具：写入文件内容
 */
public class WriteTool <: CjhTool {
    public init() {}

    public func isReadOnly(): Bool {
        return false  // 写文件：V2d 并发执行引擎分类
    }

    public func spec(): ToolSpec {
        var props = HashMap<String, JsonValue>()
        props.add("path", JsonSchema.str("Absolute file path to write (relative paths resolve against the workspace root)"))
        props.add("content", JsonSchema.str("File content (overwrites existing)"))
        let schema = JsonSchema.object(props, ArrayList<String>(["path", "content"]))
        return ToolSpec("write_file",
            "Create or overwrite a file with the COMPLETE content in ONE call; do not split into a skeleton " +
            "plus appends. Parent directories are created automatically. Very large content may hit the " +
            "model's max_tokens; if truncated, finish with append_file. path and content must be in the same call.",
            schema)
    }

    public func execute(args: JsonObject): ToolResult {
        if (!args.containsKey("path") || !args.containsKey("content")) {
            return ToolResult(
                "Error: write_file requires both path and content. " +
                "Call write_file again with path (file path) and content (full file content) together.",
                true)
        }
        let path = resolveFilePath(args.get("path").getOrThrow().asString().getValue())
        let content = args.get("content").getOrThrow().asString().getValue()
        // 防 LLM 幻觉：拒绝写入纯 ASCII 数字串（如 "6033687967848980..."）
        // 这是 LLM 把字符转 ASCII 码值拼接的幻觉行为，不是合法文件内容
        if (isAsciiDigitGarbage(content)) {
            return ToolResult(
                "ERROR: content looks like ASCII-encoded digit garbage " +
                "(long run of digits with no letters/newlines). " +
                "This usually means you accidentally converted text to ASCII codes. " +
                "Write the ACTUAL file content (HTML/JS/text), not its byte values.",
                true)
        }
        // 结构化 diff：写前先读旧内容（新文件视作空），客户端据此渲染 diff 视图
        let diff = diffForRewrite(path, content)
        // 自动建父目录：LLM 常直接写 src/foo/bar.cj，父目录不存在时
        // File.writeTo 抛异常，整条工具链白跑一轮。目录已存在时跳过（create 不幂等）。
        if (!ensureParentDir(path)) {
            return ToolResult("Write failed: cannot create parent directory for ${path}", true)
        }
        // 软约束：超长 content 警告但不阻断（让 LLM 自行决定是否拆分）。
        // 阈值 12000 字符 / 300 行：4000/150 会把 4-10KB 的正常模板（HTML/配置/测试）
        // 也判为“有截断风险”，用户实际很少在该区间触发 max_tokens。
        let lines = content.split('\n').size
        if (content.size > 12000 || lines > 300) {
            try {
                File.writeTo(path, content.toArray())
                return ToolResult("Written ${path} (${content.size} chars).\nWARNING: content exceeds the recommended limit (${lines} lines / ${content.size} chars); risk of max_tokens truncation. If the file turns out incomplete, continue with append_file to finish it.", false, diff)
            } catch (e: Exception) {
                return ToolResult("Write failed: ${path}: ${e}", true)
            }
        }
        try {
            File.writeTo(path, content.toArray())
            return ToolResult("Written ${path} (${content.size} chars)", false, diff)
        } catch (e: Exception) {
            return ToolResult("Write failed: ${path}: ${e}", true)
        }
    }
}

/**
 * append_file 工具：向文件末尾追加内容（增量写入）
 *
 * 设计动机：write_file 单次调用受 max_tokens 限制，超大文件（5000+ 字符）
 * 可能被截断导致文件不完整（缺 </script></body></html>）。
 * 策略：write_file 一次写完整文件；仅当写入被截断（文件不完整）时，
 * 用 append_file 继续补齐剩余部分——不鼓励主动拆分（拆分多轮低效）。
 */

/**
 * 确保文件父目录存在（write_file 自动建目录）。
 * 返回 false 表示建目录失败，调用方应报错而不是继续写。
 */
private func ensureParentDir(filePath: String): Bool {
    var slash: Int64 = -1
    if (let Some(i) <- filePath.lastIndexOf("/")) {
        slash = i
    }
    if (let Some(i) <- filePath.lastIndexOf("\\")) {
        if (i > slash) {
            slash = i
        }
    }
    if (slash <= 0) {
        return true
    }
    let parent = filePath[0..slash]
    if (exists(parent)) {
        return true
    }
    try {
        Directory.create(parent, recursive: true)
        return true
    } catch (e: Exception) {
        return false
    }
}

/**
 * 检测 LLM 幻觉产物：纯 ASCII 数字串
 *
 * LLM 偶尔会把文本转成 ASCII 码值拼接（如 "6033687967848980..."），
 * 再用 write_file/append_file 写入。这种内容是垃圾，应拒绝写入。
 *
 * 判定标准（同时满足）：
 * - 内容长度 > 100（短数字串如 "123" 可能合法）
 * - 字母字符占比 < 1%（正常代码/文本至少有字母）
 * - 换行符数量 < 2（正常代码有多行）
 */
private func isAsciiDigitGarbage(content: String): Bool {
    let n = content.size
    if (n < 100) {
        return false
    }
    var digitCount: Int64 = 0
    var letterCount: Int64 = 0
    var newlineCount: Int64 = 0
    var i = 0
    while (i < n) {
        let c = content[i]
        if (c >= UInt8(48) && c <= UInt8(57)) {  // '0'-'9'
            digitCount += 1
        } else if ((c >= UInt8(65) && c <= UInt8(90)) || (c >= UInt8(97) && c <= UInt8(122))) {  // A-Z, a-z
            letterCount += 1
        } else if (c == UInt8(10)) {  // '\n'
            newlineCount += 1
        }
        i += 1
    }
    // 数字占比 > 80% 且字母占比 < 1% → 纯数字垃圾
    let digitRatio = Float64(digitCount) / Float64(n)
    let letterRatio = Float64(letterCount) / Float64(n)
    return (digitRatio > 0.80 && letterRatio < 0.01 && newlineCount < 2)
}

/**
 * 读文件内容用于算 diff（不存在 → 空串；超过上限 / 读失败 → None）
 *
 * 上限 2MB：diff 文本随文件线性增长，超大文件的 diff 对客户端也没意义，
 * 而读全文是 O(n)——不值得为"看一眼 diff"把大文件读进内存。
 * 区分"不存在"（新文件，旧内容就是空串，diff 该报全新增）与"读不到"
 * （放弃出 diff，而不是假装整个文件都是新的——那是虚报）。
 */
private func readTextForDiff(path: String): ?String {
    try {
        if (!exists(path)) {
            return Some("")
        }
        if (FileInfo(path).size > 2 * 1024 * 1024) {
            return None
        }
        return Some(safeFromUtf8(File.readFrom(path)))
    } catch (e: Exception) {
        return None
    }
}

/**
 * 为一次"整文件改写"算结构化 diff（write_file 用）
 */
private func diffForRewrite(path: String, after: String): ?DiffInfo {
    let before = readTextForDiff(path)
    match (before) {
        case Some(b) => return buildDiffInfo(path, b, after)
        case None => return None
    }
}

public class AppendFileTool <: CjhTool {
    public init() {}

    public func isReadOnly(): Bool {
        return false
    }

    public func spec(): ToolSpec {
        var props = HashMap<String, JsonValue>()
        props.add("path", JsonSchema.str("Absolute file path to append to (must already exist; relative paths resolve against the workspace root)"))
        props.add("content", JsonSchema.str("Content to append at end of file"))
        let schema = JsonSchema.object(props, ArrayList<String>(["path", "content"]))
        return ToolSpec("append_file",
            "Append to an existing file. Use ONLY to finish a truncated write_file or add a small piece; " +
            "write_file creates complete files. Fails if the file does not exist.",
            schema)
    }

    public func execute(args: JsonObject): ToolResult {
        if (!args.containsKey("path") || !args.containsKey("content")) {
            return ToolResult("Error: append_file requires both path and content.", true)
        }
        let path = resolveFilePath(args.get("path").getOrThrow().asString().getValue())
        let content = args.get("content").getOrThrow().asString().getValue()
        // 防 LLM 幻觉：拒绝追加纯 ASCII 数字串
        if (isAsciiDigitGarbage(content)) {
            return ToolResult(
                "ERROR: content looks like ASCII-encoded digit garbage " +
                "(long run of digits with no letters/newlines). " +
                "Append the ACTUAL file content (HTML/JS/text), not its byte values.",
                true)
        }
        // OpenMode.Append 对不存在的文件会静默创建，与 spec "Fails if the file does not exist" 不符
        // ——必须显式校验，避免模型以为在补写旧文件、实际悄悄建了新文件
        if (!exists(path)) {
            return ToolResult("Error: cannot append to ${path} (file does not exist). Create it with write_file first.", true)
        }
        // 结构化 diff：追加前读旧内容（增量写本身不读全文，这里为出 diff 读一次，受 2MB 上限约束）
        let before = readTextForDiff(path)
        try {
            // 增量写：OpenMode.Append 只写新增内容，O(1) 每次调用
            // 不再读全文→拼接→写全文（旧实现 O(n)，大文件极慢）
            let f = File(path, OpenMode.Append)
            f.write(stringToBytes(content))
            f.close()
            match (before) {
                case Some(b) => return ToolResult("Appended ${content.size} chars to ${path}", false,
                    buildDiffInfo(path, b, b + content))
                case None => return ToolResult("Appended ${content.size} chars to ${path}", false)
            }
        } catch (e: Exception) {
            // 打开失败
            return ToolResult("Error: cannot append to ${path} (file may not exist). Create it with write_file first. Detail: ${e}", true)
        }
    }
}

/**
 * grep 工具：在文件或目录树中按正则搜索（P2 进程内 ripgrep 对齐）
 *
 * path 支持文件或目录：
 *   - 文件 → 单文件搜索
 *   - 目录 → 递归搜索目录树
 *
 * gitignore 感知：跳过 .git/node_modules/target/.next/dist 等
 *
 * context 参数：匹配行周围 N 行（默认 0=不显示上下文）
 *
 * 进程内实现：零 fork/exec，和 omp ripgrep 同思路
 */
public class GrepTool <: CjhTool {
    public init() {}

    public func isReadOnly(): Bool {
        return true  // 纯读：V2d 并发执行引擎分类
    }

    public func spec(): ToolSpec {
        var props = HashMap<String, JsonValue>()
        props.add("pattern", JsonSchema.str("Regex pattern (std.regex syntax)"))
        props.add("path", JsonSchema.str("Absolute file or directory path to search (relative paths resolve against the workspace root)"))
        props.add("context", JsonSchema.str("Context lines around each match (default 0 = no context)"))
        let schema = JsonSchema.object(props, ArrayList<String>(["pattern", "path"]))
        return ToolSpec("grep",
            "Regex search in a file or directory tree (recursive). " +
            "Auto-skips .git/node_modules/target/dist; context=N adds lines around matches. " +
            "Independent searches can be issued together in one response.",
            schema)
    }

    public func execute(args: JsonObject): ToolResult {
        if (!args.containsKey("pattern") || !args.containsKey("path")) {
            return ToolResult("缺少参数: pattern/path", true)
        }
        let pattern = args.get("pattern").getOrThrow().asString().getValue()
        let path = resolveFilePath(args.get("path").getOrThrow().asString().getValue())
        var contextLines: Int64 = 0
        if (let Some(c) <- args.get("context")) {
            match (c.kind()) {
                case JsonKind.JsString => contextLines = parseInt(c.asString().getValue())
                case JsonKind.JsInt => contextLines = c.asInt().getValue()
                case _ => ()
            }
        }
        try {
            let regex = Regex(pattern)
            // 判断 path 是文件还是目录
            if (exists(path)) {
                // 用 FileInfo.isDirectory 判断，不预读全文（旧实现 File.readFrom 大文件读两遍）
                let fi = FileInfo(path)
                if (!fi.isDirectory()) {
                    return searchFile(path, regex, contextLines, pattern)
                } else {
                    return searchDirectory(path, regex, contextLines, pattern)
                }
            } else {
                return ToolResult("路径不存在: ${path}", true)
            }
        } catch (e: Exception) {
            return ToolResult("grep 失败: ${e}", true)
        }
    }

    /**
     * 搜索单个文件
     */
    private func searchFile(filePath: String, regex: Regex, contextLines: Int64, pattern: String): ToolResult {
        try {
            let content = safeFromUtf8(File.readFrom(filePath))
            let lines = content.split("\n", -1)
            var result = StringBuilder()
            var count: Int64 = 0
            var i: Int64 = 0
            while (i < Int64(lines.size)) {
                let line = lines[i]
                if (regex.matches(line)) {
                    // 显示文件路径（多文件搜索时有用）
                    result.append("${filePath}:${i + 1}: ${line}\n")
                    // 上下文行
                    if (contextLines > 0) {
                        var j: Int64 = i - contextLines
                        while (j <= i + contextLines) {
                            if (j >= 0 && j < Int64(lines.size) && j != i) {
                                result.append("${filePath}:${j + 1}- ${lines[j]}\n")
                            }
                            j += 1
                        }
                    }
                    count += 1
                }
                i += 1
            }
            if (count == 0) {
                return ToolResult("未找到匹配（${pattern}）", false)
            }
            return ToolResult("匹配 ${count} 行：\n${result.toString()}", false)
        } catch (e: Exception) {
            return ToolResult("读取文件失败: ${filePath}: ${e}", true)
        }
    }

    /**
     * 递归搜索目录树
     *
     * 注意：Directory.walk 是非递归的（只遍历直接子项），且回调返回 false
     * 会终止整个遍历——必须自己显式递归子目录，忽略目录只跳过不终止。
     */
    private func searchDirectory(dirPath: String, regex: Regex, contextLines: Int64, pattern: String): ToolResult {
        let state = GrepWalkState()
        // 快速路径：find 一次 C 级枚举全部 文件+符号链接（原生 readdir 同序），
        // 每文件渲染走 grepSearchFile 原生逻辑。find 不可用/失败 ⇒ 回退原生递归。
        let usedFastPath = this.searchDirectoryFast(dirPath, regex, contextLines, state)
        if (!usedFastPath) {
            this.searchDirRecursive(dirPath, regex, contextLines, pattern, state)
        }
        if (state.totalCount == 0) {
            return ToolResult("未找到匹配", false)
        }
        return ToolResult("在 ${state.fileCount} 个文件中匹配 ${state.totalCount} 行：\n${state.result.toString()}", false)
    }

    /**
     * find 快速路径：用 find 枚举文件，重建原生 fi.path，按 grep 忽略/文本规则过滤后
     * 走共享的 grepSearchFile 渲染。返回 false 表示应回退原生（find 不可用或失败）。
     *
     * 字节级一致的关键：fi.path 用 `FileInfo(dirPath).path + "/" + findRel` 重建
     * （已实测对 ./、//、尾 /、绝对/相对 base 全部逐字节复现原生递归 walk 的 fi.path），
     * 忽略规则用"路径任一组件命中忽略目录"等价原生"遇忽略目录不递归"。
     */
    private func searchDirectoryFast(dirPath: String, regex: Regex, contextLines: Int64,
        state: GrepWalkState): Bool {
        if (!isFindFastPathEnabled()) {
            return false
        }
        let rels = enumerateFilesWithFind(dirPath)
        if (!rels.isSome()) {
            return false
        }
        let list = rels.getOrThrow()
        let prefix = "${FileInfo(dirPath).path}"
        for (rel in list) {
            if (anyComponentIn(rel, GREP_IGNORED_DIRS)) {
                continue  // 原生在遇到忽略目录时跳过不递归 ⇒ 该子树文件不出现
            }
            let name = lastComponentOf(rel)
            if (state.isTextFile(name)) {
                let fiPath = prefix + "/" + rel
                this.grepSearchFile(fiPath, regex, contextLines, state)
            }
        }
        return true
    }

    /**
     * 目录树显式递归：walk 只给直接子项，子目录内容需递归进入
     */
    private func searchDirRecursive(dirPath: String, regex: Regex, contextLines: Int64,
        pattern: String, state: GrepWalkState): Unit {
        Directory.walk(dirPath, { fi =>
            let name = fi.name
            if (state.shouldIgnore(name)) {
                return true  // 忽略目录/文件：跳过但继续遍历（返回 false 会终止整个 walk）
            }
            if (fi.isDirectory()) {
                // 递归进入子目录（Directory.walk 非递归，不自动下钻）
                this.searchDirRecursive("${fi.path}", regex, contextLines, pattern, state)
            } else if (state.isTextFile(name)) {
                // 只搜文本文件（跳过二进制）
                this.grepSearchFile("${fi.path}", regex, contextLines, state)
            }
            return true
        })
    }

    /**
     * 搜索单个文件并累加结果到 state（原生递归与 find 快速路径共享的"每文件渲染"逻辑）
     *
     * 抽成共享方法保证两条路径的输出**字节级一致**：同样的读文件、切行、正则匹配、
     * 上下文渲染、累加规则。fiPath 是输出用的文件路径（渲染进 `=== ... ===` 头与行前缀）。
     * 无法读取的文件（含悬空符号链接 / 符号链接指向目录）静默跳过，与原生一致。
     */
    private func grepSearchFile(fiPath: String, regex: Regex, contextLines: Int64,
        state: GrepWalkState): Unit {
        try {
            let content = safeFromUtf8(File.readFrom(fiPath))
            let lines = content.split("\n", -1)
            var i: Int64 = 0
            var hasMatch: Bool = false
            while (i < Int64(lines.size)) {
                let line = lines[i]
                if (regex.matches(line)) {
                    if (!hasMatch) {
                        state.result.append("\n=== ${fiPath} ===\n")
                        hasMatch = true
                        state.fileCount += 1
                    }
                    state.result.append("${i + 1}: ${line}\n")
                    // 上下文行
                    if (contextLines > 0) {
                        var j: Int64 = i - contextLines
                        while (j <= i + contextLines) {
                            if (j >= 0 && j < Int64(lines.size) && j != i) {
                                state.result.append("${j + 1}- ${lines[j]}\n")
                            }
                            j += 1
                        }
                    }
                    state.totalCount += 1
                }
                i += 1
            }
        } catch (e: Exception) {
            // 跳过无法读取的文件
        }
    }

    /**
     * 字符串转 Int64（解析失败返回 0）
     */
    private func parseInt(s: String): Int64 {
        try {
            return Int64.parse(s)
        } catch (e: Exception) {
            return 0
        }
    }
}

/**
 * grep 目录递归搜索的可变状态封装
 * 解决仓颉闭包捕获可变变量报错问题
 */
class GrepWalkState {
    public var result: StringBuilder = StringBuilder()
    public var totalCount: Int64 = 0
    public var fileCount: Int64 = 0
    private let ignoredDirs: Array<String> = GREP_IGNORED_DIRS
    private let textExts: Array<String> = [".cj", ".cjo", ".cjh", ".rs", ".go", ".py", ".js", ".ts", ".tsx", ".jsx",
        ".java", ".c", ".h", ".cpp", ".cc", ".hpp", ".cs", ".rb", ".php", ".swift", ".kt",
        ".scala", ".clj", ".ex", ".exs", ".erl", ".elm", ".lua", ".pl", ".sh", ".bash",
        ".zsh", ".fish", ".ps1", ".bat", ".cmd", ".md", ".markdown", ".rst", ".txt",
        ".json", ".yaml", ".yml", ".toml", ".ini", ".cfg", ".conf", ".xml", ".html",
        ".css", ".scss", ".sass", ".less", ".vue", ".svelte", ".gradle", ".sbt",
        ".makefile", ".cmake", ".dockerfile", ".gitignore", ".gitattributes"]

    public func shouldIgnore(name: String): Bool {
        for (ignored in ignoredDirs) {
            if (name == ignored) {
                return true
            }
        }
        return false
    }

    public func isTextFile(name: String): Bool {
        for (ext in textExts) {
            if (name.endsWith(ext)) {
                return true
            }
        }
        if (name == "Makefile" || name == "Dockerfile" || name == "README" || name == "LICENSE") {
            return true
        }
        return false
    }
}

/**
 * list_dir 工具：列出目录内容
 */
public class ListDirTool <: CjhTool {
    public init() {}

    public func isReadOnly(): Bool {
        return true  // 纯读：V2d 并发执行引擎分类
    }

    public func spec(): ToolSpec {
        var props = HashMap<String, JsonValue>()
        props.add("path", JsonSchema.str("Absolute directory path to list (relative paths resolve against the workspace root)"))
        let schema = JsonSchema.object(props, ArrayList<String>(["path"]))
        return ToolSpec("list_dir", "List the immediate entries under one directory (not a recursive tree). Start with the workspace root, then inspect only relevant subdirectories as needed; do not repeat the same path or enumerate unrelated directories. Independent directories can be listed in one response.", schema)
    }

    public func execute(args: JsonObject): ToolResult {
        if (!args.containsKey("path")) {
            return ToolResult("缺少参数: path", true)
        }
        let path = resolveFilePath(args.get("path").getOrThrow().asString().getValue())
        try {
            // 每调用独立状态：静态字段在多线程并发（V2d 并行工具 + 子代理）下会互相踩踏
            let st = ListDirCallState()
            Directory.walk(path, { fi =>
                var line = fi.name
                if (fi.isDirectory()) {
                    line += "/"
                }
                if (st.count < 50) {
                    st.result += line + "\n"
                }
                st.count += 1
                return true
            })
            var extra = ""
            if (st.count > 50) {
                extra = "…（共 ${st.count} 项，仅显示前 50）\n"
            }
            return ToolResult("目录 ${path}（${st.count} 项）：\n${extra}${st.result}", false)
        } catch (e: Exception) {
            return ToolResult("列出目录失败: ${e}", true)
        }
    }
}

class ListDirCallState {
    public var result: String = ""
    public var count: Int64 = 0
}
