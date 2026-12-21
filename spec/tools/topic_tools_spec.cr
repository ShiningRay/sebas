require "spec"
require "file_utils"
require "json"
require "../../src/tools/executor"
require "../../src/channels/registry"
require "../../src/platform/store/store"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层；
# 命名加 w4_ 前缀，避免与同进程其他 spec 文件的顶层助手重名）
def w4_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-topic-tools-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def w4_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def w4_ctx(store : ::Sebas::Platform::Store::Store,
           key : String = "agent:main:acc1:email:peer") : ::Sebas::Tools::ToolContext
  ::Sebas::Tools::ToolContext.new(key, "acc1", "evt-w4", store)
end

# 造会话行（等同 admission touch 的 upsert，不触发话题段唤醒）
def w4_insert_session(store : ::Sebas::Platform::Store::Store, key : String,
                      kind : String = "user") : Nil
  now = ::Time.utc.to_rfc3339(fraction_digits: 9)
  store.db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', ?, NULL, 'active', ?, ?) ON CONFLICT(session_key) DO NOTHING",
    key, kind, now, now)
end

# 造 n 个 sealed 段（每段 rows_per_segment 条原文，摘要/主题/未决可断言），
# 可选再造一个 open 段（open_rows 条原文）。段序号从 1 递增。
def w4_seed(store : ::Sebas::Platform::Store::Store, key : String, sealed_count : Int32,
            rows_per_segment : Int32 = 2, open_rows : Int32 = 0) : Nil
  w4_insert_session(store, key)
  sealed_count.times do |i|
    w4_unwrap(store.ensure_open_topic_segment(key))
    rows_per_segment.times { |j| store.append_transcript(key, "user", "seg#{i + 1}-row#{j + 1}") }
    store.seal_topic_segment(key, w4_unwrap(store.last_transcript_id(key)),
      ::Sebas::Platform::Store::TopicSegmentSummary.new("段#{i + 1} 摘要", 10, "主题#{i + 1}", i.even?))
  end
  if open_rows.positive?
    w4_unwrap(store.ensure_open_topic_segment(key))
    open_rows.times { |j| store.append_transcript(key, "user", "open-row#{j + 1}") }
  end
end

def w4_pos(text : String, needle : String, file = __FILE__, line = __LINE__) : Int32
  pos = text.index(needle)
  raise ::Spec::AssertionFailed.new("missing #{needle.inspect}", file, line) if pos.nil?
  pos
end

