path = "tools/agents/lib/sebas_agents/lease.rb"
src = File.read(path)
old = <<-'OLD'
    # 解析一条 GitHub 评论（{id, user:{login}, body} 形状）。
    # 非租约评论返回 nil；带 marker 的评论必须含合法 JSON 凭据且字段闭集，
    # 否则按 fail-closed 上抛 InvalidPlan（内容被篡改不可静默忽略）。
    def parse_comment(comment)
      body = comment["body"].to_s
      return nil unless body.include?(MARKER)
OLD
new = <<-'NEW'
    # 解析一条 GitHub 评论（{id, user:{login}, body} 形状）。
    # 非租约评论返回 nil。租约评论的认定 = marker 与 ```json sebas-lease 代码
    # 围栏**同时**在场（#390：triage/人工评论会 inline 引用 marker 字样描述
    # 租约状态，只认 marker 会劫持 lookup）。带围栏但凭据缺失/畸形仍按
    # fail-closed 上抛 InvalidPlan——真实租约被篡改不可静默忽略。
    def parse_comment(comment)
      body = comment["body"].to_s
      return nil unless body.include?(MARKER)
      return nil unless body.include?("```json sebas-lease")
OLD
raise "parse_comment head not found" unless src.include?(old)
src = src.sub(old, new)
File.write(path, src)
puts "lease lookup tightened"
