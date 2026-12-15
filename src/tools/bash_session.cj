package cjh.tools

import std.collection.*
import std.process.*
import std.io.*
import std.sync.*
import std.time.*
import std.convert.Parsable
@When[os != "Windows"]
import std.fs.*
import cjutil.*
import cjterm.*

/**
 * 持久 bash 会话（P1-3，对齐 omp brush shell）：
 * 单个 bash 进程跨命令保留 cwd/env，避免多步构建/测试反复重设环境。
 *
 * 实现（异步线程 + 超时 kill）：
 * - 读线程阻塞读 stdout 管道直到完成标记（std.io InputStream.read 阻塞无超时，
 *   但由独立线程承担，主线程不阻塞）
 * - 主线程轮询共享完成标志（Mutex 保护），超时 → terminate(force) 杀会话，
 *   读线程随管道 EOF 自然结束；下次调用重建会话
 * - 命令 `exit N` 直接退出会话进程 → 读线程 EOF → wait() 取退出码
 * - 大括号 { cmd; } 当前 shell 执行（cd/export 持久），2>&1 合并 stderr
 * - Mutex 串行化（V2d 并发下 bash 调用逐个执行）
 */
public class BashSession {
    private var proc: Option<SubProcess> = None
    private let lock: Mutex = Mutex()
    private var seq: Int64 = 0
    // 已回收(terminate+wait)的会话进程计数——退出/超时后必须 wait 才回收僵尸。
    // 旧实现只 terminate(force) 不 wait：每个超时命令都留下一个未回收僵尸，
    // 长会话累计出"4 个未回收僵尸子进程"（2026-09-03 事故现场）。
    private var reapedCount: Int64 = 0
    // 平台感知 shell 解析（v1.3.17）：Windows 优先 Git Bash，Linux 默认 /bin/bash
    private let shell: ShellProvider = ShellProvider()
    // 会话 bash 自己写的 `$$` 落在这个临时文件里（见 ensureStarted / cleanupPgFile）。
    // **仅 Windows 需要**：那里 SubProcess.pid 只是 Git 的 bash.exe 启动器，真正干活的
    // bash 已被 re-parent 成 PPID=1，taskkill /T 与两种父链都够不着它——只有进程组号可靠。
    // POSIX 侧由 setsid 保证 pid == pgid（见 launchCommand），直接拿 p.pid 组杀、不落文件：
    // 少一次文件 IO、少一个失败点，也没有「echo $$ 还没执行就收尾 → 读到陈旧 pgid」的窗口。
    private var pgFile: String = ""
    // pid 文件名的熵：进程启动毫秒 + 静态计数器。文件名主键是启动器 pid（跨会话唯一），
    // 熵只用来挡住「pid 被复用、撞上历史同名文件」的极小概率。
    private static let pgEpoch: DateTime = DateTime.now()
    private static var pgSerial: Int64 = 0

    public init() {}

