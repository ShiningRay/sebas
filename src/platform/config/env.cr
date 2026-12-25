require "../../log"

# `.env` 加载（#223）：启动与热更新共用的解析器与覆盖层（overlay）。
#
# 背景（2026-12-06 实测）：配置加载链只有 `expand_env_vars` 一步从**进程 ENV**
# 展开 `${VAR}`，sebas 从不读 `.env`。用户把密钥写进 `.env` 后直接启动，配置里
# 留下字面量 `${LLM_API_KEY}`，被当作真密钥发往 provider（401），甚至经 vault
# 迁移永久存成密文。见 issue #223 与 `docs/design/spec/11-hot-reload.md` §11.4。
#
# 设计口径（#223 待决项先按 fail-closed 的最小值落地）：
# - 默认位置 = `<home>/.env`（随 #274 的 home 契约，不再以偶然 CWD 为基准）；
#   显式路径可追加/替代，见 `EnvFileConfig`。
# - 优先级：真实进程 ENV > `.env`（12-factor / docker compose / direnv 惯例）。
# - 首版不支持 `.env` 内的 `${VAR}` 嵌套展开与多行值。
# - 热更新：`.env` 与 `config.yaml` 同管线；上一轮注入、本轮消失的键被删除
#   （只删自己注入的键，不碰用户 export 的同名变量）。
# - 不泄漏：任何日志/报错都不打印值。
module Sebas
  module Platform
    module Config
      module Env
        extend self

        Log = ::Sebas::Log.for("env")

        # 解析结果：键值映射 + 带行号的坏行（坏行不静默吞掉，由调用方决定
        # 拒启还是告警）。键名与 `SpecEnv` 口径一致：`[A-Za-z_][A-Za-z0-9_]*`。
        record ParseResult, entries : Hash(String, String), problems : Array(String)

        KEY_PATTERN = /\A[A-Za-z_][A-Za-z0-9_]*\z/

        # 解析 `.env` 内容（纯函数）：`KEY=VALUE`、可选 `export ` 前缀、`#` 整行注释、
        # 空行、单/双引号剥离、CRLF/BOM 容忍。坏行记入 problems 并附行号，
        # 值不进 problems。
        def parse(content : String) : ParseResult
          entries = {} of String => String
          problems = [] of String
          text = content.lstrip("\u{FEFF}") # UTF-8 BOM
          text.each_line.with_index(1) do |raw, line_no|
            line = strip_cr(raw).strip
            next if line.empty? || line.starts_with?('#')
            line = line.lchop("export").lstrip if line.starts_with?("export ")
            key, separator, value = line.partition('=')
            if separator.empty?
              problems << "line #{line_no}: expected KEY=VALUE"
              next
            end
            key = key.strip
            unless key.matches?(KEY_PATTERN)
              problems << "line #{line_no}: invalid variable name"
              next
            end
            if entries.has_key?(key)
              # 后者覆盖前者是 shell `source` 的语义；可预测，不报错。
              entries.delete(key)
            end
            entries[key] = unquote(value.strip)
          end
          ParseResult.new(entries, problems)
        end

        # 从文件解析；文件不存在返回 nil（"没有 .env" 不是错误）。
        # 读不到（权限等）抛 File::Error，由调用方转成可读拒启。
        def parse_file(path : Path) : ParseResult?
          return unless File.exists?(path)
          parse(File.read(path))
        end

        private def strip_cr(line : String) : String
          line.ends_with?("\r") ? line[0...-1] : line
        end

        private def unquote(value : String) : String
          return value if value.size < 2
          if (value.starts_with?('"') && value.ends_with?('"')) ||
             (value.starts_with?('\'') && value.ends_with?('\''))
            value[1..-2]
          else
            value
          end
        end

        # POSIX 权限告警：`.env` 含明文密钥，组/其他可读即可被同机其他账户读取。
        # 只在 POSIX 且文件存在时检查；Windows 不做等价 ACL 校验（同 §10.2 口径）。
        def permission_warning(path : Path) : String?
          {% if flag?(:unix) %}
            return nil unless File.exists?(path)
            mode = File.info(path).permissions.value
            return nil if (mode & 0o077).zero?
            "#{path} is readable by group/others (mode #{mode.to_s(8)}); it contains secrets — chmod 600 recommended"
          {% else %}
            nil
          {% end %}
        end

        # 覆盖层（#223 关键设计）：直接 `ENV[k] = v` 不可回滚——删键后旧值残留，
        # 破坏 reload「整根替换、失败保旧」语义。overlay 记录「由 .env 注入的键」，
        # 换层时只动这批键：
        # - 上一轮注入过、新一轮存在的键：设为本轮值；
        # - 上一轮注入过、新一轮消失且真实 ENV 也没有的键：删除；
        # - 真实 ENV 本来就有的键：永不覆盖、永不删除（shell export 优先）。
        # 只注入到进程 ENV，让直读 ENV 的入口（`SEBAS_HTTP_TOKEN`、`LOG_LEVEL`）
        # 也能看到 .env 的值；`.env` 热更新后 HTTP token 同步热换，`LOG_LEVEL` 仍下次启动重读。
        class Overlay
          @base_env : Hash(String, String?) = {} of String => String?
          getter injected_keys : Set(String) = Set(String).new
          getter current_entries : Hash(String, String) = {} of String => String

          # 首次装载：记录真实 ENV 基线（键 → 原值），后续 swap 用它判断
          # 「这个键是 shell 给的还是我们注入的」；shell 已有的键不覆盖。
          def load(entries : Hash(String, String)) : Nil
            entries.each do |key, value|
              @base_env[key] = ENV[key]?
              next unless @base_env[key]?.nil?
              ENV[key] = value
              @injected_keys.add(key)
            end
            @current_entries = entries.dup
          end

          # 校验候选层用：真实 ENV > 候选 .env，且不提前改进程环境。
          # 已被本 overlay 注入过的键，其当前 ENV 值是上一轮 .env 的值，
          # 不能当成 shell 值——必须回到基线判断。
          def lookup(entries : Hash(String, String)) : Proc(String, String?)
            ->(key : String) : String? {
              base = @base_env[key]?
              # shell 原本就有这个键：shell 值优先（且永不覆盖）
              return base if base
              # 我们注入过、shell 没有：候选值优先，其次当前（上一轮）值
              return entries[key]? if @injected_keys.includes?(key)
              # 从未注入过：真实 ENV 优先，其次候选
              ENV[key]? || entries[key]?
            }
          end

          def snapshot : Hash(String, String)
            @current_entries.dup
          end

          def restore(entries : Hash(String, String)) : Nil
            swap(entries)
          end

          # 热更新换层（先验后换由调用方保证：校验通过才 swap）。
          def swap(entries : Hash(String, String)) : Nil
            # 1) 撤掉上一轮注入、但本轮不再提供且 shell 原本没有的键
            (@injected_keys - entries.keys.to_set).each do |key|
              base = @base_env[key]?
              if base
                ENV[key] = base
              else
                ENV.delete(key) if ENV.has_key?(key)
              end
              @base_env.delete(key)
            end
            # 2) 写入本轮值：shell 原本就有的键不覆盖（优先级：真实 ENV > .env）
            entries.each do |key, value|
              unless @injected_keys.includes?(key)
                @base_env[key] = ENV[key]?
              end
              if @base_env[key]?.nil?
                ENV[key] = value
                @injected_keys.add(key)
              end
            end
            @current_entries = entries.dup
          end
        end

        # 一次性装载（启动路径用）：读默认/显式文件，返回覆盖层与告警。
        # 缺文件返回空覆盖层（不是错误）；坏行抛 ConfigError（fail-closed：
        # 半解析的 .env 会让人误以为密钥已加载）。
        # resolve_path 在 resolve_overlay 与 CLI 之间只做一次：调用方传入已
        # 解析的路径（PathContext#env_file）以避免 "~" 等二次展开差异。
        def load_startup(home : Path, explicit_path : String?, disabled : Bool) : {Overlay, Array(String)}
          overlay = Overlay.new
          warnings = [] of String
          return {overlay, warnings} if disabled
          path = resolve_path(home, explicit_path)
          if path
            if warning = permission_warning(path)
              warnings << warning
            end
            if result = parse_file(path)
              unless result.problems.empty?
                raise ConfigError.new("invalid .env #{path}: #{result.problems.join("; ")}")
              end
              overlay.load(result.entries)
              Log.info { "loaded #{result.entries.size} environment entries from #{path}" }
            end
          end
          {overlay, warnings}
        end

        # 读指定路径（已解析）：成功返回 Overlay，坏行抛 ConfigError；
        # `SEBAS_ENV_FILE` 与默认 `<home>/.env` 的解析由 PathContext 完成。
        def load_path(path : Path?) : {Overlay, Array(String)}
          overlay = Overlay.new
          warnings = [] of String
          return {overlay, warnings} unless path
          if warning = permission_warning(path)
            warnings << warning
          end
          if result = parse_file(path)
            unless result.problems.empty?
              raise ConfigError.new("invalid .env #{path}: #{result.problems.join("; ")}")
            end
            overlay.load(result.entries)
            Log.info { "loaded #{result.entries.size} environment entries from #{path}" }
          end
          {overlay, warnings}
        end

        # `.env` 路径解析：显式值（相对 CWD 绝对化；`~` 不展开，路径层不猜）
        # 优先；否则环境变量 `SEBAS_ENV_FILE`；否则 `<home>/.env`。
        # 返回 nil 表示不读（显式 `--no-env-file` 由调用方处理）。
        # 存在性回退（项目目录 `./config.yaml` + `./.env` 的 legacy 场景）由
        # PathContext.resolve 用同一 exists 注入判定，纯函数这里不做文件系统探测。
        def resolve_path(home : Path, explicit_path : String?, env : Hash(String, String)? = nil) : Path?
          get = ->(key : String) { env ? env[key]? : ENV[key]? }
          raw = explicit_path || get.call("SEBAS_ENV_FILE")
          if raw
            return if raw.strip.empty?
            return Path[raw].expand(base: Path[Dir.current])
          end
          Path[home, ".env"]
        end
      end
    end
  end
end
