require "log"

# pid 文件（<data_dir>/gateway.pid）：gateway 启动前写、优雅停机后删，调用点在
# cli.cr（Gateway#run 前后），拆出独立模块以守住 gateway.cr 400 行拆分回归闸
# （#163）。作用：运维定位「该给哪个进程发信号」（kill $(cat data/gateway.pid)）。
# SIGKILL 场景文件必然残留属 pid 文件语义内；写入时对「指向活进程的残留」告警，
# 其余直接覆盖。注意：经 sebas.cr 的 platform/** 通配装载，不单独挂 require 链。
module Sebas
  module Platform
    module CLI
      module GatewayPidFile
        Log = Sebas::Log.for("gateway")

        def self.path(data_dir : Path) : Path
          data_dir / "gateway.pid"
        end

        def self.write(data_dir : Path) : Nil
          path = path(data_dir)
          if File.exists?(path)
            previous = File.read(path).strip.to_i?
            if previous && previous != Process.pid && Process.exists?(previous)
              Log.warn { "gateway.pid points to a live process (pid=#{previous}) — another gateway may still be running" }
            end
          end
          File.write(path, "#{Process.pid}\n")
          Log.info { "gateway pid file written (#{path}, pid=#{Process.pid})" }
        rescue ex
          Log.warn { "gateway pid file write failed: #{ex.message}" } # 非致命，不影响启动
        end

        def self.remove(data_dir : Path) : Nil
          File.delete(path(data_dir)) if File.exists?(path(data_dir))
        rescue ex
          Log.warn { "gateway pid file remove failed: #{ex.message}" }
        end
      end
    end
  end
end
