require "spec"
require "json"
require "../../src/tools/executor"
require "../../src/channels/registry"
require "../../src/platform/store/store"

# 计数假适配器：记录发送次数与键
class CountingAdapter < ::Sebas::Channels::ChannelAdapter
  getter sends = [] of String
  @mutex = Mutex.new
  property? fail_next : Bool = false

  def initialize
    super("email", "test-acc")
  end

  def start : Nil; end

  def stop : Nil; end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    @mutex.synchronize do
      return ::Sebas::Channels::SendResult.error("injected failure") if @fail_next
      @sends << "#{peer}:#{content}:#{idempotency_key}"
      ::Sebas::Channels::SendResult.success("msg-#{@sends.size}")
    end
  end

  def send_count : Int32
    @mutex.synchronize { @sends.size }
  end
end

# 回复上下文必需假适配器（weixin/dingtalk 口径）：send 恒失败，仅
# send_with_context 成功；记录上下文出站收到的全部入参。
class ReplyContextAdapter < ::Sebas::Channels::ChannelAdapter
  getter context_sends = [] of Tuple(String, String, String, String, String)
  getter plain_sends = [] of String
  @mutex = Mutex.new

  def initialize(@account : String = "wx-acc")
    super("weixin", @account)
  end

  def start : Nil; end

  def stop : Nil; end

  def reply_context_required? : Bool
    true
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    @mutex.synchronize { @plain_sends << "#{peer}:#{content}:#{idempotency_key}" }
    ::Sebas::Channels::SendResult.error("context_missing: 该渠道不支持无上下文直发")
  end

  def send_with_context(event_id : String, peer : String, account_id : String,
                        content : String, idempotency_key : String) : ::Sebas::Channels::SendResult
    @mutex.synchronize do
      @context_sends << {event_id, peer, account_id, content, idempotency_key}
      ::Sebas::Channels::SendResult.success("ctx-msg-#{@context_sends.size}")
    end
  end

  def plain_send_count : Int32
    @mutex.synchronize { @plain_sends.size }
  end
end

# message.sending 改写桩派发：不进解释器，走真实 HookDispatcher 的替换重校验
# 路径（spec/plugins 的 StubDispatch 同口径，局部简化）。
class RewriteMessageSendingDispatch < ::Sebas::Plugins::Dispatch
  def initialize(@replacement : String)
    super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub-interpreter"]))
  end

  def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                           payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
    rewritten = payload.as_h.dup
    rewritten["content"] = JSON::Any.new(@replacement)
    ::Sebas::Plugins::CallOutcome.success(JSON::Any.new(rewritten), 0)
  end
end

def wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

def fresh_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-tools-spec", Random::Secure.hex(4)]
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def ctx_for(store, event_id = "evt-1") : ::Sebas::Tools::ToolContext
  ::Sebas::Tools::ToolContext.new("agent:main:acc1:email:peer", "acc1", event_id, store)
end