    /**
     * 执行命令，返回 (退出码, 合并输出)。
     * 超时返回 (-1, 超时提示)；会话自动重建。
     */
    public func execute(cmd: String, timeoutSecs: Int64): (Int64, String) {
        this.lock.lock()
        try {
            let p = this.ensureStarted()
            this.seq += 1
            let marker = "__CJH_END_${this.seq}__"
            // 大括号当前 shell 执行（cwd/env 持久）；2>&1 合并 stderr；
            // exit N 会退出会话进程（EOF 路径由 wait() 取退出码）
            // PowerShell 不支持 { cmd; } 语法——用原生命令拼接替代
            let full: String
            if (this.shell.isBash) {
                // 两点约定，别改坏：
                // 1) 收尾的 `}` 必须**独占一行**（0.39.7）。旧写法 `{ <cmd>; } 2>&1` 把 `}` 和
                //    heredoc 终止符挤在同一行，终止符不独占一行 → bash 继续从 stdin 读正文，
                //    标记永不出现 → 卡到超时。探针实证：`{ … \nEOF; } 2>&1; echo MARKER` 卡住，
                //    改成 `… \nEOF\n} 2>&1; echo MARKER` 后正常。这也是 heredoc 能留在会话里的原因
                //    （此前它被分流到非会话路径，代价是不共享 cwd/env）。
                // 2) 结束标记与退出码写**独立 fd 3**（0.39.6）：命令若把 shell 的 fd1 永久改道
                //    （`exec 1>file`、`{ exec 1>/dev/null; …; }`），写 fd1 的标记会被一起带走。
                //    每条命令前重新 `exec 3>&1`（幂等），命令之后再把 fd1 复位回管道，
                //    免得"一条命令把会话输出永久改道"污染后面所有命令。
                // 已知残留：命令若显式 `exec 3>&-` / `exec 3>file`，标记仍会丢（少见，由超时 +
                // 现场快照兜底）；命令若以续行 `\` 结尾，收尾的 `}` 会被拼进续行（极端罕见）。
                // 3) 命令前先补一次 PATH（shellPathFix，幂等）：cjh 用绝对路径找 bash，
                //    但它的 /usr/bin 未必在继承的 PATH 上，缺了连 `cat` 都是 127。
                // 4) 同时暴露 PIPESTATUS：`false | true` 的 `$?` 是 0，旧包装让模型
                //    误以为整条管道成功。两个值必须在**同一条赋值命令**里展开：先单独
                //    `__cjh_code=$?` 会刷新 PIPESTATUS，先单独存 PIPESTATUS 又会把 `$?`
                //    变成赋值命令的 0。且最终退出码必须取 `$?` 而不是 PIPESTATUS 末元素：
                //    `while read … <<EOF` 正常结束 `$?` 为 0，但 PIPESTATUS 会残留 read
                //    的 EOF 状态 1（heredoc 回归用例踩过）。PS/CODE 都写独立 fd 3。
                full = shellPathFix(this.shell.shellPath, true) +
                    "exec 3>&1; { " + cmd + "\n" +
                    "__cjh_code=$? __cjh_ps=\"\${PIPESTATUS[*]}\"; } 2>&1; " +
                    "echo \"__CJH_PS_\${__cjh_ps}__\" 1>&3; " +
                    "echo \"__CJH_CODE_\${__cjh_code}__\" 1>&3; echo " + marker + " 1>&3; exec 1>&3\n"
            } else {
                full = cmd + " 2>&1; echo \"__CJH_CODE_$LASTEXITCODE__\"; echo " + marker + "\n"
            }
            p.stdInPipe.write(full.toArray())
            p.stdInPipe.flush()  // 必须 flush：否则 bash 收不到命令（管道缓冲）→ 读线程无输出 → wait() 死锁
            // 读线程：阻塞读 stdout 直到 marker（或 EOF），结果写共享状态
            let state = SessionReadState()
            spawn {
                let (out, found) = BashSession.readUntilMarker(p.stdOutPipe, marker)
                state.lock.lock()
                try {
                    state.output = out
                    state.foundMarker = found
                    state.done = true
                } finally {
                    state.lock.unlock()
                }
            }
            // issue #22：独立 deadline 线程。旧实现把超时判定放在主线程轮询循环里，
            // 而主线程每轮要先拿 state.lock——长构建持续产出时，仓颉 M:N 共享线程池
            // 被读线程的 CPU 密集解码/marker 搜索占满，主线程的 sleep(50ms) 被延迟调度，
            // 超时判定被饿住（实测 900s 配置拖到 2054s）。deadline 线程只睡到点就置位，
            // 不碰 state.lock、不依赖主线程调度，保证 timeout 是硬语义。
            let timeoutMs = if (timeoutSecs > 0) { timeoutSecs * 1000 } else { Int64(600000) }
            let start = DateTime.now()
            spawn {
                sleep(Duration.millisecond * timeoutMs)
                state.lock.lock()
                try {
                    // 只在命令尚未完成时置位：已完成则无需超时
                    if (!state.done) {
                        state.deadlineHit = true
                    }
                } finally {
                    state.lock.unlock()
                }
            }
            var aborted: Bool = false
            var timedOut: Bool = false
            while (true) {
                state.lock.lock()
                let d = state.done
                let dh = state.deadlineHit
                state.lock.unlock()
                if (d) {
                    break
                }
                // 中断可达：用户 Ctrl+C / TUI 看门狗请求中断 → 立刻杀会话。
                // 旧实现只置 Agent.interruptFlag，本循环从不查——命令照跑、回合挂着，
                // 实测 2026-11-06 15:55:09 打出"已请求中断"后再无一行日志，只能强退。
                if (InterruptGate.requested()) {
                    aborted = true
                    break
                }
                if (dh) {
                    timedOut = true
                    break
                }
                sleep(Duration.millisecond * 50)
            }
            if (aborted) {
                // 中断路径：杀会话即返回。故意不抓 procSnapshotOf（那是超时现场取证，
                // 走 ps -ef 还要再等一次外部进程）；中断要的是"马上停"。
                this.killSession()
                return (-1, "⚠ 已中断（用户中断/看门狗），会话已重建，未执行完的命令不再继续")
            }
            if (timedOut) {
                // 超时：**先存证再杀会话**。典型现场是"命令早就跑完了、标记永远不来"
                // （右端 `| tail` 等 stdin EOF，左端命令留下的后代握着写端），
                // 一 killSession 进程树就没了，事后只能靠猜。快照随 ToolResult 回到模型，
                // 同时被灵渠记进 <工程>/.lingqu/agent/trace.jsonl。
                let snap = procSnapshotOf(this.shell)
                // 超时：杀会话（命令可能挂死），读线程随 EOF 结束
                this.killSession()
                // issue #22：文案补实际耗时——旧文案只有配置值（900s），读者无法判断
                // 监控是否按时触发；补上实际 elapsed 后，900s 配置拖到 2054s 这种
                //  starvation 现场一眼可见。
                let actualSecs = ((DateTime.now() - start).toMilliseconds() / 1000)
                var msg = "⚠ 命令超时（配置 ${timeoutSecs}s，实际 ${actualSecs}s，已终止会话）"
                if (snap.size > 0) {
                    msg = msg + "\n" + snap
                }
                return (-1, msg)
            }
            // 完成：取输出；EOF 提前（如 exit N，未遇到 marker）→ wait() 拿退出码
            state.lock.lock()
            let output = state.output
            let found = state.foundMarker
            state.lock.unlock()
            if (found) {
                return BashSession.parseOutput(output, marker)
            }
            // EOF 路径：命令退出会话（exit N 或崩溃），退出码 = 进程退出码。
            // wait 带超时防死锁（进程可能未真正退出）
            let exitCode = try {
                p.wait(timeout: Duration.second * 5)
            } catch (e: Exception) {
                this.killSession()
                Int64(-1)
            }
            this.proc = None  // 进程已死，下次重建
            // 会话自己退出了（命令带 `exit N` / bash 崩溃）：pid 文件里的组号已无价值。
            // 旧实现只在 killProcessTree 里 rm，这条 EOF 路径漏掉 → /tmp 越积越多。
            this.cleanupPgFile()
            return (exitCode, output)
        } catch (e: Exception) {
            this.killSession()
            return (-1, "命令执行异常: ${e}")
        } finally {
            this.lock.unlock()
        }
    }

