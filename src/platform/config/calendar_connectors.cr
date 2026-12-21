# 只读镜像连接器配置面（calendar.connectors，接 M6.0–M6.3 已就绪的适配器与引擎）。
#
# 契约：docs/design/proposals/calendar-adapter-contract.md §7（隐私档默认 busy_only）、
# §9.13（连接器配置面与 gateway 装配）。与写侧 calendar.projection 同口径：配置文件
# 只登记「从哪读」与 vault 键名，凭据本身落 vault 命名空间 calendar/<account>/。
module Sebas
  module Platform
    module Config
      # 同步节奏：轮询间隔对所有连接器统一（连接器为空时该段无副作用）
      class CalendarSyncConfig
        include YAML::Serializable

        MIN_POLL_INTERVAL_SECONDS     =  30
        DEFAULT_POLL_INTERVAL_SECONDS = 900

        getter poll_interval_seconds : Int32 = DEFAULT_POLL_INTERVAL_SECONDS

        def initialize
        end

        def errors : Array(String)
          return [] of String if poll_interval_seconds >= MIN_POLL_INTERVAL_SECONDS
          ["calendar.sync.poll_interval_seconds 不得小于 #{MIN_POLL_INTERVAL_SECONDS}（收到 #{poll_interval_seconds}）"]
        end

        def interval : Time::Span
          poll_interval_seconds.seconds
        end
      end

      # 观测时间窗 [from, to)：两端均为 UTC 日界，to 是闭开区间的排他端。
      # Graph 的 calendarView/delta 必须声明时间窗，且窗口编进 cursor_scope——
      # 滚动窗口每轮都变会让增量退化成每轮全量，所以窗口只认固定日期。
      # YAML 里 `2026-01-01` 不加引号会被解析成时间戳，加引号是字符串，两种都收。
      class ConnectorWindowConfig
        include YAML::Serializable

        getter from : String | Time
        getter to : String | Time

        def initialize(@from : String | Time = "", @to : String | Time = "")
        end

        def errors(prefix : String) : Array(String)
          out = [] of String
          f = parse_bound(from)
          t = parse_bound(to)
          out << "#{prefix}.from 必须是 YYYY-MM-DD（收到 #{from.inspect}）" if f.nil?
          out << "#{prefix}.to 必须是 YYYY-MM-DD（收到 #{to.inspect}）" if t.nil?
          if f && t && f >= t
            out << "#{prefix}.from 必须早于 to（收到 #{from} .. #{to}）"
          end
          out
        end

        # 装配期取用；加载期校验（errors）已拒绝非法值，到这里仍解不出只能是绕过了加载器
        def from_time : Time
          parse_bound(from) || invalid_bound("from", from)
        end

        def to_time : Time
          parse_bound(to) || invalid_bound("to", to)
        end

        private def invalid_bound(name : String, value : String | Time) : Time
          raise ArgumentError.new("时间窗 #{name}=#{value.inspect} 不是 YYYY-MM-DD")
        end

        private def parse_bound(value : String | Time) : Time?
          return value.to_utc if value.is_a?(Time)
          return if value.strip.empty?
          Time.parse(value.strip, "%Y-%m-%d", Time::Location::UTC)
        rescue Time::Format::Error | ArgumentError
          nil
        end
      end

      # 凭据指针（不含秘密）：条目名指向 vault 的 calendar/<account>/ 命名空间。
      class ConnectorAuthConfig
        include YAML::Serializable

        # 给出即走 OAuth refresh_token 刷新（RFC 6749 §6），vault 需备
        # client_id / client_secret / refresh_token 三件；留空则取静态 access_token
        getter token_url : String?
        # 刷新请求的可选 scope 参数（Microsoft v2 端点通常需要显式带上）
        getter scope : String?
        # 静态凭据在 vault 内的条目名；缺省随 provider：caldav → password，其余 → access_token
        getter credential : String?

        def initialize
        end

        def oauth? : Bool
          url = token_url
          !(url.nil? || url.strip.empty?)
        end
      end

      # 只读镜像连接器：一个外部账户一条，深度 1（只读镜像与观察，零写回）。
      class ConnectorConfig
        include YAML::Serializable

        PROVIDERS        = %w[caldav google microsoft]
        PRIVACY_PROFILES = %w[busy_only details]
        LOOPBACK_HOSTS   = {"localhost", "127.0.0.1", "::1", "[::1]"}

        getter account : String
        getter provider : String = "caldav"
        getter? enabled : Bool = true
        # 隐私档（契约 §7）：busy_only 只出忙闲与通用标签；details 才在管理面显示标题
        getter privacy : String = "busy_only"
        getter base_url : String?
        # CalDAV：日历家目录路径；Google Calendar 自家 CalDAV 端点不回应
        # current-user-principal，需直接指到集合所在路径
        getter calendar_home_path : String = "/"
        # Microsoft Graph：邮箱或 `me`
        getter mailbox : String?
        getter? include_todo : Bool = true
        getter username : String?
        # 集合白名单（collection_id 精确匹配）；留空 = 同步 list_collections 返回的全部集合
        getter collections : Array(String) = [] of String
        getter auth : ConnectorAuthConfig = ConnectorAuthConfig.new
        getter window : ConnectorWindowConfig?

        def initialize
          @account = ""
        end

        # 声明错误清单（加载期汇总上报；逐项独立，互不短路）
        def errors : Array(String)
          prefix = "calendar.connectors[#{account}]"
          enum_errors + endpoint_errors(prefix) + path_errors(prefix) + auth_errors(prefix) + window_errors(prefix)
        end

        private def enum_errors : Array(String)
          out = [] of String
          out << "calendar.connectors[].account 不能为空" if account.strip.empty?
          unless PROVIDERS.includes?(provider)
            out << "calendar.connectors[#{account}].provider 必须是 #{PROVIDERS.join("/")}（收到 #{provider}）"
          end
          unless PRIVACY_PROFILES.includes?(privacy)
            out << "calendar.connectors[#{account}].privacy 必须是 #{PRIVACY_PROFILES.join("/")}（收到 #{privacy}）"
          end
          out
        end

        private def endpoint_errors(prefix : String) : Array(String)
          url = base_url
          if url.nil? || url.strip.empty?
            return provider == "caldav" ? ["#{prefix}.base_url 不能为空（CalDAV 必须显式给出服务端地址）"] : [] of String
          end
          return [] of String if https_or_loopback?(url)
          ["#{prefix}.base_url 必须是 https:// 或回环 http（收到 #{url}）"]
        end

        private def path_errors(prefix : String) : Array(String)
          out = [] of String
          if calendar_home_path.strip.empty? || !calendar_home_path.starts_with?("/")
            out << "#{prefix}.calendar_home_path 必须以 / 开头（收到 #{calendar_home_path.inspect}）"
          end
          if (box = mailbox) && box.strip.empty?
            out << "#{prefix}.mailbox 给出时不能为空"
          end
          out << "#{prefix}.collections 含空条目" if collections.any?(&.strip.empty?)
          out
        end

        private def auth_errors(prefix : String) : Array(String)
          return [] of String unless auth.oauth?
          return [] of String if https_or_loopback?(auth.token_url.to_s)
          ["#{prefix}.auth.token_url 必须是 https:// 或回环 http（禁止明文发送 client_secret）"]
        end

        private def window_errors(prefix : String) : Array(String)
          declared = window
          declared ? declared.errors("#{prefix}.window") : [] of String
        end

        def privacy_details? : Bool
          privacy == "details"
        end

        # 静态凭据在 vault 内的条目名
        def credential_name : String
          name = auth.credential
          return name unless name.nil? || name.strip.empty?
          provider == "caldav" ? "password" : "access_token"
        end

        # 装配变化检测用（热更新比较；不含秘密——配置面本来就没有秘密）
        def signature : String
          window_sig = window ? "#{window.try(&.from)}..#{window.try(&.to)}" : "-"
          [
            provider, account, enabled?.to_s, privacy, base_url.to_s, calendar_home_path,
            mailbox.to_s, include_todo?.to_s, username.to_s, collections.join(","),
            auth.token_url.to_s, auth.scope.to_s, auth.credential.to_s, window_sig,
          ].join("|")
        end

        # CWE-319 同口径：非回环地址必须 https（回环 http 供进程内假服务与本地自托管）
        def https_or_loopback?(url : String) : Bool
          return false if url.includes?("userinfo@")
          return true if url.starts_with?("https://")
          return false unless url.starts_with?("http://")
          LOOPBACK_HOSTS.includes?(uri_host(url).to_s.downcase)
        end

        private def uri_host(url : String) : String?
          ::URI.parse(url).hostname
        rescue ::URI::Error | ArgumentError
          nil
        end
      end
    end
  end
end
