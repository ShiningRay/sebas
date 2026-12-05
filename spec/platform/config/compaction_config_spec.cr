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
  end
end
