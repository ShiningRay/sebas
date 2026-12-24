require "spec"
require "../../../src/sessions/compaction/token_trigger"
require "../../../src/platform/config/loader"

# spec 助手（顶层，tt_ 前缀避免与其它 spec 文件撞名）
def tt_settings(yaml : String) : ::Sebas::Sessions::Compaction::Settings::Resolved
  config = ::Sebas::Platform::Config::Loader.from_content(yaml)
  ::Sebas::Sessions::Compaction::Settings.resolve(config, "main")
end

def tt_msg(role : String, content : String) : ::Sebas::Providers::Message
  ::Sebas::Providers::Message.new(role, content)
end

def tt_row(id : Int64, content : String, role : String = "user") : ::Sebas::Platform::Store::TranscriptRow
  ::Sebas::Platform::Store::TranscriptRow.new(
    id, "agent:main:test-acc:email:tt@example.com", role, content, "2026-12-24T00:00:00Z")
end

def tt_open(first : Int64 = 1_i64) : ::Sebas::Platform::Store::TopicSegment
  ::Sebas::Platform::Store::TopicSegment.new(
    "seg:test:1", "agent:main:test-acc:email:tt@example.com", 1, "open", first, 0_i64,
    nil, nil, nil, false, nil, "2026-12-24T00:00:00Z", nil)
end

def tt_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def tt_token_yaml(token : String = "{threshold_tokens: 10}", idle : String = "{min_tokens: 1}") : String
  <<-YAML
    agents:
      main:
        model: fake/chat
        compaction:
          idle: #{idle}
          token: #{token}
    YAML
end

