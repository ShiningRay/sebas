# e2e 用例侧公共支持（M6.9-WP1 #533）
#
# 用例文件统一这样开头：
#
#   require "../support/e2e"
#
# 然后从 `E2E::Env` 取配置与清理器。刻意不 require `spec/` 下的任何东西：
# e2e 与进程内 spec 是两套执行面（提案 §6 第一层隔离），共享 helper 会把
# 「跑没跑外部服务」这件事重新搅在一起。
require "./config"
require "./redact"
require "./cleanup"
require "./report"

module E2E
  # 用例进程级单例：配置 + 清理器 + 报告累加器，惰性初始化。
  module Env
    class_getter config : Config do
      path = ENV["SEBAS_E2E_CONFIG"]? || File.join(Dir.current, "e2e", "config.local.yaml")
      Config.load(path)
    end

    class_getter cleanup : Cleanup { Cleanup.new }

    class_getter report : Report do
      Report.new(config_path: ENV["SEBAS_E2E_CONFIG"]? || "e2e/config.local.yaml",
        git_rev: ENV["SEBAS_E2E_GIT_REV"]? || "unknown")
    end

    # 用例开头调：校验凭据齐备、写路径未越界，任何一个 provider 配置有洞都直接失败，
    # 而不是让用例跑到一半才发现「凭据没配」。
    def self.require_ready!(tag : String) : Provider
      provider = config[tag]
      raise ConfigError.new("#{provider.key} 未启用：配置里把 #{provider.key}.enabled 改成 true") unless provider.enabled?
      return provider if provider.credential_envs.all? { |field| !provider.credential(field).empty? }

      missing = provider.credential_envs.reject { |field| !provider.credential(field).empty? }
        .map { |field| provider.env_value_name(field) }
      raise ConfigError.new("#{provider.key} 的凭据环境变量未设置：#{missing.join(", ")}")
    end
  end
end
