require "spec"
require "file_utils"
require "../../../src/sessions/compaction/llm_compactor"
require "../../../src/sessions/compaction/compactor"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/providers/fake_provider"

# #424 生产压缩器（LLMCompactor）：摘要生成、provider 隔离、失败不阻断归档、
# token 计数、超长输入的尾部保留。
# spec 助手（顶层定义：describe 块内看不到 module 内的私有方法）
def llm_compactor_env(script : Array(String) = ["关键事实：无\n决策：无\n待办：无\n未决问题：无"] of String,
                      input_limit : Int32 = ::Sebas::Sessions::Compaction::LLMCompactor::DEFAULT_INPUT_LIMIT) : {::Sebas::Sessions::Compaction::LLMCompactor, Sebas::LlmProbeProvider, Array(String)}
  provider = Sebas::LlmProbeProvider.new(script)
  requested = [] of String
  compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(agent_id : String) {
    requested << agent_id
    provider.as(::Sebas::Providers::Provider)
  }, input_limit: input_limit)
  {compactor, provider, requested}
end

module Sebas
  # 探针 provider：记录收到的消息，按脚本回复（复用 FakeProvider 的确定性回复）
  class LlmProbeProvider < ::Sebas::Providers::Provider
    getter calls = 0
    getter seen = [] of Array(::Sebas::Providers::Message)
    property error_message : String? = nil

    def initialize(@script : Array(String) = ["摘要正文"] of String)
      super("probe/compaction")
      @cursor = 0
    end

    def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
      @calls += 1
      @seen << messages
      if message = @error_message
        return ::Sebas::Providers::Completion.error(message)
      end
      text = @script[@cursor]? || ""
      @cursor += 1
      ::Sebas::Providers::Completion.new(text, nil)
    end
  end

  describe "LLMCompactor（#424 生产压缩器）" do
    it "生成摘要并给出 token 计数与丢弃条数" do
      compactor, provider, requested = llm_compactor_env
      transcript = ["用户问：部署脚本在哪", "助手答：在 scripts/deploy.sh"]

      result = compactor.compact("agent:ops:local:tui:operator", transcript)

      result.summary.should contain("关键事实")
      result.summary_tokens.should be > 0
      result.dropped_count.should eq(2)
      provider.calls.should eq(1)
      # provider 走该 agent 绑定的实例（autobot A5：不共用全局单 provider）
      requested.should eq(["ops"])
      # 提示词含结构化四段与条数标注
      messages = provider.seen.first
      messages.first.content.should contain("关键事实")
      messages.last.content.should contain("会话共 2 条转写")
      messages.last.content.should contain("scripts/deploy.sh")
    end

    it "会话键缺 agent 段时退回 main" do
      compactor, _provider, requested = llm_compactor_env
      compactor.compact("bad-key", ["hello"])
      requested.should eq(["main"])
      ::Sebas::Sessions::Compaction::LLMCompactor.agent_of("").should eq("main")
    end

    it "provider 失败抛 CompactionError 且不产出摘要" do
      compactor, provider, _requested = llm_compactor_env
      provider.error_message = "provider HTTP 500"
      expect_raises(::Sebas::Sessions::Compaction::CompactionError, /provider failed/) do
        compactor.compact("agent:main:local:tui:operator", ["hello"])
      end
    end

    it "空摘要视为失败（不落空摘要进转写）" do
      compactor, _provider, _requested = llm_compactor_env([""] of String)
      expect_raises(::Sebas::Sessions::Compaction::CompactionError, /empty summary/) do
        compactor.compact("agent:main:local:tui:operator", ["hello"])
      end
    end

    it "空转写直接返回空结果且不调用 provider（归档空会话无谓计费）" do
      compactor, provider, _requested = llm_compactor_env
      result = compactor.compact("agent:main:local:tui:operator", [] of String)
      result.summary.should eq("")
      result.dropped_count.should eq(0)
      provider.calls.should eq(0)
    end

    it "超长输入按尾部保留（丢最老的，近期内容不被截掉）" do
      compactor, provider, _requested = llm_compactor_env(input_limit: 600)
      old = "OLD-" + "a" * 100
      fresh = "FRESH-" + "b" * 100
      transcript = [old] + Array.new(20) { |i| "middle-#{i}-" + "c" * 100 } + [fresh]
      compactor.compact("agent:main:local:tui:operator", transcript)

      body = provider.seen.first.last.content
      body.should contain("FRESH-")
      body.should_not contain("OLD-")
      body.should contain("序号即原顺序")
    end

    it "剥掉模型附带的代码围栏与行尾空白" do
      compactor, _provider, _requested = llm_compactor_env(["```\n关键事实：无   \n决策：无\n```"] of String)
      result = compactor.compact("agent:main:local:tui:operator", ["hello"])
      result.summary.should eq("关键事实：无\n决策：无")
    end

    it "token 启发式与 IdleSealer 同口径（CJK 1 / 其余 4 字符≈1）" do
      ::Sebas::Sessions::Compaction::LLMCompactor.estimate_tokens("中文四字").should eq(4)
      ::Sebas::Sessions::Compaction::LLMCompactor.estimate_tokens("abcd").should eq(1)
      ::Sebas::Sessions::Compaction::LLMCompactor.estimate_tokens("abcde").should eq(2)
      ::Sebas::Sessions::Compaction::LLMCompactor.estimate_tokens(["abcd", "efgh"]).should eq(2)
    end
  end

  describe "归档路径接入生产压缩器（#424 ↔ M3-WP5 触发点）" do
    it "provider 失败不阻断归档，也不触发 compact.after" do
      dir = Path[Dir.tempdir, "sebas-llm-compact-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      begin
        store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
        provider = LlmProbeProvider.new
        provider.error_message = "provider timeout"
        compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
          provider.as(::Sebas::Providers::Provider)
        })
        lifecycle.compaction_runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
        lifecycle.session_compactor = compactor
        lifecycle.touch("sess-llm-1", "main")
        store.append_transcript("sess-llm-1", "user", "hello world")

        lifecycle.archive("sess-llm-1").should be_true
        # 无 role=compaction 摘要行：压缩失败不得写入半成品
        store.transcripts("sess-llm-1").any?(&.role.==("compaction")).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "成功压缩时摘要落 role=compaction 转写" do
      dir = Path[Dir.tempdir, "sebas-llm-compact-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      begin
        store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
        provider = LlmProbeProvider.new(["关键事实：部署脚本在 scripts/deploy.sh\n决策：无\n待办：无\n未决问题：无"] of String)
        compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
          provider.as(::Sebas::Providers::Provider)
        })
        lifecycle.compaction_runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
        lifecycle.session_compactor = compactor
        lifecycle.touch("sess-llm-2", "main")
        store.append_transcript("sess-llm-2", "user", "部署脚本在哪")
        store.append_transcript("sess-llm-2", "assistant", "在 scripts/deploy.sh")

        lifecycle.archive("sess-llm-2").should be_true
        row = store.transcripts("sess-llm-2").find(&.role.==("compaction"))
        raise "归档未写入 compaction 转写" if row.nil?
        row.content.should contain("scripts/deploy.sh")
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
