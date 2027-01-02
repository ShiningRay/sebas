require "./codes"
require "./state_store"
require "./managed_root"

module Sebas
  module Platform
    module Update
      # 监督器与受控重启协议常量与入口校验（self-update.md §7.1–§7.2，M13-WP3 #1143）。
      # `sebas supervisor` 只接受白名单参数（--config/-c、--env-file、--no-env-file），
      # 绝对 cwd 与白名单参数原子写入 launch.json；受监督子进程以 `SEBAS_SUPERVISED=1`
      # 为唯一额外环境标记。
      module SupervisorContract
        EXIT_RESTART     = 75
        SUPERVISED_ENV   = "SEBAS_SUPERVISED"
        SUPERVISED_VALUE = "1"

        extend self

        def supervised?(env : Hash(String, String)? = nil) : Bool
          get = ->(key : String) { env ? env[key]? : ENV[key]? }
          get.call(SUPERVISED_ENV) == SUPERVISED_VALUE
        end

        # 白名单参数校验（§7.1）：未知参数 / 缺值 / 冲突一律 unsupported_arguments（退出码 2，
        # 不启动子进程）。返回值按原文保留（含 -c 与 --config 写法），供 launch.json 与转发。
        def parse_args(args : Array(String)) : Array(String)
          result = [] of String
          index = 0
          while index < args.size
            arg = args[index]
            case arg
            when "--config", "-c", "--env-file"
              value = args[index + 1]?
              if value.nil? || value.empty? || value.starts_with?("-")
                raise UpdateError.new(SupervisorCode::UNSUPPORTED_ARGUMENTS, "missing value for #{arg}")
              end
              result << arg << value
              index += 2
            when "--no-env-file"
              result << arg
              index += 1
            else
              raise UpdateError.new(SupervisorCode::UNSUPPORTED_ARGUMENTS, "unsupported argument #{arg.inspect}")
            end
          end
          if result.includes?("--no-env-file") && result.includes?("--env-file")
            raise UpdateError.new(SupervisorCode::UNSUPPORTED_ARGUMENTS,
              "--env-file and --no-env-file are mutually exclusive")
          end
          result
        end

        # 受管根探测：resolve 出根且 install.json 存在才返回（普通非受管安装返回 nil）。
        def detect_root(env : Hash(String, String)? = nil, home : Path? = nil) : Path?
          root = ManagedRoot.resolve(env, home)
          File.file?(root / "install.json") ? root : nil
        rescue UpdateError
          nil
        end

        # 写 launch.json（覆盖旧值）：cwd 必须为绝对路径，args 为白名单解析后的结果。
        def write_launch(root : Path, cwd : String, args : Array(String)) : Nil
          raise UpdateError.new(SupervisorCode::UNSUPPORTED_ARGUMENTS, "cwd must be absolute") unless Path[cwd].absolute?
          updates = root / "updates"
          Dir.mkdir_p(updates)
          StateStore.write_launch(root, StateStore::LaunchState.new(
            StateStore::STATE_SCHEMA_VERSION, cwd, args))
        end
      end
    end
  end
end
