# e2e 清理登记（M6.9-WP1 #533）
#
# 写用例「建事件 → 读回 → 删除」最容易留下垃圾：断言失败就跳过删除，测试账号里
# 攒出一堆 `e2e-*` 对象。这里用「先登记、后执行」的做法：创建成功后立刻登记删除
# 动作，用例结束时统一跑一遍；单条清理失败只记原因，不掩盖原用例的失败结论。
module E2E
  class Cleanup
    record Entry, label : String, action : -> (Nil), required : Bool

    getter entries = [] of Entry

    # 登记一次清理动作。`required: true` 表示「清理失败要显式报出来」，
    # 用于真的往远端写了东西的场景。
    def register(label : String, required : Bool = true, &action : -> (Nil)) : Nil
      @entries << Entry.new(label: label, action: action, required: required)
    end

    # 执行全部清理，返回失败描述（空数组表示都成功了）。
    # 逆序执行：后建的对象先删，符合「先建先删」以外的常见习惯（引用关系更安全）。
    def run_all : Array(String)
      failures = [] of String
      @entries.reverse_each do |entry|
        entry.action.call
      rescue ex
        failures << "#{entry.label}: #{ex.message}" if entry.required
      end
      @entries.clear
      failures
    end

    def size : Int32
      @entries.size
    end
  end
end
