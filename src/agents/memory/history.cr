# frozen_string_literal: true

require "time"
require "./store"

module Sebas
  module Agents
    module Memory
      # HISTORY.md turn 收尾追加（M11.3-WP3 #958，契约 §4.3 / E8）：
      # 一行含 RFC3339 时间、会话键的渠道与对话目标、user / agent 文本各截前 N 字符。
      # 只由宿主 turn 收尾调用；tool / system 行不在输入内；fork_child 由调用方排除。
      module History
        def self.truncate(text : String?, limit : Int32) : String
          value = (text || "").gsub(/\r?\n/, " ")
          return value if limit <= 0 || value.size <= limit
          value[0, limit]
        end

        # session_key = agent:<agent_id>:<account_id>:<channel_type>:<peer>；
        # peer 可能含冒号，split(5) 保留完整第五段。
        def self.channel_and_peer(session_key : String) : {String, String}
          parts = session_key.split(':', 5)
          {parts[3]? || "", parts[4]? || ""}
        end

        def self.format(session_key : String, user_text : String?, agent_text : String?,
                        entry_chars : Int32 = Settings::DEFAULT_HISTORY_ENTRY_CHARS,
                        now : Time = Time.utc) : String
          channel, peer = channel_and_peer(session_key)
          user = truncate(user_text, entry_chars)
          agent = truncate(agent_text, entry_chars)
          "#{now.to_rfc3339} channel=#{channel} peer=#{peer} user=#{user} agent=#{agent}"
        end

        # 追加到 agents_root/<id>/HISTORY.md；超过 max_lines 丢最旧。
        # 失败直接上抛，由调用方（异步收尾）只记日志。
        def self.append(agent_dir : Path | String, session_key : String,
                        user_text : String?, agent_text : String?,
                        entry_chars : Int32 = Settings::DEFAULT_HISTORY_ENTRY_CHARS,
                        max_lines : Int32 = Settings::DEFAULT_HISTORY_MAX_LINES,
                        now : Time = Time.utc) : Nil
          line = format(session_key, user_text, agent_text, entry_chars, now)
          Store.new(agent_dir).append_history(line, max_lines: max_lines)
        end

        def self.append(agent_dir : Path | String, session_key : String,
                        user_text : String?, agent_text : String?,
                        settings : Settings::HistorySettings,
                        now : Time = Time.utc) : Nil
          append(agent_dir, session_key, user_text, agent_text,
            settings.entry_chars, settings.max_lines, now)
        end

        def self.record(agent_dir : Path | String, session_key : String,
                        user_text : String?, agent_text : String?,
                        settings : Settings::HistorySettings,
                        now : Time = Time.utc) : Nil
          append(agent_dir, session_key, user_text, agent_text, settings, now)
        end
      end
    end
  end
end
