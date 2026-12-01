require "file_utils"

# 开发目录 watch（M3-WP6，#18；§12.5/§12.7）：`sebas plugin dev <目录>`
# 的离线开发命令。监视 manifest/脚本改动并输出重载提示；语义由 dev
# registry 承载——每动作新进程、每次调用从盘读脚本，改动天然只影响
# 新调用，在途调用按旧快照结束（§12.5）。
#
# 生产不直接监视或加载任意 plugins/*.rb——watch 只服务于显式给出的
# 开发目录，不扫描任何运行目录。
module Sebas
  module Plugins
    class DevWatch
      WATCHED_SUFFIX = %w[.rb .json]

      getter dir : Path
      property interval : Time::Span

      def initialize(@dir : Path, @interval : Time::Span = 1.second)
        raise ArgumentError.new("dev watch dir not found: #{@dir}") unless Dir.exists?(@dir)
      end

      # 状态指纹：mtime 与 size 各自成字段，**不做位运算组合**。
      # 旧实现用 `mtime_ms ^ size` 把两个维度压成一个 Int64，存在数学碰撞：
      # `9 ^ 16 = 25`，故 mtime 相差 25ms 的两次写入（size 9 → 16）会得到
      # 相同指纹，变更被静默吞掉——Windows CI 上「改脚本 DevWatch 探测不到」
      # 即此（#401）。元组比较逐字段，无碰撞。
      record Fingerprint, mtime_ms : Int64, size : Int64

      # 单次扫描：返回 (路径 → 状态指纹) 快照。
      def snapshot : Hash(String, Fingerprint)
        acc = {} of String => Fingerprint
        collect(@dir, acc)
        acc
      end

      # 字面递归遍历（#314 review）：不用 Dir.glob——模式串里反斜杠是
      # 转义符（Windows 路径整树匹配为空），目录名中的 [1]、* 等还会被
      # 当成字符集/通配。each_child 保留原始路径，跨平台（含 UNC）语义
      # 一致：给定的就是字面目录，不是模式。
      private def collect(dir : Path, acc : Hash(String, Fingerprint)) : Nil
        Dir.each_child(dir.to_s) do |child|
          p = dir / child
          begin
            # 符号链接整体跳过：目录链接成环（ELOOP 会中断整个快照），
            # 文件链接超出开发目录边界（§12.5 dev 只服务显式目录）
            next if File.symlink?(p)
            if Dir.exists?(p)
              collect(p, acc)
            elsif WATCHED_SUFFIX.any? { |suffix| child.ends_with?(suffix) } && File.file?(p)
              info = File.info(p)
              acc[p.to_s] = Fingerprint.new(info.modification_time.to_unix_ms, info.size)
            end
          rescue File::Error
            # 条目在检查后被删：只跳过该条目，不中断同级遍历
          end
        end
      rescue File::Error
        # 目录本身在打开前消失：快照反映当前可见状态
      end

      # 对比两次快照，返回变更（新增/修改/删除）的相对路径列表。
      def changed(before : Hash(String, Fingerprint), after : Hash(String, Fingerprint)) : Array(String)
        out = [] of String
        after.each do |path, mtime|
          out << path if before[path]? != mtime
        end
        before.each do |path, _|
          out << "#{path} (deleted)" unless after[path]?
        end
        out.sort
      end

      # 阻塞循环：每 tick 对比快照，有变更即回调（重载提示由调用方输出）。
      # 进程被信号终止即退出——开发命令没有常驻退出协议。
      def run(&on_change : Array(String) -> Nil) : Nil
        snap = snapshot
        loop do
          sleep @interval
          fresh = snapshot
          diff = changed(snap, fresh)
          unless diff.empty?
            on_change.call(diff)
            snap = fresh
          end
        end
      end
    end
  end
end
