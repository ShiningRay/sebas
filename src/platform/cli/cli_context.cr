require "../config/paths"
require "../config/loader"
require "../config/env"
require "./cli_errors"

# CLI 配置/路径发现（M12.5-WP1 #1055；Proposal §3.2/§3.5）。
#
# 与 gateway 同一套规则：
# - home 走 HomeResolver / PathContext（SEBAS_HOME，缺省 ~/.sebas，空白拒启）；
# - config_path 走 PathContext.resolve（缺省 <home>/config.yaml，旧布局回退同源）；
# - data_dir 由配置 gateway.data_dir 经 PathContext#with_data_dir 解析
#   （省略 = <home>/data；相对值相对 config 目录；绝对值规范化）；
# - discovery 缺省 = <data_dir>/ipc/discovery.json，SEBAS_DISCOVERY 只覆盖 discovery 路径；
# - SEBAS_TOKEN 只覆盖 discovery 内 token（不覆盖 host/port/transport）；
# - NO_COLOR 关闭 TTY 表格颜色；不读取 SEBAS_CONFIG / HTTP 环境变量。
module Sebas
  module Platform
    module CLI
      module LogSuppress
        # 只静默配置加载期的迁移提示/告警（CLI 新命令 stderr 只允许契约输出，
        # 不让 loader hint 污染单行 JSON）。
        #
        # 只临时改 logger 的 initial_level，不写 `log.level =`：#1321 实测
        # crystal spec 默认 initial_level=:none，写回 effective level 会把
        # `@level` 永久钉成 :none，后续 Log.capture/Log.setup 都改不回来。
        # 嵌套/并发调用用深度计数，最后一层退出才恢复，避免跨 fiber 把级别
        # 恢复成中间态的 :none。
        SOURCES = ["sebas.config.loader", "sebas.env", "sebas.config.reload"]
        @@mutex = Mutex.new
        @@depth = 0
        @@previous = {} of String => ::Log::Severity

        def self.with_silenced(&)
          @@mutex.synchronize do
            if @@depth == 0
              SOURCES.each do |source|
                log = ::Log.for(source)
                @@previous[source] = log.initial_level
                log.initial_level = :none
              end
            end
            @@depth += 1
          end
          begin
            yield
          ensure
            @@mutex.synchronize do
              @@depth -= 1
              if @@depth == 0
                SOURCES.each do |source|
                  if level = @@previous.delete(source)
                    ::Log.for(source).initial_level = level
                  end
                end
              end
            end
          end
        end
      end

      class Context
        getter home : Path
        getter config_path : Path
        getter config_dir : Path
        getter data_dir : Path
        getter discovery_path : Path
        getter? discovery_overridden : Bool
        getter config : Config::Config?
        getter token_override : String?
        getter? token_overridden : Bool
        getter? no_color : Bool
        getter warnings : Array(String)

        def initialize(@home : Path, @config_path : Path, @config_dir : Path,
                       @data_dir : Path, @discovery_path : Path,
                       @discovery_overridden : Bool, @config : Config::Config?,
                       @token_override : String?, @token_overridden : Bool,
                       @no_color : Bool, @warnings : Array(String))
        end

        # 解析 CLI 上下文。env 可注入（nil = 真实进程环境）供单测隔离；
        # load_env 控制是否把 .env 注入（生产同 gateway；纯路径测试可关）。
        def self.resolve(explicit_config : String? = nil, cwd : Path = Path[Dir.current],
                         env : Hash(String, String)? = nil, home_dir : String? = nil,
                         load_env : Bool = true) : Context
          lookup = ->(key : String) { env ? env[key]? : ENV[key]? }
          path_ctx = begin
            Config::PathContext.resolve(explicit_config, cwd: cwd, env: env, home_dir: home_dir)
          rescue ex : Config::ConfigError
            raise Error.connection(ex.message.to_s, detail: "path resolution failed")
          end

          config : Config::Config? = nil
          if load_env && (env_file = path_ctx.env_file)
            begin
              LogSuppress.with_silenced { Config::Env.load_path(env_file) }
            rescue ex : Config::ConfigError
              raise Error.connection(ex.message.to_s, detail: "environment file rejected")
            end
          end

          if File.exists?(path_ctx.config_path)
            begin
              config = LogSuppress.with_silenced do
                Config::Loader.load(path_ctx.config_path, config_dir: path_ctx.config_dir)
              end
            rescue ex : Config::ConfigError
              raise Error.connection("config rejected: #{ex.message}", detail: path_ctx.config_path.to_s)
            end
          elsif explicit_config
            raise Error.connection("config not found: #{path_ctx.config_path}", detail: path_ctx.config_path.to_s)
          end

          path_ctx = path_ctx.with_data_dir(config.try(&.gateway.data_dir))
          raw_discovery = lookup.call("SEBAS_DISCOVERY")
          discovery_overridden = !raw_discovery.nil?
          discovery = if raw_discovery
                        if raw_discovery.strip.empty?
                          raise Error.connection("SEBAS_DISCOVERY is set but blank", detail: "discovery path")
                        end
                        Path[raw_discovery].expand(base: cwd)
                      else
                        path_ctx.data_dir / "ipc" / "discovery.json"
                      end

          raw_token = lookup.call("SEBAS_TOKEN")
          raw_no_color = lookup.call("NO_COLOR")
          no_color = !raw_no_color.nil? && !raw_no_color.empty?
          Context.new(
            home: path_ctx.home,
            config_path: path_ctx.config_path,
            config_dir: path_ctx.config_dir,
            data_dir: path_ctx.data_dir,
            discovery_path: discovery,
            discovery_overridden: discovery_overridden,
            config: config,
            token_override: raw_token,
            token_overridden: !raw_token.nil?,
            no_color: no_color,
            warnings: path_ctx.warnings,
          )
        end
      end
    end
  end
end
