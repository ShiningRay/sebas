# frozen_string_literal: true

require "file_utils"
require "random/secure"
require "./layer"
require "./sensitive"
require "./settings"

module Sebas
  module Agents
    module Memory
      # 五层记忆文件的读写原语（M11.3-WP1 #956，契约 §4.1 / §4.6）：
      # 读取缺失层返回空且不建文件；整写一律临时文件 + rename 原子落盘（0o600）；
      # HISTORY 追加并按行数上限丢弃最旧条目；每日笔记文件名严格校验。
      class Store
        @@history_mutex = Mutex.new

        getter agent_dir : Path

        def initialize(agent_dir : Path | String)
          @agent_dir = Path[agent_dir]
        end

        def path(layer : Layer | String, date : String? = nil) : Path
          Memory.path(@agent_dir, layer, date)
        end

        def exists?(layer : Layer | String, date : String? = nil) : Bool
          File.exists?(path(layer, date))
        end

        # 层缺失返回空字符串，不报错、不建文件。
        def read(layer : Layer | String, date : String? = nil) : String
          read?(layer, date) || ""
        end

        def read?(layer : Layer | String, date : String? = nil) : String?
          target = path(layer, date)
          File.exists?(target) ? File.read(target) : nil
        end

        # AgentInstance#memory_read 的底层文件名读取（行为不变：缺失返回 nil）。
        def read_file(name : String) : String?
          target = @agent_dir / name
          File.exists?(target) ? File.read(target) : nil
        end

        # 按层写入：soul / memory / user / note 原子整写；user 过敏感过滤；
        # history 走追加（单行归一化 + 行数上限轮转）。
        def write(layer : Layer | String, content : String, date : String? = nil) : Nil
          resolved = Memory.resolve_layer(layer)
          case resolved
          when Layer::History
            append_history(content)
            return
          when Layer::User
            write_user(content)
            return
          end
          atomic_write(path(resolved, date), content)
        end

        def write_soul(content : String) : Nil
          write(Layer::Soul, content)
        end

        def write_memory(content : String) : Nil
          write(Layer::Memory, content)
        end

        # USER 写入口：过滤敏感条目后原子整写，回执只给条数与类别。
        def write_user(content : String) : Sensitive::Result
          result = Sensitive.filter(content)
          atomic_write(path(Layer::User), result.content)
          result
        end

        def write_note(date : String, content : String) : Nil
          write(Layer::Note, content, date)
        end

        # AgentInstance#memory_write 的底层文件名写入（行为不变：整写覆盖）。
        def write_file(name : String, content : String) : Nil
          atomic_write(@agent_dir / name, content)
        end

        # HISTORY 追加一行；超过 max_lines 丢弃最旧条目。
        def append_history(entry : String,
                           max_lines : Int32 = Settings::DEFAULT_HISTORY_MAX_LINES) : Nil
          unless max_lines > 0
            raise MemoryError.new("history max_lines must be positive (got #{max_lines})")
          end
          line = entry.gsub(/\r?\n/, " ").rstrip
          return if line.empty?

          @@history_mutex.synchronize do
            target = path(Layer::History)
            existing = File.exists?(target) ? File.read(target).lines : [] of String
            lines = existing + [line]
            lines = lines.last(max_lines) if lines.size > max_lines
            atomic_write(target, lines.join("\n") + "\n")
          end
        end

        # 每日笔记日期列表：仅合法 YYYY-MM-DD.md，按日期倒序；目录缺失返回空且不创建。
        def notes : Array(String)
          dir = @agent_dir / NOTES_DIR
          return [] of String unless Dir.exists?(dir)
          dates = [] of String
          Dir.children(dir).each do |entry|
            next unless File.file?(dir / entry)
            if date = Memory.parse_note_filename(entry)
              dates << date
            end
          end
          dates.sort!.reverse!
          dates
        end

        private def atomic_write(target : Path, content : String) : Nil
          parent = target.parent
          FileUtils.mkdir_p(parent) unless Dir.exists?(parent)
          temp = parent / ".#{target.basename}.tmp-#{Process.pid}-#{Random::Secure.hex(8)}"
          begin
            File.write(temp, content, perm: 0o600)
            {% unless flag?(:windows) %}
              File.chmod(temp, 0o600)
            {% end %}
            File.rename(temp, target)
          rescue ex
            File.delete(temp) if File.exists?(temp)
            raise ex
          end
        end
      end
    end
  end
end
