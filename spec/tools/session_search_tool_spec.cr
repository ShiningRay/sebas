# frozen_string_literal: true

require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

def s973_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-session-search-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def s973_ctx(store : ::Sebas::Platform::Store::Store,
             key : String = "agent:main:acc1:email:peer") : ::Sebas::Tools::ToolContext
  ::Sebas::Tools::ToolContext.new(key, "acc1", "evt-973", store)
end

def s973_index(store : ::Sebas::Platform::Store::Store, key : String) : Nil
  rows = store.transcripts(key)
  store.index_transcripts(rows, rows.last.id) unless rows.empty?
end

def s973_row(store : ::Sebas::Platform::Store::Store, key : String, role : String, content : String,
             source : ::Sebas::Platform::Bus::MessageSource? = nil) : ::Sebas::Platform::Store::TranscriptRow
  store.append_transcript(key, role, content, source: source)
end

def s973_args(query : String, limit : Int32? = nil, session_key : String? = nil) : JSON::Any
  hash = {} of String => JSON::Any
  hash["query"] = JSON::Any.new(query)
  hash["limit"] = JSON::Any.new(limit.to_i64) if limit
  hash["session_key"] = JSON::Any.new(session_key) if session_key
  JSON::Any.new(hash)
end

def s973_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def s973_excerpt_of(output : String, regex : Regex, file = __FILE__, line = __LINE__) : String
  match = output.match(regex)
  if match.nil?
    raise ::Spec::AssertionFailed.new("output did not match #{regex}: #{output.inspect}", file, line)
  end
  match[1]
end