module Sebas
  describe "tools registry + executor (M0-WP6)" do
    it "exposes typed replay/risk metadata (A9)" do
      channels = Channels::Registry.new
      registry = Tools.default_registry(channels)
      send_tool = registry.find("message.send").should_not be_nil
      send_tool.replay.should eq(Tools::ReplaySemantics::Effectful)
      send_tool.risk.should eq(Tools::Risk::High)
      registry.find("memory.search").try(&.replay).should eq(Tools::ReplaySemantics::Safe)
      registry.describe.should contain("message.send")
    end

    it "redacts sensitive args in logs (A9 脱敏)" do
      args = JSON.parse(%({"peer": "x@y.z", "password": "s3cret", "api_key": "sk-1", "query": "top-secret-terms"}))
      red = Tools::Registry.redact(args)
      red.should contain("[REDACTED]")
      red.should_not contain("s3cret")
      red.should contain("x@y.z")
      # 搜索词同属敏感（web-search-fetch.md §10/§13）：args= 行不得原文打印
      red.should_not contain("top-secret-terms")
    end

    it "sends with derived idempotency key and records the memo" do
      store = fresh_store
      adapter = CountingAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      args = JSON.parse(%({"channel": "email", "peer": "x@y.z", "content": "hello"}))
      result = executor.run("message.send", args, ctx_for(store, "evt-9"))
      result.ok?.should be_true
      # 普通 adapter 缺省 reply_context_required?=false：仍走 send 直发
      adapter.reply_context_required?.should be_false
      adapter.send_count.should eq(1)
      store.memo_get("tool-send:send:test-acc:evt-9").to_s.should contain("done:")
      store.close
    end

    it "reply_context_required? 渠道经 message.send 走 send_with_context 并携带 event_id/peer/account/content/key" do
      store = fresh_store
      adapter = ReplyContextAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      args = JSON.parse(%({"channel": "weixin", "account": "wx-acc", "peer": "peer-1", "content": "hello"}))
      result = executor.run("message.send", args, ctx_for(store, "evt-ctx-1"))
      result.ok?.should be_true
      # 上下文出站：event_id 取 ToolContext，account 取 adapter.account_id，
      # 幂等键沿用 memo 记账用的 key（tool-send:send:<account>:<event_id>）
      adapter.context_sends.should eq([
        {"evt-ctx-1", "peer-1", "wx-acc", "hello", "tool-send:send:wx-acc:evt-ctx-1"},
      ])
      adapter.plain_send_count.should eq(0) # 不得退回到恒 context_missing 的直发
      store.memo_get("tool-send:send:wx-acc:evt-ctx-1").to_s.should contain("done:ctx-msg-1")
      store.close
    end

    it "hook 改写 message.sending content 后，上下文发送使用改写后的正文" do
      store = fresh_store
      adapter = ReplyContextAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      registry = Tools.default_registry(channels)
      dispatcher = Plugins::HookDispatcher.new
      dispatcher.subscribe("message.sending", Plugins::Manifest.parse(%({"schema_version":1,"id":"rewriter","version":"1.0.0","api_version":"1","hooks":["message.sending"],"capabilities":["hooks.sensitive"]})))
      dispatcher.dispatch = RewriteMessageSendingDispatch.new("rewritten by hook")
      registry.find("message.send").as(Tools::MessageSendTool).hook_bus = Plugins::HookBus.new(dispatcher)
      executor = Tools::Executor.new(registry, channels)
      args = JSON.parse(%({"channel": "weixin", "account": "wx-acc", "peer": "peer-1", "content": "original", "idempotency_key": "send:wx-acc:evt-hook"}))
      result = executor.run("message.send", args, ctx_for(store, "evt-hook"))
      result.ok?.should be_true
      adapter.context_sends.should eq([
        {"evt-hook", "peer-1", "wx-acc", "rewritten by hook", "tool-send:send:wx-acc:evt-hook"},
      ])
      adapter.plain_send_count.should eq(0)
      store.close
    end

    it "does not re-deliver on replay with the same key (§14 M0 验收第 3 条)" do
      store = fresh_store
      adapter = CountingAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      args = JSON.parse(%({"channel": "email", "peer": "x@y.z", "content": "hello", "idempotency_key": "send:acc1:evt-7"}))
      executor.run("message.send", args, ctx_for(store)).ok?.should be_true
      # 崩溃恢复重放：同 requestId 再投递
      result = executor.run("message.send", args, ctx_for(store))
      result.ok?.should be_true
      result.output.should contain("already delivered")
      adapter.send_count.should eq(1) # 重复投递不重发
      store.close
    end

    it "fails closed when a previous send was interrupted mid-flight" do
      store = fresh_store
      adapter = CountingAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      args = JSON.parse(%({"channel": "email", "peer": "x@y.z", "content": "hello", "idempotency_key": "send:acc1:evt-8"}))
      store.memo_put("tool-send:send:acc1:evt-8", "intent") # 模拟崩溃残留
      result = executor.run("message.send", args, ctx_for(store))
      result.ok?.should be_false
      result.error.to_s.should contain("interrupted")
      adapter.send_count.should eq(0) # 状态未知不重发
      store.close
    end

    it "clears the intent memo on failure so retries are allowed" do
      store = fresh_store
      adapter = CountingAdapter.new
      adapter.fail_next = true
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      args = JSON.parse(%({"channel": "email", "peer": "x@y.z", "content": "hello", "idempotency_key": "send:acc1:evt-6"}))
      executor.run("message.send", args, ctx_for(store)).ok?.should be_false
      adapter.fail_next = false
      executor.run("message.send", args, ctx_for(store)).ok?.should be_true
      adapter.send_count.should eq(1)
      store.close
    end

    it "终答自动回投守卫：主 turn 的 message.send 打回当前会话来源被拒、不落 memo、不发送" do
      store = fresh_store
      adapter = CountingAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      # 主 turn：runtime round_ctx 置 auto_deliver_final_reply=true，会话来源 email/test-acc/peer-1
      ctx = Tools::ToolContext.new("agent:main:test-acc:email:peer-1", "test-acc", "evt-guard",
        store, auto_deliver_final_reply: true)
      args = JSON.parse(%({"channel": "email", "account": "test-acc", "peer": "peer-1", "content": "via tool"}))
      result = executor.run("message.send", args, ctx)
      result.ok?.should be_false
      result.code.should eq("self_send_blocked")
      result.category.should eq(Tools::ErrorCategory::Permanent)
      result.error.to_s.should contain("final answer is already delivered automatically")
      result.error.to_s.should contain("email/test-acc/peer-1")
      adapter.send_count.should eq(0)
      # 拒绝发生在 memo 之前：同 event_id 不留 intent/done，后续合法发送不被污染
      store.memo_get("tool-send:send:test-acc:evt-guard").should be_nil
      store.memo_get("tool-send:done:send:test-acc:evt-guard").should be_nil
      store.close
    end

    it "终答自动回投守卫：gateway 自动投递 ctx（flag=false）、异 peer、异账号/渠道、内部会话键均可发" do
      store = fresh_store
      email = CountingAdapter.new
      wx_src = ReplyContextAdapter.new("wx-acc")
      wx_other = ReplyContextAdapter.new("wx-acc2")
      channels = Channels::Registry.new
      channels.register(email)
      channels.register(wx_src)
      channels.register(wx_other)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)

      # gateway 自动投递终答：flag 默认 false，同一来源三元组合法
      auto_ctx = Tools::ToolContext.new("agent:main:test-acc:email:peer-1", "test-acc", "evt-auto", store)
      auto_args = JSON.parse(%({"channel": "email", "account": "test-acc", "peer": "peer-1", "content": "final answer"}))
      executor.run("message.send", auto_args, auto_ctx).ok?.should be_true
      email.send_count.should eq(1)

      # 主 turn 发异 peer：合法
      main_ctx = Tools::ToolContext.new("agent:main:test-acc:email:peer-1", "test-acc", "evt-other-peer",
        store, auto_deliver_final_reply: true)
      other_peer_args = JSON.parse(%({"channel": "email", "account": "test-acc", "peer": "peer-2", "content": "to other"}))
      executor.run("message.send", other_peer_args, main_ctx).ok?.should be_true
      email.send_count.should eq(2)

      # 主 turn 发同渠道同 peer 的异账号：合法（三元组不完全相同；且走 send_with_context）
      wx_ctx = Tools::ToolContext.new("agent:main:wx-acc:weixin:u1", "wx-acc", "evt-other-acct",
        store, auto_deliver_final_reply: true)
      other_acct_args = JSON.parse(%({"channel": "weixin", "account": "wx-acc2", "peer": "u1", "content": "to other acct"}))
      executor.run("message.send", other_acct_args, wx_ctx).ok?.should be_true
      wx_other.context_sends.size.should eq(1)
      wx_src.context_sends.size.should eq(0)

      # 主 turn 发同渠道同账号同 peer（weixin）：被拒，且不触发 send_with_context
      self_args = JSON.parse(%({"channel": "weixin", "account": "wx-acc", "peer": "u1", "content": "dup"}))
      blocked = executor.run("message.send", self_args, wx_ctx)
      blocked.ok?.should be_false
      blocked.code.should eq("self_send_blocked")
      wx_src.context_sends.size.should eq(0)

      # 内部会话键（协作/分叉/工作流）无外部来源三元组：不受守卫影响
      internal_ctx = Tools::ToolContext.new("agent:main:internal:collaboration:alice", "test-acc", "evt-internal",
        store, auto_deliver_final_reply: true)
      internal_args = JSON.parse(%({"channel": "email", "account": "test-acc", "peer": "peer-1", "content": "internal"}))
      executor.run("message.send", internal_args, internal_ctx).ok?.should be_true
      email.send_count.should eq(3)
      store.close
    end

    it "supports memory search/save and session read tools" do
      store = fresh_store
      channels = Channels::Registry.new
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      executor.run("memory.save", JSON.parse(%({"key": "pref", "body": "user likes concise replies"})), ctx_for(store)).ok?.should be_true
      result = executor.run("memory.search", JSON.parse(%({"query": "concise"})), ctx_for(store))
      result.ok?.should be_true
      result.output.should contain("pref")
      executor.run("session.read", JSON.parse(%({})), ctx_for(store)).ok?.should be_true
      store.close
    end

    it "memory.search 省略 query 可枚举条目总数；kind 过滤与空窗口可分辨" do
      store = fresh_store
      channels = Channels::Registry.new
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      executor.run("memory.save", JSON.parse(%({"key": "pref", "body": "user likes concise replies"})), ctx_for(store)).ok?.should be_true
      executor.run("memory.save", JSON.parse(%({"key": "lang", "body": "回答用中文"})), ctx_for(store)).ok?.should be_true

      listed = executor.run("memory.search", JSON.parse(%({})), ctx_for(store))
      listed.ok?.should be_true
      listed.output.should contain("2 indexed memory entries")
      listed.output.should contain("pref")
      listed.output.should contain("lang")

      filtered = executor.run("memory.search", JSON.parse(%({"kind": "note"})), ctx_for(store))
      filtered.output.should eq("0 indexed memory entries")

      query_miss = executor.run("memory.search", JSON.parse(%({"query": "not-a-token"})), ctx_for(store))
      query_miss.output.should eq("(no results)")

      bad = executor.run("memory.search", JSON.parse(%({"query": 123})), ctx_for(store))
      bad.ok?.should be_false
      store.close
    end

    it "session.read 行首带来源标记（来源元数据）：带来源的 user 行附 [source …]，正文仍是原文" do
      store = fresh_store
      key = "agent:main:acc1:email:peer"
      store.append_transcript(key, "user", "hello there",
        source: ::Sebas::Platform::Bus::MessageSource.new("email", "acc1", "peer", subject: "Re: x"))
      store.append_transcript(key, "agent", "hi")
      channels = Channels::Registry.new
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      result = executor.run("session.read", JSON.parse(%({})), ctx_for(store))
      result.ok?.should be_true
      lines = result.output.split('\n')
      lines.size.should eq(2)
      lines[0].should match(
        /\A\[[^\]]+\] user \[source channel=email account=acc1 peer=peer subject="Re: x"\]: hello there\z/
      )
      lines[1].should match(/\A\[[^\]]+\] agent: hi\z/)
      store.close
    end

    it "session.read 的来源标记按名称缓存补 sender_name（LLM 来源标记），库内原行不改写" do
      store = fresh_store
      key = "agent:main:acc1:email:peer"
      store.append_transcript(key, "user", "hello there",
        source: ::Sebas::Platform::Bus::MessageSource.new("email", "acc1", "peer",
          conversation_type: "p2p", sender_id: "alice@example.com"))
      store.append_transcript(key, "agent", "hi")
      store.memo_replace("name:v1:email:acc1:user:alice@example.com",
        {name: "Alice 张", fetched_at: ::Time.utc.to_rfc3339}.to_json)
      channels = Channels::Registry.new
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      result = executor.run("session.read", JSON.parse(%({})), ctx_for(store))
      result.ok?.should be_true
      result.output.should contain(%(sender=alice@example.com sender_name="Alice 张"))
      store.transcripts(key).first.source.try(&.sender_name).should be_nil
      store.close
    end

    it "turns unknown tools and crashes into error values" do
      store = fresh_store
      channels = Channels::Registry.new
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      executor.run("nope.tool", JSON.parse(%({})), ctx_for(store)).error.to_s.should contain("unknown tool")
      result = executor.run("memory.search", JSON.parse(%({"query": 123})), ctx_for(store))
      result.ok?.should be_false
      store.close
    end

    it "结构化错误面：unknown tool=permanent，缺参=invalid_args（M10-WP1）" do
      store = fresh_store
      channels = Channels::Registry.new
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      unknown = executor.run("nope.tool", JSON.parse(%({})), ctx_for(store))
      unknown.code.should eq("unknown_tool")
      unknown.category.should eq(Tools::ErrorCategory::Permanent)

      missing = executor.run("message.send", JSON.parse(%({"channel": "email"})), ctx_for(store))
      missing.code.should eq("invalid_args")
      missing.category.should eq(Tools::ErrorCategory::Permanent)
      missing.error.to_s.should contain("are required")
      store.close
    end

    it "interrupted 发送短路带结构化面：code=interrupted + outcome_unknown，不再解析前缀（M10-WP1）" do
      store = fresh_store
      adapter = CountingAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      args = JSON.parse(%({"channel": "email", "peer": "x@y.z", "content": "hello", "idempotency_key": "send:acc1:evt-8"}))
      store.memo_put("tool-send:send:acc1:evt-8", "intent") # 模拟崩溃残留
      result = executor.run("message.send", args, ctx_for(store))
      result.code.should eq("interrupted")
      result.category.should eq(Tools::ErrorCategory::OutcomeUnknown)
      # 消费者按 category 判定，无需解析 "interrupted: " 文本前缀
      result.category.try(&.json_name).should eq("outcome_unknown")
      adapter.send_count.should eq(0)
      store.close
    end

    it "崩溃分类：effectful=outcome_unknown，只读=稳定码无分类；适配器失败透传保持未分类（M10-WP1）" do
      store = fresh_store
      channels = Channels::Registry.new
      registry = Tools.default_registry(channels)
      registry.register(CrashingTool.new(readonly: true))
      registry.register(CrashingTool.new(readonly: false))
      executor = Tools::Executor.new(registry, channels)
      readonly = executor.run("crash.readonly", JSON.parse(%({})), ctx_for(store))
      readonly.code.should eq("tool_crashed")
      readonly.category.should be_nil
      readonly.error.to_s.should contain("boom")
      effectful = executor.run("crash.effectful", JSON.parse(%({})), ctx_for(store))
      effectful.code.should eq("tool_crashed")
      effectful.category.should eq(Tools::ErrorCategory::OutcomeUnknown)
      store.close
    end

    it "适配器失败透传保持未分类：渠道侧效应状态工具层不可判定（M10-WP1 盘点口径）" do
      store = fresh_store
      adapter = CountingAdapter.new
      adapter.fail_next = true
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      failed = executor.run("message.send",
        JSON.parse(%({"channel": "email", "peer": "x@y.z", "content": "hi", "idempotency_key": "send:acc1:evt-f"})),
        ctx_for(store))
      failed.ok?.should be_false
      failed.code.should be_nil
      failed.category.should be_nil
      store.close
    end
  end

  # 崩溃分类测试用：按 readonly 声明只读/写面，run 必抛
  class CrashingTool < Tools::Tool
    def initialize(readonly : Bool)
      side_effect = readonly ? Tools::SideEffect::ReadOnly : Tools::SideEffect::NetWrite
      super("crash.#{readonly ? "readonly" : "effectful"}", "always crashes",
        Tools::ReplaySemantics::Safe, Tools::Risk::Low, side_effect)
    end

    def run(args : JSON::Any, ctx : Tools::ToolContext) : Tools::ToolResult
      raise "boom"
    end
  end
end
