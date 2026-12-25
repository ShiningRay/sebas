# 消息来源元数据：Agent 此前只看到裸正文，无从得知消息经哪个渠道、哪个账号、
# 谁发来（同一 Agent 挂多渠道时尤其失明）。来源分两层：
#
# - SourceContext：适配器在入站处选填的补充事实（会话形态 / 作者 / 标题）；
# - MessageSource：完整来源（渠道 / 账号 / peer + 补充事实），落 transcripts.source，
#   构造 provider 消息时渲染成首行来源标记。
#
# 原始正文永不改写：来源是转写行旁的结构化列，正文列、session.read 与管理面
# 读到的仍是用户原话。
require "json"

module Sebas
  module Platform
    module Bus
      # 来源上下文：渠道 / 账号 / peer 三元组由 InboundMessage 主字段承载，不在此
      # 重复；落转录时由 MessageSource.of 合成完整来源。全部可选、尾置默认 nil。
      #
      # - conversation_type：p2p / group / local / unknown
      # - sender_id：消息作者标识；thread_id：会话内线程；subject：邮件主题
      # - sender_name：发送者显示名（入站自带：email / telegram / dingtalk；其它渠道经 NameLookup 缓存补齐，缺省 nil）
      record SourceContext,
        conversation_type : String? = nil,
        sender_id : String? = nil,
        thread_id : String? = nil,
        subject : String? = nil,
        sender_name : String? = nil do
        # 平台原始类型统一为四个闭合值；旧队列的 chat_type 可能仍带 channel/private 等原值。
        def self.normalize_conversation_type(raw : String?) : String
          value = raw.try { |text| text.valid_encoding? ? text : text.scrub }
          case value.try(&.strip.downcase)
          when "p2p", "private", "single"       then "p2p"
          when "group", "supergroup", "channel" then "group"
          when "local"                          then "local"
          else                                       "unknown"
          end
        end

        # 旧队列 / 旧转写只写 chat_type / sender；读时兼容，写时只用新键名。
        def initialize(pull : ::JSON::PullParser)
          @conversation_type = nil
          @sender_id = nil
          @thread_id = nil
          @subject = nil
          @sender_name = nil
          pull.read_object do |key|
            case key
            when "conversation_type", "chat_type"
              raw_type = pull.read_null_or { pull.read_string }
              @conversation_type = raw_type.try { |value| SourceContext.normalize_conversation_type(value) }
            when "sender_id", "sender"
              @sender_id = pull.read_null_or { pull.read_string }
            when "thread_id"
              @thread_id = pull.read_null_or { pull.read_string }
            when "subject"
              @subject = pull.read_null_or { pull.read_string }
            when "sender_name"
              @sender_name = pull.read_null_or { pull.read_string }
            else
              pull.skip
            end
          end
        end

        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            @conversation_type.try { |value| json.field "conversation_type", value }
            @sender_id.try { |value| json.field "sender_id", value }
            @thread_id.try { |value| json.field "thread_id", value }
            @subject.try { |value| json.field "subject", value }
            @sender_name.try { |value| json.field "sender_name", value }
          end
        end
      end

      # 完整来源（transcripts.source 列的 JSON 形态；LLM 消息来源标记的唯一出处）
      record MessageSource,
        channel : String,
        account : String,
        peer : String,
        conversation_type : String? = nil,
        sender_id : String? = nil,
        thread_id : String? = nil,
        subject : String? = nil,
        sender_name : String? = nil do
        include ::JSON::Serializable

        # 来源标记里单个值的字符上限（编码前计）：主题 / 标识异常长时截断，标记
        # 不撑爆上下文
        TAG_VALUE_MAX = 120

        # 未加引号的值（key=value）额外编码的字符：空格是字段分隔，引号与反斜杠是
        # 主题引号语法的转义符，等号是键值分隔
        UNQUOTED_ESCAPE = {" " => "%20", '"' => "%22", "\\" => "%5C", "=" => "%3D"}

        # 内部渠道的账号段：协作、分身、子任务（internal）与 hook（hooks）会话不是
        # 外部消息来源
        INTERNAL_ACCOUNTS = {"internal", "hooks"}

        # 入站事件 → 完整来源：三元组取自主字段，其余取适配器给的上下文
        def self.of(event : InboundMessage) : MessageSource
          context = event.source
          new(event.channel_type, event.account_id, event.peer,
            context.try(&.conversation_type), context.try(&.sender_id),
            context.try(&.thread_id), context.try(&.subject),
            context.try(&.sender_name))
        end

        # #924 已落库的 transcripts.source 用旧键名；读兼容但不回写旧键。
        def self.from_json(string : String) : MessageSource
          node = ::JSON.parse(string)
          raw_conversation_type = node["conversation_type"]?.try(&.as_s?) || node["chat_type"]?.try(&.as_s?)
          conversation_type = raw_conversation_type.try { |value| SourceContext.normalize_conversation_type(value) }
          sender_id = node["sender_id"]?.try(&.as_s?) || node["sender"]?.try(&.as_s?)
          channel = node["channel"]?.try(&.as_s?)
          account = node["account"]?.try(&.as_s?)
          peer = node["peer"]?.try(&.as_s?)
          unless channel && account && peer
            raise ::JSON::ParseException.new("Invalid transcript source", 0, 0)
          end
          new(
            channel: channel,
            account: account,
            peer: peer,
            conversation_type: conversation_type,
            sender_id: sender_id,
            thread_id: node["thread_id"]?.try(&.as_s?),
            subject: node["subject"]?.try(&.as_s?),
            sender_name: node["sender_name"]?.try(&.as_s?),
          )
        end

        # 其它渠道（sender_name 为 nil）不写出该键，保持既有 transcripts.source
        # JSON 形状零变化；其余可选字段仍沿用原 JSON::Serializable 的 null 输出。
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "channel", channel
            json.field "account", account
            json.field "peer", peer
            json.field "conversation_type", conversation_type
            json.field "sender_id", sender_id
            json.field "thread_id", thread_id
            json.field "subject", subject
            if name = sender_name
              json.field "sender_name", name
            end
          end
        end

        # 五段会话键 → 来源三元组（迁移 v20 存量回填用）：键即 admission 时的
        # 路由结果，按键回填与写路径同源。非五段键、内部渠道、任一段为空返回 nil。
        def self.from_session_key(session_key : String) : MessageSource?
          parts = session_key.split(":", 5)
          return unless parts.size == 5 && parts[0] == "agent"
          return if INTERNAL_ACCOUNTS.includes?(parts[2])
          return if parts.any?(&.empty?)
          new(parts[3], parts[2], parts[4])
        end

        # 值归一：控制符、换行与双向覆盖符压成单空格后折叠——标记恒为单行，正文
        # 无法借多行值伪造标记行；超长截断；最后把 `[` `]` 与裸 `%` 百分号编码——
        # 值里不出现标记边界，外部字段（邮件主题、地址、平台 ID）伪造不出第二个边界。
        def self.clean(value : String) : String
          safe = value.valid_encoding? ? value : value.scrub
          text = safe.gsub(/[\s\p{Cc}\p{Zl}\p{Zp}\x{202A}-\x{202E}\x{2066}-\x{2069}]+/, " ").strip
          text = text[0, TAG_VALUE_MAX] + "…" if text.size > TAG_VALUE_MAX
          text.gsub('%', "%25").gsub('[', "%5B").gsub(']', "%5D")
        end

        # LLM 消息首行的来源标记：`[source channel=… account=… peer=… …]`。
        # 空值不出现；sender 与 peer 相同（私聊）时不重复；主题与 sender_name 加引号转义。
        # time 为转写行时刻（调用方传入），工具回读等已自带时间的场景不传。
        def tag(time : String? = nil) : String
          String.build do |io|
            io << "[source"
            io << " channel=" << unquoted(channel)
            io << " account=" << unquoted(account)
            io << " peer=" << unquoted(peer)
            field(io, "chat", conversation_type)
            field(io, "sender", sender_id == peer ? nil : sender_id)
            subject.try { |text| io << " subject=" << MessageSource.clean(text).inspect }
            if name = sender_name
              cleaned = MessageSource.clean(name)
              io << " sender_name=" << cleaned.inspect unless cleaned.empty?
            end
            field(io, "time", time)
            io << ']'
          end
        end

        # 未加引号的值：clean 之后再编码空格 / 引号 / 反斜杠 / 等号——值内不出现
        # 任何字段或标记定界符
        private def unquoted(value : String) : String
          MessageSource.clean(value).gsub(/[\s"\\=]/) { |char| UNQUOTED_ESCAPE[char]? || char }
        end

        private def field(io : String::Builder, key : String, value : String?) : Nil
          return if value.nil? || value.strip.empty?
          io << ' ' << key << '=' << unquoted(value)
        end
      end
    end
  end
end