module Sebas
  describe "话题段取回工具（M4x-TopicSeg-WP4 #542，契约 topic-segment-compaction.md §6）" do
    it "session.topics：sealed 段列表 seq 倒序、limit 截断、段标识与摘要/未决标注、越权拒绝" do
      store = w4_store
      begin
        key = "agent:main:acc1:email:topics"
        w4_seed(store, key, sealed_count: 3, open_rows: 1)
        ctx = w4_ctx(store, key)
        tool = Tools::SessionTopicsTool.new

        full = tool.run(JSON.parse("{}"), ctx)
        full.ok?.should be_true
        full.output.should contain("#1 · 主题1")
        full.output.should contain("段1 摘要；未决：有。")
        full.output.should contain("#2 · 主题2")
        full.output.should contain("段2 摘要；未决：无。")
        full.output.should contain("#3 · 主题3")
        # 倒序：最新段在前；open 段（无摘要）不列出
        w4_pos(full.output, "#3 ·").should be < w4_pos(full.output, "#2 ·")
        w4_pos(full.output, "#2 ·").should be < w4_pos(full.output, "#1 ·")
        full.output.should_not contain("open-row")

        limited = tool.run(JSON.parse(%({"limit": 2})), ctx)
        limited.ok?.should be_true
        limited.output.should contain("#3 · 主题3")
        limited.output.should contain("#2 · 主题2")
        limited.output.should_not contain("#1 · 主题1") # 超出 limit 的更老段不列出

        tool.run(JSON.parse(%({"limit": 0})), ctx).ok?.should be_false
        tool.run(JSON.parse(%({"session_key": "agent:main:acc1:email:other"})), ctx)
          .error.to_s.should contain("仅可读取当前会话")
      ensure
        store.close
      end
    end

    it "session.topics：无段会话（fork_child 等）返回空而非报错" do
      store = w4_store
      begin
        key = "agent:main:acc1:email:none"
        w4_insert_session(store, key, kind: "fork_child")
        result = Tools::SessionTopicsTool.new.run(JSON.parse("{}"), w4_ctx(store, key))
        result.ok?.should be_true
        result.output.should eq("(no topic segments)")
      ensure
        store.close
      end
    end

    it "session.topic_read：按 seq 取该段范围内原文（id 升序、不越界）；缺省 seq 与非法 seq 报错" do
      store = w4_store
      begin
        key = "agent:main:acc1:email:read"
        w4_seed(store, key, sealed_count: 2) # 段1 = id 1..2，段2 = id 3..4
        ctx = w4_ctx(store, key)
        tool = Tools::SessionTopicReadTool.new

        first = tool.run(JSON.parse(%({"seq": 1})), ctx)
        first.ok?.should be_true
        first.output.should contain("段 #1 [1..2]：共 2 条")
        first.output.should contain("seg1-row1")
        first.output.should contain("seg1-row2")
        first.output.should_not contain("seg2-row1") # 不越界到下一段
        w4_pos(first.output, "seg1-row1").should be < w4_pos(first.output, "seg1-row2")

        second = tool.run(JSON.parse(%({"seq": 2})), ctx)
        second.ok?.should be_true
        second.output.should contain("段 #2 [3..4]：共 2 条")
        second.output.should contain("seg2-row1")
        second.output.should_not contain("seg1-row1")

        tool.run(JSON.parse("{}"), ctx).error.to_s.should contain("需要 seq")
        tool.run(JSON.parse(%({"seq": 0})), ctx).error.to_s.should contain("seq 非法")
        tool.run(JSON.parse(%({"seq": 99})), ctx).error.to_s.should contain("会话无此话题段")
        tool.run(JSON.parse(%({"seq": 1, "session_key": "agent:main:acc1:email:other"})), ctx)
          .error.to_s.should contain("仅可读取当前会话")
      ensure
        store.close
      end
    end

    it "session.topic_read：max_entries 分页与截断；open 段取段首之后全部原文" do
      store = w4_store
      begin
        key = "agent:main:acc1:email:page"
        w4_seed(store, key, sealed_count: 1, rows_per_segment: 5, open_rows: 2)
        ctx = w4_ctx(store, key)
        tool = Tools::SessionTopicReadTool.new

        page1 = tool.run(JSON.parse(%({"seq": 1, "max_entries": 2})), ctx)
        page1.ok?.should be_true
        page1.output.should contain("共 5 条")
        page1.output.should contain("本次返回 2 条")
        page1.output.should contain("seg1-row1")
        page1.output.should contain("seg1-row2")
        page1.output.should_not contain("seg1-row3")
        cursor = page1.output[/after_id=(\d+)/, 1]

        page2 = tool.run(JSON.parse(%({"seq": 1, "max_entries": 2, "after_id": #{cursor}})), ctx)
        page2.ok?.should be_true
        page2.output.should contain("seg1-row3")
        page2.output.should contain("seg1-row4")
        page2.output.should_not contain("seg1-row1")

        # open 段：取段首之后全部（WP1 口径 id ≥ first），并标注未封口
        open_read = tool.run(JSON.parse(%({"seq": 2})), ctx)
        open_read.ok?.should be_true
        open_read.output.should contain("段 #2 未封口")
        open_read.output.should contain("共 2 条")
        open_read.output.should contain("open-row1")
        open_read.output.should contain("open-row2")

        # m1（阶段一）：显式 after_id 小于段首时夹到段首，不混入更早段原文
        lower = tool.run(JSON.parse(%({"seq": 2, "after_id": 0})), ctx)
        lower.ok?.should be_true
        lower.output.should_not contain("seg1-row")
        lower.output.should contain("open-row1")

        # m2（阶段一）：续页「共 N 条」恒为段总条数；越过段尾不再标「（空段）」
        page3 = tool.run(JSON.parse(%({"seq": 1, "after_id": 5})), ctx)
        page3.ok?.should be_true
        page3.output.should contain("共 5 条")
        page3.output.should contain("游标之后无更多原文")
        page3.output.should_not contain("空段")

        # 真正的空段（封口锚点为段首前一位）仍标「（空段）」
        empty_key = "agent:main:acc1:email:empty-seg"
        w4_insert_session(store, empty_key)
        w4_unwrap(store.ensure_open_topic_segment(empty_key))
        w4_unwrap(store.seal_topic_segment(empty_key, 0_i64))
        empty = tool.run(JSON.parse(%({"seq": 1})), w4_ctx(store, empty_key))
        empty.ok?.should be_true
        empty.output.should contain("共 0 条（空段）")
      ensure
        store.close
      end
    end

    it "session.topic_read 行首带来源标记（来源元数据）：带来源的 user 行附 [source …]" do
      store = w4_store
      begin
        key = "agent:main:acc1:email:sourced"
        w4_seed(store, key, sealed_count: 1, open_rows: 1)
        store.append_transcript(key, "user", "sourced question",
          source: ::Sebas::Platform::Bus::MessageSource.new("email", "acc1", "peer", subject: "Re: plan"))
        ctx = w4_ctx(store, key)
        tool = Tools::SessionTopicReadTool.new
        sealed = tool.run(JSON.parse(%({"seq": 1})), ctx)
        sealed.output.should_not contain("[source")

        open_read = tool.run(JSON.parse(%({"seq": 2})), ctx)
        open_read.ok?.should be_true
        open_read.output.should contain(
          %(] user [source channel=email account=acc1 peer=peer subject="Re: plan"]: sourced question)
        )
        open_read.output.should contain("] user: open-row1")
      ensure
        store.close
      end
    end

    it "注册面：两个工具进入默认 registry（只读/低风险），经 Executor 可执行" do
      store = w4_store
      begin
        key = "agent:main:acc1:email:reg"
        w4_seed(store, key, sealed_count: 1)
        channels = Channels::Registry.new
        registry = Tools.default_registry(channels)
        registry.find("session.topics").should_not be_nil
        registry.find("session.topic_read").should_not be_nil
        registry.find("session.topics").try(&.side_effect).should eq(Tools::SideEffect::ReadOnly)
        registry.find("session.topic_read").try(&.risk).should eq(Tools::Risk::Low)
        registry.find("session.topic_read").try(&.replay).should eq(Tools::ReplaySemantics::Safe)

        executor = Tools::Executor.new(registry, channels)
        executor.run("session.topics", JSON.parse("{}"), w4_ctx(store, key)).ok?.should be_true
        executor.run("session.topic_read", JSON.parse(%({"seq": 1})), w4_ctx(store, key)).ok?.should be_true
      ensure
        store.close
      end
    end
  end
end