    /**
     * 关闭会话（释放进程）
     */
    public func close(): Unit {
        this.lock.lock()
        try {
            this.killSession()
        } finally {
            this.lock.unlock()
        }
    }

    private func ensureStarted(): SubProcess {
        match (this.proc) {
            case Some(p) =>
                if (p.isAlive()) {
                    return p
                }
                this.proc = None
                // 旧会话已经死了：先收掉它的 pid 文件，别让新会话读到上一次的旧组号
                this.cleanupPgFile()
            case None => ()
        }
        // 持久 shell：stdin 管道写命令，stdout/stderr 管道（读线程消费），
        // stderr 由命令 2>&1 合并进 stdout
        // shell 路径由 ShellProvider 按平台选择（Windows Git Bash / Linux /bin/bash）；
        // POSIX 侧再套一层 setsid，让会话 shell 成为进程组组长（见 launchCommand）
        let (launchPath, launchArgs) = launchCommand(this.shell.shellPath)
        let p = launch(launchPath, launchArgs, stdIn: Pipe, stdOut: Pipe, stdErr: Pipe)
        this.proc = Some(p)
        // 让会话 bash 把自己的 MSYS pid 写进临时文件（**仅 Windows**，见 pgFile 字段注释）：
        // 那里 PGID 等于它自己，收尾 `kill -9 -<pgid>` 才能连正在跑的子命令一起收掉。
        // 文件名 = 启动器 pid + 熵；写之前先 rm 同名文件——`echo $$` 是异步排队的，
        // 若收尾抢在它前面执行，`cat` 会读到上一次运行留下的旧组号（pid 复用场景）。
        this.pgFile = if (this.shell.isBash && sessionNeedsPgFile()) {
            sessionPgFile(p.pid, BashSession.nextPgNonce())
        } else {
            ""
        }
        if (this.pgFile.size > 0) {
            try {
                p.stdInPipe.write("rm -f '${this.pgFile}'; echo $$ > '${this.pgFile}' 2>/dev/null\n".toArray())
                p.stdInPipe.flush()
            } catch (e: Exception) {
                this.pgFile = ""
            }
        }
        return p
    }

