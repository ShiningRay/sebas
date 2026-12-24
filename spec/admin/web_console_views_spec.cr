require "spec"
require "file_utils"
require "../../src/admin/service/commands"
require "../../src/admin/web/assets"
require "../../src/platform/store/store"
require "../../src/platform/config/loader"

# M9.1-WP4（#680）：只读视图的契约形状。
#
# 二层断言：
# 1) 服务层形状——`agents.list` 的未暴露字段显式 null、`sessions.read` 的 `limit`
#    分页与拒绝非法值；前端只按这些形状渲染，不自行补语义。
# 2) 资产不变量——四组视图的挂载点与纯函数导出存在，且没有内联事件处理器
#    （CSP 禁内联，静态页 spec 已在 WP2 断言过 script/style，这里只补视图面）。
private def views_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-views-spec", Random::Secure.hex(4)]
  Dir.mkdir_p(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

private def payload_of(result : ::Sebas::Admin::Service::Result) : Hash(String, JSON::Any)
  result.payload || raise "expected payload, got #{result.status} #{result.error}"
end

private def views_config(agents_yaml : String) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content("agents:\n#{agents_yaml}", nil)
end

module Sebas
  describe "Web console read-only views (M9.1-WP4 #680)" do
    describe "agents.list 形状" do
      it "persona / skills 显式返回 null，不留空键" do
        previous = ::Sebas::Platform::Config::CURRENT.get
        begin
          ::Sebas::Platform::Config::CURRENT.set(views_config(
            "  main:\n    model: openai/gpt-4o-mini\n    display_name: main\n    category: work\n"))
          store = views_store
          commands = Admin::Service::Commands.new(store, Path[Dir.tempdir])
          result = commands.call("agents.list", {} of String => JSON::Any) || raise "agents.list missing"
          result.status.should eq 200
          agent = payload_of(result)["agents"].as_a.first
          %w[persona skills].each do |key|
            agent.as_h.has_key?(key).should be_true
            agent[key].raw.should be_nil
          end
          store.close
        ensure
          ::Sebas::Platform::Config::CURRENT.set(previous)
        end
      end

      it "agents.list 标出 origin：主配置 config、agents.d 条目 agents.d" do
        dir = Path[Dir.tempdir, "sebas-views-spec", "origin-#{Random::Secure.hex(4)}"]
        FileUtils.mkdir_p(dir / "agents.d")
        File.write(dir / "agents.d" / "writer.yml", "amf: v1\nid: writer\nmodel: fake/writer\n")
        previous = ::Sebas::Platform::Config::CURRENT.get
        begin
          ::Sebas::Platform::Config::CURRENT.set(
            ::Sebas::Platform::Config::Loader.from_content("agents:\n  main: { model: fake/chat }\n", dir))
          store = views_store
          commands = Admin::Service::Commands.new(store, Path[Dir.tempdir])
          result = commands.call("agents.list", {} of String => JSON::Any) || raise "agents.list missing"
          result.status.should eq 200
          by_id = payload_of(result)["agents"].as_a.to_h do |agent|
            {agent["id"].as_s, agent["origin"].as_s}
          end
          by_id["main"].should eq("config")
          by_id["writer"].should eq("agents.d")
          store.close
        ensure
          ::Sebas::Platform::Config::CURRENT.set(previous)
        end
      end
    end

    describe "sessions.read 分页" do
      it "limit 截断并给 has_more / next_cursor，续页不重不漏" do
        store = views_store
        key = "agent:main:acc1:email:p1"
        3.times { |i| store.append_transcript(key, "user", "line #{i}") }

        commands = Admin::Service::Commands.new(store, Path[Dir.tempdir])
        first = commands.call("sessions.read", {"session_key" => JSON::Any.new(key), "limit" => JSON::Any.new(2i64)}) || raise "no read"
        first.status.should eq 200
        entries = payload_of(first)["entries"].as_a
        entries.size.should eq 2
        payload_of(first)["has_more"].as_bool.should be_true
        next_cursor = payload_of(first)["next_cursor"].as_i64

        second = commands.call("sessions.read", {
          "session_key"  => JSON::Any.new(key),
          "limit"        => JSON::Any.new(2i64),
          "after_cursor" => JSON::Any.new(next_cursor),
        }) || raise "no read"
        second.status.should eq 200
        payload_of(second)["entries"].as_a.size.should eq 1
        payload_of(second)["has_more"].as_bool.should be_false
        store.close
      end

      it "limit 非法（0 / 1001 / 非整数）一律 400，不静默退化" do
        store = views_store
        key = "agent:main:acc1:email:p1"
        store.append_transcript(key, "user", "only")
        commands = Admin::Service::Commands.new(store, Path[Dir.tempdir])
        [
          JSON::Any.new(0i64),
          JSON::Any.new(1001i64),
          JSON::Any.new("ten"),
        ].each do |limit|
          result = commands.call("sessions.read", {"session_key" => JSON::Any.new(key), "limit" => limit}) || raise "no read"
          result.status.should eq 400
          (result.error || "").should contain("limit must be an integer between 1 and 1000")
        end
        store.close
      end

      it "归档回放不受 limit 影响：整份返回且无分页字段外的语义变化" do
        store = views_store
        key = "agent:main:acc1:email:p1"
        store.append_transcript(key, "user", "archived")
        commands = Admin::Service::Commands.new(store, Path[Dir.tempdir])
        result = commands.call("sessions.read", {"session_key" => JSON::Any.new(key)}) || raise "no read"
        result.status.should eq 200
        payload_of(result)["entries"].as_a.size.should eq 1
        payload_of(result)["has_more"].as_bool.should be_false
        store.close
      end
    end

    describe "sessions.list 关联字段" do
      it "entries 带 fork_id：fork_child 给值，普通会话显式 null" do
        store = views_store
        store.db.exec(
          "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
          "VALUES (?, ?, ?, ?, ?, ?, ?)",
          "agent:main:internal:fork:fork:abc123:1", "main", "fork_child", "fork:abc123",
          "active", "2026-12-21T00:00:00Z", "2026-12-21T00:00:00Z")
        store.db.exec(
          "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
          "VALUES (?, ?, ?, ?, ?, ?)",
          "agent:main:acc1:email:p1", "main", "user",
          "active", "2026-12-21T00:00:00Z", "2026-12-21T00:00:00Z")

        commands = Admin::Service::Commands.new(store, Path[Dir.tempdir])
        result = commands.call("sessions.list", {} of String => JSON::Any) || raise "no sessions.list reply"
        result.status.should eq 200
        entries = payload_of(result)["entries"].as_a
        fork_entry = entries.find! { |entry| entry["kind"].as_s == "fork_child" }
        fork_entry["fork_id"].as_s.should eq("fork:abc123")

        user_entry = entries.find! { |entry| entry["session_key"].as_s == "agent:main:acc1:email:p1" }
        # 「没有 fork」显式 null，不留空键（与 agents.list 的 persona/skills 同口径）
        user_entry.as_h.has_key?("fork_id").should be_true
        user_entry["fork_id"].raw.should be_nil
        store.close
      end
    end

    describe "资产不变量" do
      it "外部会话分组视图挂载点与纯函数导出（M11-WP5 #931）" do
        html = ::Sebas::Admin::Web::Assets::FILES["/"].body
        html.should contain(%(id="session-groups"))
        js = ::Sebas::Admin::Web::Assets::FILES["/assets/app.js"].body
        %w[groupExternalSessions sourceNotice sourceDisplayTitle externalSessionView transcriptLine
          CHANNEL_LABELS CONVERSATION_LABELS conversationLabel].each do |name|
          js.should contain(name)
        end
        js.should contain("Web 只读，请前往原渠道回复")
        js.should contain("Agent: ")
        js.should contain("未知发送者")
        js.should contain("未知形态")
        css = ::Sebas::Admin::Web::Assets::FILES["/assets/app.css"].body
        css.should contain("#session-groups")
      end

      it "四组只读视图挂载点齐全，index 无内联事件处理器" do
        html = ::Sebas::Admin::Web::Assets::FILES["/"].body
        %w[agents sessions forks approvals transcript load-more transcript-meta composer send submit-status submit-hint].each do |id|
          html.should contain(%(id="#{id}"))
        end
        html.matches?(/\son[a-z]+="/).should be_false
      end

      it "纯函数导出齐全：分区、分类派生、审批按钮态、一级 fork、分页窗口" do
        js = ::Sebas::Admin::Web::Assets::FILES["/assets/app.js"].body
        %w[partitionSessions categoryTree approvalActions forkBranches paginate windowed fieldState
          PAGE_SIZE VIRTUAL_THRESHOLD UNCATEGORIZED].each do |name|
          js.should contain(name)
        end
        js.should contain("deny_only")
        js.should contain("未暴露")
        js.should contain("归档只读")
      end

      it "提交状态机导出齐全：只把 pending 说成已入 bus，冲突文案如实" do
        js = ::Sebas::Admin::Web::Assets::FILES["/assets/app.js"].body
        %w[SubmissionTracker submissionView isTuiSession newSubmissionId SUBMISSION_TERMINAL
          PENDING_STORAGE_PREFIX TUI_SESSION_PATTERN].each do |name|
          js.should contain(name)
        end
        js.should contain("已入 bus")
        js.should contain("client_submission_conflict")
        js.should contain("/api/v1/tui.input")
        js.should contain("/api/v1/tui.submissions.get")
        js.should contain("event.tui.admission")
      end

      it "composer 默认禁用：不是 tui 会话不能提交" do
        html = ::Sebas::Admin::Web::Assets::FILES["/"].body
        html.should contain(%(id="composer"))
        html.should match(/id="composer"[^>]*disabled/m)
        html.should match(/id="send"[^>]*disabled/m)
      end
    end
  end
end
