require "log"

module Sebas
  # 统一日志根（design.md §4.1）：所有子模块一律经实例方法 `Sebas::Log.for("<layer>")`
  # 派生为 "sebas.<layer>"（父源前缀由 Log#for 自动拼接）。不要再手写 "sebas." 前缀——
  # 那会得到 "sebas.sebas.<layer>"，被日志绑定按整段前缀匹配时静默丢弃。
  Log = ::Log.for("sebas")

  # Debug 日志用文本预览：把正文截断到至多 limit 个字符，再用 inspect 转义成
  # 单行（防止换行/控制字符打散日志行）。只在已启用的 debug 日志块里调用，
  # 否则长消息也会被完整扫描。注意：debug 级别会输出消息正文，排障完请调回 info。
  def self.debug_text(text : String, limit : Int32 = 800) : String
    shown = text.size <= limit ? text : "#{text.chars.first(limit).join}…(len=#{text.size})"
    shown.inspect
  end

  # Debug 日志用多条消息预览：保留最近 keep 条（默认 12），每条正文至多 limit
  # 个字符；只保留 role 与正文，不输出工具调用参数等其它字段。
  def self.debug_messages(messages : Enumerable({String, String}),
                          keep : Int32 = 12, limit : Int32 = 200) : String
    all = messages.to_a
    shown = keep > 0 && all.size > keep ? all.last(keep) : all
    omitted = all.size - shown.size
    prefix = omitted > 0 ? "…(前 #{omitted} 条省略) " : ""
    prefix + shown.map { |(role, content)| "#{role}: #{debug_text(content, limit)}" }.join(" | ")
  end
end