module Sebas
  describe "turn 边界 token 触发判定（M11.6-WP2 #981，契约 §4.2）" do
    it "四条件全满足：锚点取倒数第二条，摘要输入不含触发消息（E1/E2 判定侧）" do
      settings = tt_settings(tt_token_yaml)
      rows = [tt_row(1_i64, "用户第一句"), tt_row(2_i64, "助手第一句", "agent"), tt_row(3_i64, "触发本 turn 的消息")]
      messages = [tt_msg("system", "系统提示 " + "x" * 80)] + rows.map { |row| tt_msg(row.role == "user" ? "user" : "assistant", row.content) }

      decision = ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open(1_i64), rows, settings)
      plan = tt_unwrap(decision)
      plan.anchor.should eq(2_i64)
      plan.transcript.should eq(["用户第一句", "助手第一句"])
      plan.transcript.should_not contain("触发本 turn 的消息")
      plan.threshold.should eq(10)
      plan.min_tokens.should eq(1)
      plan.estimate.should eq(::Sebas::Sessions::Compaction::TokenEstimate.estimate_messages(messages))
      plan.calibrated.should eq(plan.estimate.to_f64)
    end

    it "阈值边界：校准后估算恰等于阈值触发，差一不触发" do
      settings = tt_settings(tt_token_yaml("{threshold_tokens: 7}"))
      rows = [tt_row(1_i64, "abcd"), tt_row(2_i64, "efgh")]
      # system 20 字符 = 5 token + 两条原文各 1 token = 7，恰等于阈值
      exact = [tt_msg("system", "a" * 20)] + rows.map { |row| tt_msg("user", row.content) }
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", exact, tt_open, rows, settings).should_not be_nil

      # system 16 字符 = 4 token + 两条原文各 1 token = 6，差一
      below = [tt_msg("system", "a" * 16)] + rows.map { |row| tt_msg("user", row.content) }
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", below, tt_open, rows, settings).should be_nil
    end

    it "不触发：enabled=false、fork_child、无 open 段、open 段仅一条、可封部分 < min_tokens" do
      rows = [tt_row(1_i64, "用户第一句"), tt_row(2_i64, "助手第一句", "agent"), tt_row(3_i64, "触发消息")]
      messages = [tt_msg("system", "x" * 200)] + rows.map { |row| tt_msg("user", row.content) }

      # enabled=false
      disabled = tt_settings(tt_token_yaml("{enabled: false, threshold_tokens: 10}"))
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open, rows, disabled).should be_nil

      # fork_child（即使合成带 open 段也不触发）
      enabled = tt_settings(tt_token_yaml)
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "fork_child", messages, tt_open, rows, enabled).should be_nil

      # 无 open 段
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, nil, rows, enabled).should be_nil

      # open 段仅一条原文
      single = [tt_row(9_i64, "唯一一条")]
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open(9_i64), single, enabled).should be_nil

      # 可封部分（末条之前）估算 < min_tokens
      high_min = tt_settings(tt_token_yaml("{threshold_tokens: 10}", "{min_tokens: 1000}"))
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open, rows, high_min).should be_nil
    end

    it "估算基数取发送的 messages：被 memory.window 截掉的头部不计入（契约 §4.2）" do
      settings = tt_settings(tt_token_yaml("{threshold_tokens: 100}"))
      rows = [tt_row(1_i64, "旧" * 2000), tt_row(2_i64, "新"), tt_row(3_i64, "触发")]
      # history 只带最近 2 条原文（window 截尾后的形态）：估算远低于阈值
      messages = [tt_msg("system", "short")] + [tt_msg("user", "新"), tt_msg("user", "触发")]
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open, rows, settings).should be_nil

      # 同样的 open 段，但 messages 含大前缀时触发
      big_messages = [tt_msg("system", "系" * 200)] + messages[1..]
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", big_messages, tt_open, rows, settings).should_not be_nil
    end

    it "校准样本：命中主模型按 ratio 判定，模型不一致或无样本按 1 处理（E9 判定侧）" do
      settings = tt_settings(tt_token_yaml("{threshold_tokens: 2500}"))
      rows = [tt_row(1_i64, "abc"), tt_row(2_i64, "def")]
      # 1000 token 的 messages：system 3992 字符 = 998 + 两条原文各 1 token
      messages = [tt_msg("system", "a" * 3992)] + rows.map { |row| tt_msg("user", row.content) }
      sample = ::Sebas::Sessions::Compaction::TokenTrigger::Calibration.new("fake/chat", 3.0)

      # 无样本：1000 < 2500 不触发
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open, rows, settings, nil, "fake/chat").should be_nil
      # 样本模型一致：1000 × 3 = 3000 ≥ 2500 触发
      decision = ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open, rows, settings, sample, "fake/chat")
      tt_unwrap(decision).calibrated.should eq(3000.0)
      # 样本模型不一致：按无样本处理
      ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open, rows, settings, sample, "other/model").should be_nil
    end

    it "封口后仍超阈值判定（E7 warn 口径）：enabled=false 恒为 false" do
      enabled = tt_settings(tt_token_yaml("{threshold_tokens: 10}"))
      messages = [tt_msg("system", "a" * 200)]
      ::Sebas::Sessions::Compaction::TokenTrigger.over_threshold?(messages, enabled).should be_true

      disabled = tt_settings(tt_token_yaml("{enabled: false, threshold_tokens: 10}"))
      ::Sebas::Sessions::Compaction::TokenTrigger.over_threshold?(messages, disabled).should be_false

      high = tt_settings(tt_token_yaml("{threshold_tokens: 100000}"))
      ::Sebas::Sessions::Compaction::TokenTrigger.over_threshold?(messages, high).should be_false
    end

    it "open 段原文按 id 升序取 [段首, 锚点]；段外行被忽略" do
      settings = tt_settings(tt_token_yaml)
      rows = [tt_row(0_i64, "段前旧行"), tt_row(5_i64, "段内一"), tt_row(6_i64, "段内二"), tt_row(7_i64, "触发")]
      messages = [tt_msg("system", "x" * 200)]
      decision = ::Sebas::Sessions::Compaction::TokenTrigger.evaluate(
        "user", messages, tt_open(5_i64), rows, settings)
      plan = tt_unwrap(decision)
      plan.anchor.should eq(6_i64)
      plan.transcript.should eq(["段内一", "段内二"])
    end
  end
end