def s973_line_id(text : String, file = __FILE__, line = __LINE__) : Int64
  match = text.match(/\A#(\d+) /)
  if match.nil?
    raise ::Spec::AssertionFailed.new("missing cursor in #{text.inspect}", file, line)
  end
  match[1].to_i64
end

module Sebas
  describe "session.search 模型侧会话内检索（M11.5-WP3 #973）" do
    it "默认工具面注册只读 session.search，元数据为 Safe/Low/ReadOnly" do
      registry = Tools.default_registry(Channels::Registry.new)
      tool = registry.find("session.search")
      tool.should_not be_nil
      tool = s973_unwrap(tool)
      tool.name.should eq("session.search")
      tool.replay.should eq(Tools::ReplaySemantics::Safe)
      tool.risk.should eq(Tools::Risk::Low)
      tool.side_effect.should eq(Tools::SideEffect::ReadOnly)
      registry.describe.should contain("session.search")
    end

    it "检索结果行首来源标记按名称缓存补 sender_name，库内原行不改写" do
      store = s973_store
      begin
        key = "agent:main:acc1:email:peer"
        source = ::Sebas::Platform::Bus::MessageSource.new("email", "acc1", "peer",
          conversation_type: "p2p", sender_id: "alice@example.com")
        s973_row(store, key, "user", "alpha keyword", source)
        s973_index(store, key)
        store.memo_replace("name:v1:email:acc1:user:alice@example.com",
          {name: "Alice 张", fetched_at: ::Time.utc.to_rfc3339}.to_json)
        ctx = s973_ctx(store)
        result = ::Sebas::Tools::SessionSearchTool.new.run(s973_args("alpha"), ctx)
        result.ok?.should be_true
        result.output.should contain(%(sender_name="Alice 张"))
        store.transcripts(key).first.source.try(&.sender_name).should be_nil
      ensure
        store.close
      end
    end

    it "E7 当前会话范围：S1 命中 S1、不命中 S2；fork_child 只命中自身；跨会话参数 scope_denied" do
      store = s973_store
      begin
        s1 = "agent:main:acc1:email:peer1"
        s2 = "agent:main:acc1:email:peer2"
        fork = "agent:main:internal:fork:fork:abc:1"
        source = ::Sebas::Platform::Bus::MessageSource.new("email", "acc1", "peer1", subject: "Re: x")
        r1 = s973_row(store, s1, "user", "alpha keyword from session one", source)
        s973_row(store, s1, "agent", "beta reply")
        s973_row(store, s2, "user", "alpha keyword from session two")
        s973_row(store, s2, "user", "secret only in session two")
        s973_row(store, fork, "user", "fork only token")
        [s1, s2, fork].each { |key| s973_index(store, key) }

        tool = Tools::SessionSearchTool.new
        result = tool.run(s973_args("alpha"), s973_ctx(store, s1))
        result.ok?.should be_true
        lines = result.output.split('\n')
        lines.size.should eq(1)
        lines[0].should match(
          /\A##{r1.id} \S+ \[user\] \[source channel=email account=acc1 peer=peer1 subject="Re: x"\]: alpha keyword from session one\z/
        )
        result.output.should_not contain("session two")

        other = tool.run(s973_args("alpha"), s973_ctx(store, s2))
        other.ok?.should be_true
        other.output.should contain("session two")
        other.output.should_not contain("session one")

        # 跨会话（含他会话独有词）不可见；fork_child 只命中自身
        tool.run(s973_args("secret"), s973_ctx(store, s1)).output.should eq("(no results)")
        tool.run(s973_args("fork"), s973_ctx(store, s1)).output.should eq("(no results)")
        own_fork = tool.run(s973_args("fork"), s973_ctx(store, fork))
        own_fork.ok?.should be_true
        own_fork.output.should contain("fork only token")
        tool.run(s973_args("alpha"), s973_ctx(store, fork)).output.should eq("(no results)")

        # 模型传 session_key 且与上下文不符 → scope_denied（与 session.read 同口径）
        cross = tool.run(s973_args("alpha", session_key: s2), s973_ctx(store, s1))
        cross.ok?.should be_false
        cross.code.should eq("scope_denied")
        cross.category.should eq(Tools::ErrorCategory::Permanent)
        cross.error.to_s.should contain("仅可检索当前会话")
        # 与上下文一致的 session_key 允许
        same = tool.run(s973_args("alpha", session_key: s1), s973_ctx(store, s1))
        same.ok?.should be_true
        same.output.should contain("session one")

        # default_registry + Executor 端到端
        channels = Channels::Registry.new
        executor = Tools::Executor.new(Tools.default_registry(channels), channels)
        e2e = executor.run("session.search", s973_args("beta"), s973_ctx(store, s1))
        e2e.ok?.should be_true
        e2e.output.should contain("beta reply")
      ensure
        store.close
      end
    end

    it "E13 摘录 300 字符窗口、首个命中短语定位、截断省略号与定位不到取头部" do
      store = s973_store
      begin
        key = "agent:main:acc1:email:excerpt"
        mid = s973_row(store, key, "user", ("前" * 200) + "关键字命中" + ("后" * 400))
        head = s973_row(store, key, "user", "开头命中" + ("x" * 500))
        tail = s973_row(store, key, "user", ("x" * 500) + "结尾命中")
        fallback = s973_row(store, key, "user", ("x" * 50) + "北 京" + ("y" * 500))
        s973_index(store, key)
        tool = Tools::SessionSearchTool.new
        ctx = s973_ctx(store, key)

        mid_result = tool.run(s973_args("关键字"), ctx)
        mid_result.ok?.should be_true
        mid_excerpt = s973_excerpt_of(mid_result.output, /\A##{mid.id} \S+ \[user\]: (.*)\z/)
        mid_excerpt.should contain("关键字命中")
        mid_excerpt.should start_with("…")
        mid_excerpt.should end_with("…")
        mid_excerpt.size.should eq(300)

        head_result = tool.run(s973_args("开头"), ctx)
        head_excerpt = s973_excerpt_of(head_result.output, /\A##{head.id} \S+ \[user\]: (.*)\z/)
        head_excerpt.should start_with("开头命中")
        head_excerpt.should end_with("…")
        head_excerpt.size.should be <= 300

        tail_result = tool.run(s973_args("结尾"), ctx)
        tail_excerpt = s973_excerpt_of(tail_result.output, /\A##{tail.id} \S+ \[user\]: (.*)\z/)
        tail_excerpt.should start_with("…")
        tail_excerpt.should end_with("结尾命中")
        tail_excerpt.size.should be <= 300

        # 命中但原文不含连续短语（FTS 预切分后相邻命中）：定位不到取正文头部
        fallback_result = tool.run(s973_args("北京"), ctx)
        fallback_result.ok?.should be_true
        fallback_excerpt = s973_excerpt_of(fallback_result.output, /\A##{fallback.id} \S+ \[user\]: (.*)\z/)
        fallback_excerpt.should start_with("x" * 50 + "北 京")
        fallback_excerpt.should end_with("…")
        fallback_excerpt.size.should eq(300)
      ensure
        store.close
      end
    end

    it "E13 来源标记与 session.read 同源（带来源附 [source …]）、每行格式与排序（同分 id 倒序）" do
      store = s973_store
      begin
        key = "agent:main:acc1:email:order"
        source = ::Sebas::Platform::Bus::MessageSource.new("email", "acc1", "peer", subject: "Re: x")
        sourced = s973_row(store, key, "user", "sourced rankword", source)
        r1 = s973_row(store, key, "user", "same rank tie")
        r2 = s973_row(store, key, "agent", "same rank tie")
        r3 = s973_row(store, key, "user", "same rank tie")
        s973_index(store, key)
        tool = Tools::SessionSearchTool.new
        ctx = s973_ctx(store, key)

        sourced_result = tool.run(s973_args("rankword"), ctx)
        sourced_tag = source.tag
        ::Sebas::Agents::TranscriptMessages.label(sourced).should end_with(sourced_tag)
        sourced_result.output.should match(
          /\A##{sourced.id} \S+ \[user\] \[source channel=email account=acc1 peer=peer subject="Re: x"\]: sourced rankword\z/
        )
        sourced_result.output.should contain(sourced_tag)

        tie_result = tool.run(s973_args("tie"), ctx)
        tie_result.ok?.should be_true
        tie_ids = tie_result.output.split('\n').map { |line| s973_line_id(line) }
        tie_ids.should eq([r3.id, r2.id, r1.id])
      ensure
        store.close
      end
    end

    it "limit 默认 10、上限 20；越界/非整数 invalid_args；空结果 (no results)" do
      store = s973_store
      begin
        key = "agent:main:acc1:email:limit"
        12.times { |i| s973_row(store, key, "user", "limitword row #{i}") }
        s973_index(store, key)
        tool = Tools::SessionSearchTool.new
        ctx = s973_ctx(store, key)

        default_result = tool.run(s973_args("limitword"), ctx)
        default_result.ok?.should be_true
        default_result.output.split('\n').size.should eq(10)
        tool.run(s973_args("limitword", limit: 3), ctx).output.split('\n').size.should eq(3)
        tool.run(s973_args("limitword", limit: 20), ctx).output.split('\n').size.should eq(12)
        tool.run(s973_args("no-such-word"), ctx).output.should eq("(no results)")
        empty_key = "agent:main:acc1:email:empty"
        tool.run(s973_args("limitword"), s973_ctx(store, empty_key)).output.should eq("(no results)")

        [
          s973_args("limitword", limit: 0),
          s973_args("limitword", limit: 21),
          s973_args("limitword", limit: -1),
          JSON.parse(%({"query": "limitword", "limit": "3"})),
          JSON.parse(%({"query": "limitword", "limit": 1.5})),
        ].each do |args|
          res = tool.run(args, ctx)
          res.ok?.should be_false
          res.code.should eq("invalid_args")
          res.category.should eq(Tools::ErrorCategory::Permanent)
        end
      ensure
        store.close
      end
    end

    it "E6 CJK 查询、FTS5 语法字面化；空/纯标点 query 不查库" do
      store = s973_store
      begin
        key = "agent:main:acc1:email:cjk"
        s973_row(store, key, "user", "我今天去了北京开会")
        s973_row(store, key, "user", "北京和上海都开会")
        s973_row(store, key, "agent", "OpenAI 发布会，几点开始")
        s973_index(store, key)
        tool = Tools::SessionSearchTool.new
        ctx = s973_ctx(store, key)

        hit = tool.run(s973_args("北京开会"), ctx)
        hit.ok?.should be_true
        hit.output.should contain("北京开会")
        hit.output.should_not contain("北京和上海")
        tool.run(s973_args("北京*"), ctx).output.should contain("北京开会")
        tool.run(s973_args("北京 OR \"上海\""), ctx).output.should eq("(no results)")
        tool.run(s973_args("发布会"), ctx).output.should contain("发布会")
      ensure
        store.close
      end

      # 空串 / 纯标点规范化后为空：不查库（连接已关闭仍成功）
      closed = s973_store
      closed.close
      tool = Tools::SessionSearchTool.new
      ctx = s973_ctx(closed, "agent:main:acc1:email:closed")
      tool.run(s973_args(""), ctx).output.should eq("(no results)")
      tool.run(s973_args("   "), ctx).output.should eq("(no results)")
      tool.run(s973_args("，。！？()*:\"'"), ctx).output.should eq("(no results)")
    end

    it "非法参数：缺 query / 非字符串 / 超 200 字符均 invalid_args；200 字符合法" do
      store = s973_store
      begin
        key = "agent:main:acc1:email:invalid"
        s973_row(store, key, "user", "valid content alpha")
        s973_index(store, key)
        tool = Tools::SessionSearchTool.new
        ctx = s973_ctx(store, key)

        [
          JSON.parse("{}"),
          JSON.parse(%({"query": 123})),
          JSON.parse(%({"query": null})),
          s973_args("x" * 201),
        ].each do |args|
          res = tool.run(args, ctx)
          res.ok?.should be_false
          res.code.should eq("invalid_args")
          res.category.should eq(Tools::ErrorCategory::Permanent)
        end
        tool.run(s973_args("x" * 200), ctx).ok?.should be_true
      ensure
        store.close
      end
    end

    it "E8 memory.search 收敛：transcript-only 不命中；kind=memory 不变；kind=session 拒收且不查库" do
      key = "agent:main:acc1:email:e8"
      store = s973_store
      begin
        s973_row(store, key, "user", "transcript-only uniqueterm")
        s973_index(store, key)
        store.index_memory("memory", "MEMORY.md", "user prefers concise replies")
        ctx = s973_ctx(store, key)
        memory_search = Tools::MemorySearchTool.new

        only_transcript = memory_search.run(s973_args("uniqueterm"), ctx)
        only_transcript.ok?.should be_true
        only_transcript.output.should eq("(no results)")

        mem = memory_search.run(s973_args("concise"), ctx)
        mem.ok?.should be_true
        mem.output.should eq("[memory] MEMORY.md: user prefers concise replies")
        mem_kind = memory_search.run(JSON.parse(%({"query": "concise", "kind": "memory"})), ctx)
        mem_kind.ok?.should be_true
        mem_kind.output.should eq("[memory] MEMORY.md: user prefers concise replies")

        bad = memory_search.run(JSON.parse(%({"query": "uniqueterm", "kind": "session"})), ctx)
        bad.ok?.should be_false
        bad.code.should eq("invalid_args")
        bad.category.should eq(Tools::ErrorCategory::Permanent)
        bad.output.should eq("")
      ensure
        store.close
      end

      # kind=session 在查库前短路：连接已关闭仍返回 invalid_args 而非崩溃
      closed = s973_store
      closed.close
      res = Tools::MemorySearchTool.new.run(
        JSON.parse(%({"query": "anything", "kind": "session"})), s973_ctx(closed, key)
      )
      res.ok?.should be_false
      res.code.should eq("invalid_args")
    end

    it "E8 memory.save 拒收保留 kind=session：不写 memo/index，不删既有会话索引行" do
      store = s973_store
      begin
        key = "agent:main:acc1:email:e8save"
        row = s973_row(store, key, "user", "session keep delta")
        s973_index(store, key)
        session_index_key = store.transcript_search_key(key, row.id)
        ctx = s973_ctx(store, key)
        save = Tools::MemorySaveTool.new

        bad = save.run(JSON.parse(%({"key": "k1", "body": "reserved kind body", "kind": "session"})), ctx)
        bad.ok?.should be_false
        bad.code.should eq("invalid_args")
        bad.category.should eq(Tools::ErrorCategory::Permanent)
        store.memo_get("memory:session:k1").should be_nil
        store.memo_get("memory:session:#{session_index_key}").should be_nil
        store.search_memory("reserved", kind: "session").should be_empty
        store.search_memory("reserved").should be_empty
        store.transcript_search_cursor.id.should eq(row.id)

        # memory kind 使用与索引行相同的 key：不删除会话索引行（#971 的 kind 限定删除）
        same_key = save.run(
          JSON.parse(%({"key": "#{session_index_key}", "body": "memory collision alpha", "kind": "memory"})), ctx
        )
        same_key.ok?.should be_true
        store.search_memory("collision", kind: "memory").map(&.key).should eq([session_index_key])
        store.search_transcripts(::Sebas::Platform::Store::SearchText.to_match("delta"), session_key: key)
          .map(&.id).should eq([row.id])
      ensure
        store.close
      end
    end

    it "E9 工具面不变项：reception 仅只读工具（session.read/config.view_self）、fork 默认档不变、workflow 不含 session.search" do
      Agents::Reception::READ_ONLY_TOOLS.should eq(["session.read", "config.view_self"])
      Agents::Reception::READ_ONLY_TOOLS.includes?("session.search").should be_false

      Orchestration::Fork::Capability::DEFAULT_READ_ONLY.should eq(["memory.search", "session.read"])
      Orchestration::Fork::Capability::DEFAULT_READ_ONLY.includes?("session.search").should be_false
      default_grant = Orchestration::Fork::Capability.resolve(nil, ["*"])
      default_grant.effective.should eq(["memory.search", "session.read"])
      default_grant.effective.includes?("session.search").should be_false
      explicit = Orchestration::Fork::Capability.resolve(["session.search"], ["*"])
      explicit.effective.should eq(["session.search"])

      Orchestration::DSL::Validator::KNOWN_TOOLS.includes?("session.search").should be_false
      wf = Orchestration::DSL::Parser.parse_workflow(<<-YAML
        id: search-wf
        trigger:
          type: cron
          schedule: "0 9 * * *"
        actions:
          - id: search
            tool: session.search
            args: { query: "alpha" }
        YAML
      )
      errors = Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
      errors.should contain("workflow.search-wf.actions[search]: unknown tool 'session.search'")

      agent = Platform::Config::AgentConfig.from_yaml("model: test")
      face = Tools::Face.build(
        Channels::Registry.new, nil, agent, true, config: Platform::Config::Config.new)
      face.names.should eq(["session.read", "config.view_self"])
      face.names.includes?("session.search").should be_false
    end
  end
end
