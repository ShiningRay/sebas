// M9.1-WP2（#678）证据探针：验证 panel 骨架的退避、SSE 分帧与重连对账，不依赖浏览器。
// 用法：node tools/web_console_reconnect_probe.mjs
import { backoffDelay, parseSseChunk, ReconnectSkeleton } from "../src/admin/web/static/app.js";

const lines = [];
const log = (line) => { lines.push(line); console.log(line); };
const assert = (condition, message) => { if (!condition) { console.error(`FAIL ${message}`); process.exitCode = 1; } };

// 1. 指数退避：1s/2s/4s/8s/16s，封顶 30s。
const delays = [0, 1, 2, 3, 4, 5, 6].map((attempt) => backoffDelay(attempt));
assert(JSON.stringify(delays) === JSON.stringify([1000, 2000, 4000, 8000, 16000, 30000, 30000]), `backoff schedule ${delays}`);
log(`[probe] backoff schedule = ${delays.join(", ")}ms`);

// 2. SSE 分帧：一次读只到半个事件，下一次读完；不得丢事件也不得重复。
const first = parseSseChunk('data: {"type":"session.touch","cursor":43}\n\ndata: {"type":"session.touch"');
assert(first.events.length === 1 && first.events[0].includes("43"), "first chunk yields exactly one event");
const second = parseSseChunk(first.rest + ',"cursor":44}\n\n');
assert(second.events.length === 1 && second.rest === "", "second chunk completes the buffered event");
log(`[probe] sse frames = ${first.events.length}+${second.events.length}, leftover=${JSON.stringify(second.rest)}`);

// 3. 断线→重连→对账：退避递增，重连后按 after_cursor 对账一次，游标连续无缺口。
const applied = [];
const skeleton = new ReconnectSkeleton({
  log,
  sleep: async () => {},
  reconcile: async ({ afterCursor, reconciledOnce }) => {
    assert(reconciledOnce === true, "reconcile runs after reconnect");
    for (const cursor of [afterCursor + 1, afterCursor + 2, afterCursor + 3]) applied.push(cursor);
    return { ok: true, appended: 3, cursor: applied.at(-1) };
  },
});

const delay1 = await skeleton.onDisconnect();
const delay2 = await skeleton.onDisconnect();
assert(delay1 === 1000 && delay2 === 2000, "backoff increases while disconnected");

const result = await skeleton.onReconnect(42);
assert(result.cursor === 45, `cursor catch-up ${result.cursor}`);
assert(JSON.stringify(applied) === JSON.stringify([43, 44, 45]), "no gap: 42 → 43,44,45");
assert(skeleton.attempt === 0, "attempt resets after reconnect");
log(`[probe] reconciled cursors = ${applied.join(" → ")}, ok=${result.ok}`);

// 4. 归档会话只能整份回放：骨架不接受 after_cursor 时走全量分支（服务端 400 文案）。
const archived = await skeleton.onReconnect(null);
assert(archived.ok === true, "archived replay still reconciles once");

