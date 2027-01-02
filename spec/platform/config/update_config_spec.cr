require "spec"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/update_config"

# update 块配置校验（M13-WP1 #1141，self-update.md §5.6）：
# 默认值、区间/枚举、HH:MM 窗口、旧配置对照组不回归。
def load_config(yaml : String) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(yaml, config_dir: Path[Dir.tempdir])
end

def base_yaml(update_block : String) : String
  String.build do |io|
    io << "agents:\n  main:\n    model: openai/gpt-4o-mini\n"
    io << update_block
  end
end

module Sebas
  module Platform
    module Config
      describe UpdateConfig do
        it "keeps update nil when the block is absent (old-config control group)" do
          config = load_config(base_yaml(""))
          config.update.should be_nil
        end

        it "applies contract defaults when the block is present" do
          config = load_config(base_yaml("update:\n  channel: stable\n"))
          update = config.update.should_not be_nil
          update.channel.should eq("stable")
          update.auto_check?.should be_true
          update.auto_apply?.should be_false
          update.check_interval_minutes.should eq(1440)
          update.drain_timeout_seconds.should eq(120)
          update.allow_major?.should be_false
          update.allow_prerelease?.should be_false
          update.maintenance_window.should be_nil
        end

        it "accepts a fully specified valid block" do
          yaml = base_yaml("update:\n  channel: stable\n  auto_check: true\n  auto_apply: true\n" \
                           "  check_interval_minutes: 60\n  drain_timeout_seconds: 300\n" \
                           "  allow_major: false\n  allow_prerelease: false\n" \
                           "  maintenance_window:\n    start: \"03:00\"\n    end: \"05:00\"\n")
          config = load_config(yaml)
          update = config.update.should_not be_nil
          update.check_interval_minutes.should eq(60)
          update.drain_timeout_seconds.should eq(300)
          window = update.maintenance_window.should_not be_nil
          window.start.should eq("03:00")
          window.ends_at.should eq("05:00")
        end

        it "accepts a cross-midnight window and explicit null window" do
          cross = base_yaml("update:\n  maintenance_window:\n    start: \"23:30\"\n    end: \"01:00\"\n")
          load_config(cross).update.should_not be_nil
          null_window = base_yaml("update:\n  maintenance_window: null\n")
          load_config(null_window).update.try(&.maintenance_window).should be_nil
        end

        it "rejects unknown keys with the field path" do
          expect_raises(ValidationError, "update.unknown_key unknown key") do
            load_config(base_yaml("update:\n  unknown_key: 1\n"))
          end
        end

        it "rejects a non-mapping block and non-boolean flags" do
          expect_raises(ValidationError, "update must be a mapping") do
            load_config(base_yaml("update: stable\n"))
          end
          expect_raises(ValidationError, "update.auto_check must be a boolean") do
            load_config(base_yaml("update:\n  auto_check: yes-please\n"))
          end
        end

        it "rejects out-of-range intervals and timeouts" do
          expect_raises(ValidationError, "check_interval_minutes must be in 15..10080") do
            load_config(base_yaml("update:\n  check_interval_minutes: 5\n"))
          end
          expect_raises(ValidationError, "drain_timeout_seconds must be in 5..900") do
            load_config(base_yaml("update:\n  drain_timeout_seconds: 60_000\n"))
          end
        end

        it "rejects non-stable channels at the raw stage" do
          expect_raises(ValidationError, "update.channel must be \"stable\"") do
            load_config(base_yaml("update:\n  channel: beta\n"))
          end
        end

        it "rejects malformed maintenance window values and missing halves" do
          expect_raises(ValidationError, "must be HH:MM") do
            load_config(base_yaml("update:\n  maintenance_window:\n    start: \"24:00\"\n    end: \"05:00\"\n"))
          end
          expect_raises(ValidationError, "maintenance_window.end missing") do
            load_config(base_yaml("update:\n  maintenance_window:\n    start: \"03:00\"\n"))
          end
          expect_raises(ValidationError, "maintenance_window.hack unknown key") do
            load_config(base_yaml("update:\n  maintenance_window:\n    start: \"03:00\"\n    end: \"05:00\"\n    hack: 1\n"))
          end
        end

        it "fails atomically: one bad field keeps the whole config rejected" do
          # 任一字段非法 → ValidationError 整体拒绝（热更新保旧快照的上游前提）。
          yaml = base_yaml("update:\n  channel: stable\n  auto_check: true\n  drain_timeout_seconds: 0\n")
          expect_raises(ValidationError, "drain_timeout_seconds") do
            load_config(yaml)
          end
        end
      end
    end
  end
end
