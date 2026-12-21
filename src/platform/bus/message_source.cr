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
      # 重复；落转录时由 MessageSource.of 合成完整来源。全部可选、尾置默认 nil——
      # 不填的渠道零改动，旧 payload 反序列化零改动。
      #
      # - chat_type：会话形态——p2p（一对一）/ group（多人）/ channel（Slack 频道）
      #   或渠道原值；未知留 nil
      # - sender：消息作者标识（群聊 / 频道里 ≠ peer 的那位）；私聊即 peer 时可省
      # - subject：邮件主题等渠道侧标题
      record SourceContext,
        chat_type : String? = nil,
        sender : String? = nil,
        subject : String? = nil do
        include ::JSON::Serializable
      end

      # 完整来源（transcripts.source 列的 JSON 形态；LLM 消息来源标记的唯一出处）
      record MessageSource,
        channel : String,
        account : String,
        peer : String,
        chat_type : String? = nil,
        sender : String? = nil,
        subject : String? = nil do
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
            context.try(&.chat_type), context.try(&.sender), context.try(&.subject))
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
          text = value.gsub(/[\s\p{Cc}\p{Zl}\p{Zp}\x{202A}-\x{202E}\x{2066}-\x{2069}]+/, " ").strip
          text = text[0, TAG_VALUE_MAX] + "…" if text.size > TAG_VALUE_MAX
          text.gsub('%', "%25").gsub('[', "%5B").gsub(']', "%5D")
        end

        # LLM 消息首行的来源标记：`[source channel=… account=… peer=… …]`。
        # 空值不出现；sender 与 peer 相同（私聊）时不重复；主题加引号转义。
        # time 为转写行时刻（调用方传入），工具回读等已自带时间的场景不传。
        def tag(time : String? = nil) : String
          String.build do |io|
            io << "[source"
            io << " channel=" << unquoted(channel)
            io << " account=" << unquoted(account)
            io << " peer=" << unquoted(peer)
            field(io, "chat", chat_type)
            field(io, "sender", sender == peer ? nil : sender)
            subject.try { |text| io << " subject=" << MessageSource.clean(text).inspect }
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
