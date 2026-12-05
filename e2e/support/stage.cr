# e2e 阶段计数与报告落盘（M6.9-WP3 #535）
#
# 每个真机用例都按「阶段」推进：一个 `it` = 一个阶段。阶段抛错就原样冒泡（绝不用
# pending/skip 伪装通过），只在计数上加一笔；收尾时把计数写进 `E2E::Report`。
# 报告是否落盘由 `SEBAS_E2E_CASE_REPORT` 决定——`bin/run` 不读用例侧报告，显式给了
# 路径才写，免得误以为「跑了 --report 就有用例侧数据」。
require "./e2e"

module E2E
  class StageLog
    getter name : String
    getter cases : Int32 = 0
    getter passed : Int32 = 0
    getter failed : Int32 = 0
    getter notes : Array(String) = [] of String

    def initialize(@name : String)
    end

    # 执行一个阶段：成功 +1，失败 +1 后原样抛出（让 JUnit 看到 error/failure）。
    def stage(&) : Nil
      yield
      @cases += 1
      @passed += 1
    rescue ex
      @cases += 1
      @failed += 1
      raise ex
    end

    def note(text : String) : Nil
      @notes << text
    end

    # 收尾：先清理（即使阶段失败也要走到），再登记报告，按需落盘。
    # 清理里 required 项失败会在这里抛错，让 after_suite 把进程置红。
    def finish : Nil
      failures = E2E::Env.cleanup.run_all
      E2E::Env.report.add(@name, cases: @cases, passed: @passed, failed: @failed, notes: @notes)
      if path = ENV["SEBAS_E2E_CASE_REPORT"]?
        E2E::Env.report.write(path)
      end
      return if failures.empty?
      raise "e2e 清理失败：#{failures.join("; ")}"
    end
  end
end
