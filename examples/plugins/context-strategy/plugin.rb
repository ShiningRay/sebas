# Context Strategy 示例插件（M12.7-WP5 #1158）
#
# 组合策略：宿主摘要/不可删段 + 最近消息窗口 + FTS5 记忆检索（经宿主受控
# capability context.retrieval）+ 确定性压缩摘要。插件不读写文件/网络/环境
# 变量，不持有凭据；所有持久化、预算、审计与提交均归宿主。

def context_recent_window
  configured = $config["recent_messages"]
  if configured.is_a?(Integer) && configured > 0
    return configured
  end
  window = $payload["history_window"]
  if window.is_a?(Integer) && window > 0
    return window
  end
  8
end

def context_max_items
  configured = $config["max_retrieval_items"]
  if configured.is_a?(Integer) && configured > 0
    return configured
  end
  3
end

def context_retrieval_enabled
  configured = $config["retrieval_enabled"]
  return configured if configured == true || configured == false
  true
end

def context_excerpt(text, max_chars)
  value = text.to_s
  if value.size > max_chars
    return "(long message omitted)"
  end
  value
end

def context_summarize_older(older)
  first = older[0]
  last = older[older.size - 1]
  first_text = context_excerpt(first["content"], 120)
  last_text = context_excerpt(last["content"], 120)
  "Earlier conversation summary (" + older.size.to_s + " messages): from " +
    first_text + " ... to " + last_text
end

def context_retrieve(query)
  return [] unless context_retrieval_enabled
  text = query.to_s
  return [] if text.strip.empty?
  result = capability("context.retrieval", {
    "query" => text,
    "limit" => context_max_items,
  })
  unless result.is_a?(Hash) && result["ok"] == true
    code = "retrieval_failed"
    if result.is_a?(Hash) && result["error_code"].is_a?(String)
      code = result["error_code"]
    end
    raise SebasPluginError.new(code, "context retrieval failed")
  end
  items = result["items"]
  items.is_a?(Array) ? items : []
end

on_action "context.build" do |payload|
  messages = []

  mandatory = payload["mandatory_segments"]
  if mandatory.is_a?(Array)
    mandatory.each do |segment|
      role = segment["role"]
      role = "system" unless role.is_a?(String) && !role.empty?
      messages << {
        "role" => role,
        "content" => segment["content"].to_s,
        "message_id" => segment["message_id"],
        "source_message_ids" => [],
        "mandatory" => true,
        "segment" => segment["kind"].to_s,
      }
    end
  end

  history = payload["history"]
  history = [] unless history.is_a?(Array)
  window = context_recent_window
  recent_start = history.size > window ? history.size - window : 0

  if recent_start > 0
    older = []
    index = 0
    while index < recent_start
      older << history[index]
      index = index + 1
    end
    messages << {
      "role" => "system",
      "content" => context_summarize_older(older),
      "message_id" => "plugin:summary",
      "source_message_ids" => [],
      "mandatory" => false,
      "segment" => nil,
    }
  end

  current_input = payload["current_input"].to_s
  items = context_retrieve(current_input)
  if items.size > 0
    lines = []
    items.each do |item|
      lines << "[" + item["id"].to_s + "] " + item["content"].to_s
    end
    messages << {
      "role" => "system",
      "content" => "Retrieved context:\n" + lines.join("\n"),
      "message_id" => "plugin:retrieval",
      "source_message_ids" => [],
      "mandatory" => false,
      "segment" => nil,
    }
  end

  index = recent_start
  while index < history.size
    row = history[index]
    row_id = row["id"]
    messages << {
      "role" => row["role"].to_s,
      "content" => row["content"].to_s,
      "message_id" => row_id,
      "source_message_ids" => row_id.is_a?(String) ? [row_id] : [],
      "mandatory" => false,
      "segment" => nil,
    }
    index = index + 1
  end

  represented = false
  if messages.size > 0 && !current_input.empty?
    last = messages[messages.size - 1]
    if last["role"] == "user"
      last_content = last["content"].to_s
      suffix = "\n" + current_input
      if last_content == current_input ||
         (last_content.size >= suffix.size &&
          last_content[last_content.size - suffix.size, suffix.size] == suffix)
        represented = true
      end
    end
  end
  unless represented || current_input.empty?
    messages << {
      "role" => "user",
      "content" => current_input,
      "message_id" => "current_input",
      "source_message_ids" => [],
      "mandatory" => false,
      "segment" => nil,
    }
  end

  react = payload["react_messages"]
  if react.is_a?(Array)
    react.each do |message|
      source_ids = message["source_message_ids"]
      source_ids = [] unless source_ids.is_a?(Array)
      messages << {
        "role" => message["role"].to_s,
        "content" => message["content"].to_s,
        "message_id" => message["message_id"],
        "source_message_ids" => source_ids,
        "mandatory" => message["mandatory"] == true,
        "segment" => message["segment"],
      }
    end
  end

  {
    "messages" => messages,
    "referenced_memory_ids" => [],
    "diagnostics" => {},
  }
end

on_action "context.compact" do |payload|
  messages = payload["messages"]
  messages = [] unless messages.is_a?(Array)
  source_ids = []
  messages.each do |message|
    message_id = message["id"]
    if message_id.is_a?(String) && !message_id.empty?
      source_ids << message_id
    end
  end
  summary = "Summary of " + messages.size.to_s + " messages"
  if messages.size > 0
    tail = messages[messages.size - 1]["content"].to_s.strip
    if !tail.empty? && tail.size <= 300
      summary = summary + ": " + tail
    end
  end
  retained = messages.size < 2 ? messages.size : 2
  dropped = messages.size - retained
  first_retained = nil
  if retained > 0
    first_retained = messages[messages.size - retained]["id"]
  end
  {
    "summary" => summary,
    "summary_version" => "context-strategy.compactor.v1",
    "retention_boundary" => {
      "first_retained_message_id" => first_retained,
      "retained_messages" => retained,
      "dropped_messages" => dropped,
    },
    "source_message_ids" => source_ids,
  }
end