    private func killSession(): Unit {
        match (this.proc) {
            case Some(p) =>
                // **先杀进程树，再 terminate 本体**（2026-11-07 实测的卡死根因）。
                // 旧实现只 terminate 会话 bash，它正在跑的子命令（如 agent 自己写的
                // `find / -maxdepth 6 …`）会落成孤儿：
                //   ① 孤儿继续吃 CPU/磁盘——实测全盘扫描 644s 还在跑、累计 CPU 605s；
                //   ② **孤儿继承了 stdout 管道的写端 ⇒ 管道永不 EOF ⇒ 下面的 p.wait 永远等不到**，
                //      超时提示回不到模型，整轮 agent 就这么卡在一条工具调用里（用户看到「执行中 565s」）。
                // 顺序不能反：先杀树（子孙随之消失、写端关闭），wait 才可能及时返回。
                killProcessTree(p.pid, this.shell, this.pgFile)
                try {
                    p.terminate(force: true)
                } catch (e: Exception) {
                    ()
                }
                // terminate(force) 只发 SIGKILL——进程随即变僵尸，须 wait 才回收。
                // 带 5s 超时兜底（防极端情况 SIGKILL 未即时生效）；wait 成功后
                // 僵尸被回收，读线程随管道 EOF 自然结束，不再泄漏子进程。
                try {
                    let _ = p.wait(timeout: Duration.second * 5)
                    this.reapedCount += 1
                } catch (e: Exception) {
                    ()
                }
                this.proc = None
            case None => ()
        }
        // 清理放在 match **外面**：proc 已是 None（EOF 退出的会话再来 close / 重复 close）
        // 时同样要收掉临时文件。旧实现把 `rm -f` 埋在 killProcessTree 里，None 分支直接跳过。
        this.cleanupPgFile()
    }

    /**
     * 删掉本会话的 pid 文件（POSIX 没有文件，空转）。
     *
     * 收尾（killSession）与 EOF 退出（命令自己 exit / 会话崩溃）都要走这里。旧实现只在
     * killProcessTree 的收尾命令里 `rm -f`，于是「进程被结束但没走 killSession」的路径
     * 一律留垃圾：实测本机 /tmp 积了 8 个 cjh-sess-*.pid。
     */
    private func cleanupPgFile(): Unit {
        let f = this.pgFile
        this.pgFile = ""
        if (f.size == 0) {
            return
        }
        if (this.shell.isBash) {
            runBounded(this.shell.shellPath, ["-c", "rm -f '${f}'; exit 0"], Duration.second * 2)
        }
    }

    /** 下一次 pid 文件名用的熵（同一次运行内单调，且带启动毫秒） */
    private static func nextPgNonce(): Int64 {
        BashSession.pgSerial += 1
        return (DateTime.now() - BashSession.pgEpoch).toMilliseconds() * 1000 + BashSession.pgSerial
    }

