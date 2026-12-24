require "spec"
require "../../../src/sessions/compaction/settings"
require "../../../src/platform/config/loader"

module Sebas
  describe "话题段压缩配置（M4x-TopicSeg-WP2 #540，契约 §7.1/§7.2）" do
    it "内置默认：未配置任何 compaction 时 enabled=true / 30m / 2000 / prefix 3" do
      config = Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main:
            model: fake/chat
        YAML
      resolved = Sessions::Compaction::Settings.resolve(config, "main")
      resolved.enabled.should be_true
      resolved.idle_after.should eq(30.minutes)
      resolved.min_tokens.should eq(2000)
      resolved.prefix_segments.should eq(3)
    end

    it "继承链：gateway 全局生效；agent 逐字段覆盖，未写字段回退 gateway" do
      config = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          compaction:
            idle: {enabled: false, idle_after: 2h, min_tokens: 5000}
            prefix_segments: 5
        agents:
          main:
            model: fake/chat
          tuned:
            model: fake/chat
            compaction:
              idle: {min_tokens: 100}
        YAML

      inherited = Sessions::Compaction::Settings.resolve(config, "main")
      inherited.enabled.should be_false # Bool false 不被默认值吞掉
      inherited.idle_after.should eq(2.hours)
      inherited.min_tokens.should eq(5000)
      inherited.prefix_segments.should eq(5)

      overridden = Sessions::Compaction::Settings.resolve(config, "tuned")
      overridden.enabled.should be_false # 未写 enabled → 继承 gateway
      overridden.idle_after.should eq(2.hours)
      overridden.min_tokens.should eq(100)    # 逐字段覆盖
      overridden.prefix_segments.should eq(5) # 未写 prefix → 继承 gateway

      unknown = Sessions::Compaction::Settings.resolve(config, "ghost")
      unknown.enabled.should be_false # 未知 agent 走 gateway 链
      unknown.prefix_segments.should eq(5)
    end

    it "校验：非法 idle_after / 非正 min_tokens / 非正 prefix_segments 被拒" do
      bad_duration = <<-YAML
        agents:
          main:
            model: fake/chat
            compaction:
              idle: {idle_after: soon}
        YAML
      err = expect_raises(Platform::Config::ValidationError) { Platform::Config::Loader.from_content(bad_duration) }
      err.errors.join("; ").should contain("idle_after 必须是正时长串")

      bad_tokens = <<-YAML
        gateway:
          compaction:
            idle: {min_tokens: 0}
        agents:
          main:
            model: fake/chat
        YAML
      err2 = expect_raises(Platform::Config::ValidationError) { Platform::Config::Loader.from_content(bad_tokens) }
      err2.errors.join("; ").should contain("min_tokens 必须是正整数")

      bad_prefix = <<-YAML
        agents:
          main:
            model: fake/chat
            compaction:
              prefix_segments: -1
        YAML
      err3 = expect_raises(Platform::Config::ValidationError) { Platform::Config::Loader.from_content(bad_prefix) }
      err3.errors.join("; ").should contain("prefix_segments 必须是正整数")

      ok = <<-YAML
        agents:
          main:
            model: fake/chat
            compaction:
              idle: {idle_after: 90s, min_tokens: 1}
              prefix_segments: 1
        YAML
      config = Platform::Config::Loader.from_content(ok)
      Sessions::Compaction::Settings.resolve(config, "main").idle_after.should eq(90.seconds)
    end

    it "token 默认值：enabled=true / ratio=0.8 / context_window=32000 / threshold=25600" do
      config = Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main:
            model: fake/chat
        YAML
      resolved = Sessions::Compaction::Settings.resolve(config, "main")
      resolved.token_enabled.should be_true
      resolved.token_ratio.should eq(0.8)
      resolved.token_context_window.should eq(32000)
      resolved.token_threshold_tokens.should eq(25600)
      resolved.token_threshold.should eq(25600)
    end

    it "token 逐字段继承 gateway → models → agent，阈值按窗口×比例解析" do
      config = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          compaction:
            token:
              enabled: false
              ratio: 0.5
              context_window: 10000
              models:
                "fake/chat":
                  context_window: 200000
                "fake/other":
                  context_window: 50000
        agents:
          main: { model: fake/chat }
          other: { model: fake/other }
          tuned:
            model: fake/chat
            compaction:
              token:
                enabled: true
                ratio: 0.25
        YAML
      main = Sessions::Compaction::Settings.resolve(config, "main")
      main.token_enabled.should be_false
      main.token_ratio.should eq(0.5)
      main.token_context_window.should eq(200000)
      main.token_threshold_tokens.should eq(100000)

      other = Sessions::Compaction::Settings.resolve(config, "other")
      other.token_enabled.should be_false
      other.token_ratio.should eq(0.5)
      other.token_context_window.should eq(50000)
      other.token_threshold_tokens.should eq(25000)

      tuned = Sessions::Compaction::Settings.resolve(config, "tuned")
      tuned.token_enabled.should be_true
      tuned.token_ratio.should eq(0.25)
      tuned.token_context_window.should eq(200000)
      tuned.token_threshold_tokens.should eq(50000)
    end

    it "token 显式 threshold_tokens 按 gateway → models → agent 覆盖，优先于窗口×比例" do
      config = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          compaction:
            token:
              ratio: 0.8
              context_window: 1000
              threshold_tokens: 900
              models:
                "fake/chat":
                  threshold_tokens: 700
        agents:
          main: { model: fake/chat }
          tuned:
            model: fake/chat
            compaction:
              token:
                threshold_tokens: 500
        YAML
      main = Sessions::Compaction::Settings.resolve(config, "main")
      main.token_context_window.should eq(1000)
      main.token_threshold_tokens.should eq(700)

      tuned = Sessions::Compaction::Settings.resolve(config, "tuned")
      tuned.token_threshold_tokens.should eq(500)
    end

    it "token 校验：非法 ratio / context_window / threshold_tokens / models 被拒" do
      err = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML)
          gateway:
            compaction:
              token:
                ratio: 0
          agents:
            main: { model: fake/chat }
          YAML
      end
      err.errors.join("; ").should contain("compaction.token.ratio")

      err2 = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML)
          gateway:
            compaction:
              token:
                context_window: 0
          agents:
            main: { model: fake/chat }
          YAML
      end
      err2.errors.join("; ").should contain("compaction.token.context_window")

      err3 = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML)
          gateway:
            compaction:
              token:
                threshold_tokens: 0
          agents:
            main: { model: fake/chat }
          YAML
      end
      err3.errors.join("; ").should contain("compaction.token.threshold_tokens")

      err4 = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML)
          gateway:
            compaction:
              token:
                models:
                  "fake/chat": { context_window: 0 }
          agents:
            main: { model: fake/chat }
          YAML
      end
      err4.errors.join("; ").should contain("compaction.token.models.fake/chat.context_window")

      err5 = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML)
          gateway:
            compaction:
              token:
                models:
                  "": { context_window: 1 }
          agents:
            main: { model: fake/chat }
          YAML
      end
      err5.errors.join("; ").should contain("compaction.token.models 键不能为空")

      ok = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          compaction:
            token:
              ratio: 0.5
              context_window: 1000
              models:
                "fake/chat":
                  threshold_tokens: 10
        agents:
          main: { model: fake/chat }
        YAML
      Sessions::Compaction::Settings.resolve(ok, "main").token_threshold_tokens.should eq(10)
    end
  end
end
