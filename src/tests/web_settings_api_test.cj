package cjh.tests

import stdx.encoding.json.*
import cjh.web.*

/**
 * /api/settings 键校验与会话健康标记的纯函数回归（issue #18 / #19）。
 *
 * - issue #18：POST /api/settings 原先对未知键静默 ok（web.keep_running_on_disconnect
 *   因此无法通过 API 打开，改了也不报错）。现在未知键返回列表，由调用方显式拒绝。
 * - issue #19：断线/被打断 ≠ 损坏。defects 全部是 repairHistory 可自动修复的形态，
 *   会话可照常恢复——对外用 interrupted 表达，corrupted 不再误标。
 */
@Test
public class WebSettingsApiTest {

    @TestCase
    public func testKnownKeysProduceNoUnknown(): Unit {
        var body = JsonObject()
        body.put("maxIterations", JsonInt(200))
        body.put("webKeepRunningOnDisconnect", JsonBool(true))
        @Assert(settingsUnknownKeys(body).size, 0)
    }

    @TestCase
    public func testUnknownKeysAreReported(): Unit {
        var body = JsonObject()
        body.put("maxIterations", JsonInt(200))
        body.put("webKeepRunningOnDisconnect", JsonBool(true))
        // 两种历史写法（驼峰/蛇形）都曾被静默忽略，这里确认会被点名
        body.put("web_keep_running_on_disconnect", JsonBool(true))
        let unknown = settingsUnknownKeys(body)
        @Assert(unknown.size, 1)
        @Assert(unknown[0], "web_keep_running_on_disconnect")
    }

    @TestCase
    public func testMcpServersIsAcceptedKey(): Unit {
        // mcpServers 在 applySettingsUpdate 之外单独处理，不算未知键
        var body = JsonObject()
        body.put("mcpServers", JsonArray())
        @Assert(settingsUnknownKeys(body).size, 0)
    }

    @TestCase
    public func testHealthySessionHealth(): Unit {
        let h = sessionHealthJson(0)
        @Assert(h.get("corrupted").getOrThrow().asBool().getValue(), false)
        @Assert(h.get("interrupted").getOrThrow().asBool().getValue(), false)
        @Assert(h.get("defects").getOrThrow().asInt().getValue(), 0)
    }

    @TestCase
    public func testInterruptedSessionIsNotCorrupted(): Unit {
        // 被打断留下的 2 处残缺：interrupted=true 且可恢复，corrupted 不再误标
        let h = sessionHealthJson(2)
        @Assert(h.get("corrupted").getOrThrow().asBool().getValue(), false)
        @Assert(h.get("interrupted").getOrThrow().asBool().getValue(), true)
        @Assert(h.get("defects").getOrThrow().asInt().getValue(), 2)
    }
}