    /**
     * 已回收的会话进程数（测试观测：killSession/close 必须 wait 回收僵尸）
     */
    public func testReapedCount(): Int64 { return this.reapedCount }

    /**
     * 读管道直到出现 marker（或 EOF），返回 marker 前内容。
     * 阻塞读——由独立线程承担，主线程轮询完成标志控制超时。
     *
     * UTF-8 安全解码（踩坑 §3.15）：旧实现逐字节 `String(Rune(byte))` 拼接，
     * 把中文 stdout 的每个 UTF-8 字节当成独立 Latin-1 码点（"读"=E8 AF BB →
     * "éè»"）——bash 输出中文全乱码。现累积字节，每轮在最后一个完整 UTF-8
     * 字符边界处整段 safeFromUtf8 解码；半截多字节字符留 pending 等下个块。
     * marker 为纯 ASCII（__CJH_END_N__），其字节必为 0x00-0x7F，永远落在已解码
     * 段（边界探测只可能把 ≥0x80 的多字节尾字节留 pending），搜索不受影响。
     */
    private static func readUntilMarker(input: InputStream, marker: String): (String, Bool) {
        var decoded = StringBuilder()
        var pending = ArrayList<Byte>(0)
        let buf = Array<Byte>(4096, repeat: 0)
        while (true) {
            let n = input.read(buf)
            if (n <= 0) {
                break  // EOF：会话进程退出（如 exit N）
            }
            for (i in 0..n) {
                pending.add(buf[i])
            }
            // 找最后一个完整 UTF-8 字符的边界：从末尾向前探测，遇到多字节
            // 起始字节且剩余字节不足其序列长度时，尾字节留 pending
            let total = pending.size
            var safeEnd = total
            var probe = total - 1
            while (probe >= 0 && probe >= total - 4) {
                let b = pending[probe]
                if (b >= 0x80u8) {
                    let cont = probe + 1 < total  // 仍有后续字节（当前块末尾）
                    var need: Int64 = 1
                    if ((b & 0xE0u8) == 0xC0u8) { need = 2 }
                    else if ((b & 0xF0u8) == 0xE0u8) { need = 3 }
                    else if ((b & 0xF8u8) == 0xF0u8) { need = 4 }
                    if (cont && total - probe < need) { safeEnd = probe }
                    break
                }
                probe -= 1
            }
            if (safeEnd > 0) {
                var part = Array<Byte>(safeEnd, repeat: 0)
                for (i in 0..safeEnd) {
                    part[i] = pending[i]
                }
                decoded.append(safeFromUtf8(part))
            }
            // pending 保留 [safeEnd, total) 的尾字节（半截多字节字符），整体替换
            var tail = ArrayList<Byte>(0)
            for (i in safeEnd..total) {
                tail.add(pending[i])
            }
            pending = tail
            let cur = decoded.toString()
            let idx = cur.indexOf(marker)
            if (idx.isSome()) {
                return (cur[0..idx.getOrThrow()], true)
            }
        }
        // EOF：flush 残留（容错替换非法尾部字节）
        if (pending.size > 0) {
            var rest = Array<Byte>(pending.size, repeat: 0)
            for (i in 0..pending.size) {
                rest[i] = pending[i]
            }
            decoded.append(safeFromUtf8(rest))
        }
        return (decoded.toString(), false)
    }

