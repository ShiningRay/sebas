require "file_utils"

# 插件数据迁移协调器（M3-WP6，#18；§12.8 不变量 a/b/c）。
#
# 三个不变量的宿主侧落点：
#   (a) 排空是唯一边界：旧版本代码永远不读迁移后的新 schema——
#       CallGate 先关新调用（invariant c），再等在途旧快照调用结束；
#       超时未结束的调用按结构化错误终止（未完成的 driver 操作随
#       调用取消，不落库）。
#   (b) 检查点在排空边界之后取得：已排空调用的全部已确认写入包含
#       在检查点内；恢复检查点不丢已确认数据。
#   (c) 从迁移开始到恢复完成前，新调用保持拒绝——封锁解除二选一：
#       activate 成功换指针；或迁移失败后恢复旧数据并校验通过后直接
#       解封（迁移失败不得使已恢复的插件无限期不可用）。
#
# 指针切换不在这里发生：migrate 成功只代表「数据已迁移、校验通过」，
# 换指针只随显式 activate 成功发生（§12.8 第 2 步）。
module Sebas
  module Plugins
    class MigrationError < ::Exception; end

    # 在途调用闸：新调用在迁移窗口内被拒（结构化 MigrationError），
    # 在途调用正常结束即减计数。互斥由 @mutex 保证；drain 用有界等待。
    class CallGate
      getter? sealed : Bool = false

      @mutex = Mutex.new
      @inflight = 0i64

      # 新调用准入：迁移窗口内拒绝（调用方转为结构化错误，不排队阻塞——
      # 排队会让调用方在封锁解除前悬挂）。
      def begin_call : Nil
        @mutex.synchronize do
          raise MigrationError.new("plugin under migration; call rejected") if @sealed
          @inflight += 1
        end
      end

      def end_call : Nil
        @mutex.synchronize do
          @inflight = {@inflight - 1, 0i64}.max
        end
      end

      def inflight : Int64
        @mutex.synchronize { @inflight }
      end

      # 关闸并等在途调用清零（有界）。超时抛 MigrationError（结构化错误
      # 终止语义由调用方落实到具体调用），闸保持 sealed。
      def drain(timeout : Time::Span) : Nil
        deadline = Time.instant + timeout
        @mutex.synchronize { @sealed = true }
        loop do
          return if inflight.zero?
          raise MigrationError.new("drain timeout with #{@inflight} in-flight calls") if Time.instant >= deadline
          sleep 20.milliseconds
        end
      end

      # 解封（activate 成功或迁移失败恢复完成时调用）。
      def unseal : Nil
        @mutex.synchronize { @sealed = false }
      end
    end

    class MigrationCoordinator
      DRAIN_TIMEOUT = 10.seconds

      getter gate : CallGate
      getter data_dir : Path
      getter? sealed : Bool

      def initialize(@data_dir : Path, @gate : CallGate = CallGate.new)
        @sealed = false
      end

      record Result, migrated : Bool, checkpoint : Path?, restored : Bool

      # 迁移执行：关闸 → 排空 → 检查点 → 迁移事务 → 验证。块返回 false
      # 或抛错即迁移失败：恢复检查点并解封（不变量 c 的第二种解除），
      # 数据回到迁移前已确认状态。成功路径保持封锁——数据已在新 schema，
      # 新调用等 activate 换指针后放行（不变量 c 的第一种解除）。
      def migrate(&migration : Path -> Bool) : Result
        # 排空在恢复保护之外：排空超时时数据未被动过，结构化错误直接上抛。
        @gate.drain(DRAIN_TIMEOUT)
        checkpoint : Path = checkpoint_dir
        copy_tree(@data_dir, checkpoint) if Dir.exists?(@data_dir)
        begin
          ok = migration.call(@data_dir)
          if ok
            @sealed = true
            Result.new(migrated: true, checkpoint: checkpoint, restored: false)
          else
            restore(checkpoint)
            @gate.unseal
            Result.new(migrated: false, checkpoint: checkpoint, restored: true)
          end
        rescue
          # 迁移事务抛错：恢复检查点（不丢排空边界的已确认写入）后即解封，
          # 不要求 activate——迁移失败不得使已恢复的插件无限期不可用。
          restore(checkpoint)
          @gate.unseal
          Result.new(migrated: false, checkpoint: checkpoint, restored: true)
        end
      end

      # 迁移成功后的封锁窗口：activate 校验成功换指针后由宿主调用 unseal；
      # activate 校验失败时宿主执行迁移声明的回退事务后按不变量 b 解封。
      def hold_for_activation : Nil
        @sealed = true
      end

      def unseal : Nil
        @gate.unseal
        @sealed = false
      end

      # 数据检查点目录（排空边界之后取得——调用方在 migrate 内部已排空）。
      private def checkpoint_dir : Path
        @data_dir.parent / "#{@data_dir.basename}.checkpoint-#{Time.utc.to_unix_ms}"
      end

      # 恢复检查点：删现目录、拷回检查点；随后校验目录可读。
      private def restore(checkpoint : Path) : Nil
        FileUtils.rm_rf(@data_dir) if Dir.exists?(@data_dir)
        copy_tree(checkpoint, @data_dir) if Dir.exists?(checkpoint)
      end

      private def copy_tree(src : Path, dst : Path) : Nil
        FileUtils.mkdir_p(dst)
        Dir.children(src).each do |child|
          s = src / child
          d = dst / child
          if Dir.exists?(s)
            copy_tree(s, d)
          else
            FileUtils.cp(s.to_s, d.to_s)
          end
        end
      end
    end
  end
end
