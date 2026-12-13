require "set"

# 协作式取消标记（M9.2-WP3 #710，proposal §3.9）。
#
# 进程内状态，不新增库列/表：`runs.cancel` 登记标记，执行循环在每个动作
# 开始前查一次；命中即不再开始后续动作，当前动作允许跑完（不可逆动作不
# 半途打断），终态由引擎落 `stopped`。
#
# 为什么不落库：取消是「对本进程执行权的一次请求」，跨进程无意义（lease
# 语义不变）；重启后标记丢失由 `resume_interrupted` 的恢复裁决收口。
module Sebas
  module Orchestration
    class RunCancellations
      def initialize
        @mutex = Mutex.new
        @runs = Set(String).new
      end

      # 登记取消请求；返回 true 表示本次是新登记（false = 已在集合中）。
      def request(run_id : String) : Bool
        @mutex.synchronize do
          return false if @runs.includes?(run_id)

          @runs.add(run_id)
          true
        end
      end

      def cancelled?(run_id : String) : Bool
        @mutex.synchronize { @runs.includes?(run_id) }
      end

      # 终态落库后清理标记：不清理会让已结束的 run 永久占着集合条目。
      def clear(run_id : String) : Nil
        @mutex.synchronize { @runs.delete(run_id) }
      end
    end
  end
end