    /**
     * 解析输出：去掉完成标记，提取退出码行（__CJH_CODE_N__）。
     */
    private static func parseOutput(raw: String, marker: String): (Int64, String) {
        var body = raw
        let markerIdx = raw.indexOf(marker)
        if (markerIdx.isSome()) {
            body = raw[0..markerIdx.getOrThrow()]
        }
        let lines = body.split("\n", -1)
        var code: Int64 = 0
        var content = body
        var li = lines.size - 1
        while (li >= 0 && lines[li].size == 0) {
            li -= 1
        }
        if (li >= 0 && lines[li].startsWith("__CJH_CODE_") && lines[li].endsWith("__")) {
            let codeLine = lines[li]
            let numPart = codeLine[11..codeLine.size - 2]
            try {
                code = Int64.parse(numPart)
            } catch (e: Exception) {
                code = -1
            }
            // 按 codeLine 的实际起点裁，而不是 `body.size - codeLine.size`：
            // body 通常还带标记前的尾换行，按长度倒推会把 codeLine 的首字符
            // （`__CJH_CODE…` 的第一个 `_`）留在输出里。实测 `echo hello`
            // 返回 "hello\n_"，TUI 每条 bash 结果都多一个孤立下划线。
            match (body.lastIndexOf(codeLine)) {
                case Some(idx) =>
                    var contentEnd = idx
                    if (contentEnd > 0 && body[contentEnd - 1] == 10u8) {  // '\n'
                        contentEnd -= 1
                    }
                    content = body[0..contentEnd]
                case None => ()
            }
        }

        // PIPESTATUS 行紧挨在 CODE 行之前：先剥离，再决定是否提示。
        // 只在最终命令成功(code==0)时提示——最终命令失败时退出码已表达失败。
        let psPrefix = "__CJH_PS_"
        let contentLines = content.split("\n", -1)
        if (contentLines.size > 0) {
            let psLine = contentLines[contentLines.size - 1]
            if (psLine.startsWith(psPrefix) && psLine.endsWith("__") && psLine.size > psPrefix.size + 2) {
                let psText = psLine[psPrefix.size..psLine.size - 2]
                match (content.lastIndexOf(psLine)) {
                    case Some(idx) =>
                        var cut = idx
                        if (cut > 0 && content[cut - 1] == 10u8) {  // '\n'
                            cut -= 1
                        }
                        content = content[0..cut]
                    case None => ()
                }
                if (code == 0) {
                    let statuses = psText.split(" ", -1)
                    // 只有一个元素说明上次执行的不是管道（PIPESTATUS 可能残留
                    // while read 的 EOF 状态），此时 $?==0 就是真实结果，不提示。
                    if (statuses.size > 1) {
                        var failed = ArrayList<String>()
                        for (i in 0..statuses.size) {
                            if (statuses[i].size > 0 && statuses[i] != "0") {
                                failed.add("${i + 1}:${statuses[i]}")
                            }
                        }
                        if (failed.size > 0) {
                            if (content.size > 0) {
                                content += "\n"
                            }
                            content += "ERROR_CODE: pipeline_stage_failed\n" +
                                "⚠ pipeline stage(s) failed while the final command exited 0 " +
                                "(PIPESTATUS: ${psText}). The result may be incomplete; " +
                                "use `set -o pipefail` or inspect each stage."
                        }
                    }
                }
            }
        }
        return (code, content)
    }
}

/**
 * 有界执行一条收尾命令：最多等 `timeout`，超时就强杀并返回。
 *
 * 为什么不用 `executeWithOutput`：它内部的 `wait()` 没有超时。收尾命令本身是
 * 外部 shell（Windows 的 Git Bash / taskkill）时，一旦那个 shell 起不来/卡住，
 * `killSession` 就永远回不来——**超时提示也回不到模型**。实测 Wine 里
 * Cygwin 版 Git Bash 卡在启动（`Couldn't compute FAST_CWD pointer`），
 * bash 工具设定 10s 超时，整条命令却挂到 120s 被外层杀掉。
 * 收尾必须自己有时间上限，宁可漏杀也不能把 agent 循环拖死。
 */
func runBounded(exe: String, args: Array<String>, timeout: Duration): Unit {
    try {
        let p = launch(exe, args, stdIn: Pipe, stdOut: Pipe, stdErr: Pipe)
        try {
            let _ = p.wait(timeout: timeout)
        } catch (e: Exception) {
            try {
                p.terminate(force: true)
            } catch (e2: Exception) {
                ()
            }
            try {
                let _ = p.wait(timeout: Duration.second * 1)
            } catch (e3: Exception) {
                ()
            }
        }
    } catch (e: Exception) {
        // 命令不存在/无法启动：收尾尽力而为，绝不向外抛
        ()
    }
}

/**
 * 杀掉会话 bash **整个进程组**（会话本体 + 它正在跑的子命令及其子孙）。
 *
 * 为什么要连子孙一起杀（而不是只 terminate 会话本体）：
 * 会话里跑的是 `{ <cmd> } 2>&1`，`<cmd>` 只要不是内建命令就是 bash 的**子进程**。
 * 它继承了 stdout 管道的写端；只杀 bash 会把它落成孤儿，管道因此永不 EOF，
 * 随后 `SubProcess.wait()` 就再也返回不了——超时提示回不到模型，整轮 agent 卡死
 * （2026-11-07 灵渠实测：`find /` 全盘扫描把工具调用挂死 644s+，杀掉孤儿后 3s 内恢复）。
 *
 * Windows 上三条"想当然"的路**逐条实测都不通**（2026-11-07）：
 *   ① `taskkill /T /F /PID <pid>`：只收掉 Git 的 `bash.exe` **启动器**，真正干活的
 *      `/usr/bin/bash` 与 `find.exe` 照样活着（`terminate` 已报 pid 不存在，find 仍在）；
 *   ② 按 MSYS PPID 递归：干活的 bash 被 re-parent 成 PPID=1，从启动器连不过去
 *      （`ps -W` 实测：启动器 `4203880 0 0 9576` 与 worker `12279 1 12279 8940` 无父子关系）；
 *   ③ 按 Windows 原生父链递归：中间那层也已消失（实测 `find.exe` 的 ppid 查出来是 GONE）。
 *
 * 唯一可靠的线索是 **worker bash 的 PGID 等于它自己的 MSYS pid**，`find`/`head` 都在这个组里。
 * 所以 Windows 侧会话启动时让 bash 自己把 `$$` 写进临时文件（见 `ensureStarted`），
 * 收尾时 `kill -9 -$(cat <pidfile>)` 整组收掉——实测 `find-alive=0`，比 /T 干净。
 * `taskkill /T` 留作兜底：非 bash 模式或临时文件没写上时至少收掉启动器本体。
 *
 * POSIX 侧不需要这个文件：setsid 之后会话 shell 本身就是进程组组长，组号 == `p.pid`，
 * 直接 `kill -9 -<pid>` 即可（见 POSIX 分支）。
 *
 * 删除临时文件**不在这里做**：统一由 `BashSession.cleanupPgFile` 收口——EOF 退出、
 * `proc` 已是 None、重复 close 这些不走 killProcessTree 的路径也要清，否则只增不减。
 *
 * 失败一律吞掉：清理是尽力而为，绝不能让收尾路径自己抛异常把工具调用搞崩。
 */
@When[os == "Windows"]
func killProcessTree(pid: Int64, shell: ShellProvider, pgFile: String): Unit {
    if (pid <= 0) {
        return
    }
    if (shell.isBash && pgFile.size > 0) {
        // `-$(cat …)` 展开成 `-<pgid>`：负号表示"发给整个进程组"
        // 不在这里 `rm -f`：临时文件统一由 BashSession.cleanupPgFile 收口，
        // 否则 EOF 退出、proc 已是 None 的路径漏清，/tmp 里的文件只增不减。
        runBounded(shell.shellPath,
            ["-c", "kill -9 -$(cat '${pgFile}' 2>/dev/null) 2>/dev/null; exit 0"],
            Duration.second * 2)
    }
    runBounded("taskkill", ["/T", "/F", "/PID", "${pid}"], Duration.second * 2)
}

/** 见 Windows 版说明（同上，POSIX 分支） */
@When[os != "Windows"]
func killProcessTree(pid: Int64, shell: ShellProvider, pgFile: String): Unit {
    if (pid <= 0) {
        return
    }
    let bin = if (shell.isBash) {
        shell.shellPath
    } else {
        "/bin/bash"
    }
    // POSIX 不再依赖 pid 文件：setsid（见 launchCommand）让会话 shell 成为进程组组长，
    // 组号就等于它的 pid，`kill -9 -<pid>` 直接命中整组。少一次文件读取，也就少了
    // 「echo $$ 还没执行就到收尾 → 读到上一个会话的旧 pgid → 误杀无关进程组」的窗口。
    // 参数留着只为与 Windows 版同签名。无 setsid 的环境里 pid 不是组长，kill 报 ESRCH
    // （被 2>/dev/null 吞掉），收尾退回 killSession 里的 terminate —— 不误伤，与修复前一致。
    let _ = pgFile
    runBounded(bin, ["-c", "kill -9 -${pid} 2>/dev/null; exit 0"], Duration.second * 2)
}

/**
 * 会话 shell 的启动命令（POSIX）。
 *
 * **非交互 bash 不自建进程组**：stdin 是管道（非 tty）⇒ 没有 job control ⇒ 不调用
 * setpgid，直接从父进程继承进程组。实测 `bash -c 'echo $$; ps -o pgid= -p $$'`
 * 得到 `pid=1078138 pgid=1078137`（跟着 cjh 自己的组走），此时 `kill -9 -<pid>`
 * 只报 `No such process`——整组收尾等于空转，孤儿子命令照样活着吃 CPU。
 * （`set -m` 也无效，实测 pid 仍 ≠ pgid。）
 *
 * 用 setsid 包一层：它 exec 会话 shell，pid 不变，但新会话里该进程是组长
 * （实测 `setsid bash -c …` → `pid=1078932 pgid=1078932`），
 * 收尾的 `kill -9 -<pid>` 才真正命中整组（POSIX 不需要 pid 文件，见 killProcessTree）。
 *
 * 系统没有 setsid 时退回原样启动：组杀失效但不误伤，行为等同修复前。
 */
@When[os != "Windows"]
func launchCommand(shellPath: String): (String, Array<String>) {
    for (candidate in ["/usr/bin/setsid", "/bin/setsid"]) {
        if (exists(candidate)) {
            var args = Array<String>(1, repeat: "")
            args[0] = shellPath
            return (candidate, args)
        }
    }
    return (shellPath, Array<String>(0, repeat: ""))
}

/** Windows 侧不需要 setsid：MSYS 的 worker bash 天然自成进程组（pgid == 自身 pid） */
@When[os == "Windows"]
func launchCommand(shellPath: String): (String, Array<String>) {
    return (shellPath, Array<String>(0, repeat: ""))
}

/**
 * 会话进程组 pid 文件的路径（**仅 Windows 使用**，POSIX 不落文件）。
 *
 * 名字 = 启动器 pid + 熵。pid 保证跨会话不撞；熵挡住「pid 被复用、撞上历史同名文件」——
 * 旧名字只有 pid，一旦复用就可能读到上一个会话的旧 pgid，`kill -9 -<旧组>` 会打到
 * 无关进程组上。目录仍用 /tmp：MSYS 的 /tmp 就是当前用户的临时目录（%TEMP%），本身
 * 私有；再套一层子目录只多一个 mkdir 失败点，失败即等于没有文件、组杀退化。
 */
public func sessionPgFile(launcherPid: Int64, nonce: Int64): String {
    return "/tmp/cjh-sess-${launcherPid}-${nonce}.pid"
}

/** 是否需要「会话自报 $$ 到文件」这套机制：只有 Windows 需要（见 pgFile 字段注释） */
@When[os == "Windows"]
func sessionNeedsPgFile(): Bool {
    return true
}

@When[os != "Windows"]
func sessionNeedsPgFile(): Bool {
    return false
}

/**
 * 读线程共享状态（仓颉 lambda 捕获可变局部限制 → 类实例 + Mutex）
 */
class SessionReadState {
    public let lock: Mutex = Mutex()
    public var done: Bool = false
    public var foundMarker: Bool = false
    public var output: String = ""
    // issue #22：独立 deadline 线程置位，不依赖主线程调度（线程池 starvation 时
    // 主线程的 sleep 会被延迟，超时判定被饿住）。读线程与主线程都查这个标志。
    public var deadlineHit: Bool = false
}
