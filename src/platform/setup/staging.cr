require "json"
require "file_utils"
require "../../log"

# 暂存区与提交标记（M4x-Setup-WP1，#557；proposal §5.1/§5.4/§5.5）。
#
# 全部新文件先写进配置目录同级的私有暂存目录（0600 文件 / 0700 目录），
# 校验通过后才发布。提交标记（commit.json）记录「事务推进到哪一步、发布过
# 哪些文件、vault 写过哪些键」，让下一次 setup 能判断上次是否被打断。
#
# 标记**绝不记录秘密**：vault 部分只记键名、原值是否存在、新值的 SHA-256。
# 旧秘密只存在于崩溃前那次进程的内存里——恢复流程因此只能确认「当前值是不是
# 本次写的」，不能替用户恢复旧值；这一点由 `Setup::Recovery` 明确报告，
# 不允许假装已还原（proposal §5.4：回滚失败必须报告残留，不能声称已清理）。
module Sebas
  module Platform
    module Setup
      StagingLog = ::Sebas::Log.for("setup.staging")

      # 事务推进到的状态（只增不减，崩溃时最后写成功的那个就是真相）。
      #
      # `*_PUBLISHING` / `VAULT_WRITING` 是**意图态**：副作用（rename / vault 写）
      # 之前就落盘。只写「已完成」态的话，崩在副作用与标记之间会让恢复流程看到
      # 一个落后于事实的标记（镜像窗口）：配置已经是新的、标记还停在 `staged`，
      # 于是恢复流程什么都不做就报成功，把新配置留在盘上。
      module MarkerState
        STAGED            = "staged"
        PERSONA_PUBLISHED = "persona_published"
        CONFIG_PUBLISHING = "config_publishing"
        CONFIG_PUBLISHED  = "config_published"
        VAULT_WRITING     = "vault_writing"
        VAULT_WRITTEN     = "vault_written"
        VERIFIED          = "verified"
      end

      # vault 写入意图（不含秘密，只有键定位与新旧值的摘要）。
      record VaultKey, namespace : String, id : String, name : String,
        existed : Bool, new_digest : String do
        include JSON::Serializable
      end

      class Marker
        include JSON::Serializable

        property txid : String
        property state : String
        property pid : Int64
        property host : String
        property started_at : String
        property config_path : String
        property persona_path : String
        @[JSON::Field(key: "persona_created")]
        property? persona_created : Bool
        @[JSON::Field(key: "config_existed")]
        property? config_existed : Bool
        property original_config_file : String
        property vault_keys : Array(VaultKey)
        property steps : Array(String)

        def initialize(@txid : String, @state : String, @pid : Int64, @host : String,
                       @started_at : String, @config_path : String, @persona_path : String,
                       @persona_created : Bool, @config_existed : Bool,
                       @original_config_file : String, @vault_keys : Array(VaultKey),
                       @steps : Array(String))
        end

        # 推进状态并留痕：每一步写盘之后再写标记，崩溃时标记不会领先于事实。
        def advance(state : String) : String
          @state = state
          @steps << state
          state
        end

        def reached?(state : String) : Bool
          @steps.includes?(state)
        end
      end

      # 待处理事务：`corrupt` 为真表示标记文件存在但读不出来（fail-closed：
      # 恢复流程只报告、不自动改任何文件）。
      record Pending, marker : Marker?, corrupt : Bool, path : Path

      # 配置目录下的私有暂存区。同一时刻只有一次 setup 事务（data_dir 锁保证），
      # 所以暂存区不分事务子目录，标记是固定路径。
      class Staging
        DIR_NAME        = ".sebas-setup"
        MARKER_FILE     = "commit.json"
        ORIGINAL_CONFIG = "original.config.yaml"
        STAGED_CONFIG   = "config.yaml"
        STAGED_PERSONA  = "SOUL.md"

        getter dir : Path

        private def initialize(@dir : Path)
        end

        # 打开既有暂存区（恢复流程用）：不创建、不清空，只给路径。
        def self.open(config_dir : Path) : Staging
          new(root(config_dir))
        end

        def self.root(config_dir : Path) : Path
          config_dir / DIR_NAME
        end

        def self.marker_path(config_dir : Path) : Path
          root(config_dir) / MARKER_FILE
        end

        def self.create(config_dir : Path, txid : String) : Staging
          root = root(config_dir)
          FileUtils.rm_rf(root) if Dir.exists?(root)
          Dir.mkdir_p(root)
          Staging.chmod(root, 0o700)
          new(root)
        end

        def self.pending(config_dir : Path) : Pending?
          path = marker_path(config_dir)
          return unless File.exists?(path)

          marker = begin
            Marker.from_json(File.read(path))
          rescue ex : JSON::ParseException | JSON::SerializableError
            StagingLog.warn { "commit marker is unreadable: #{ex.message}" }
            return Pending.new(nil, true, path)
          end
          Pending.new(marker, false, path)
        end

        def self.chmod(path : Path, mode : Int32) : Nil
          File.chmod(path, mode)
        rescue ex : File::Error
          StagingLog.warn { "could not set permissions on #{path}: #{ex.message}" }
        end

        # 写暂存文件（0600）。返回落地路径。
        def write(name : String, content : String) : Path
          Dir.mkdir_p(@dir)
          Staging.chmod(@dir, 0o700)
          target = @dir / name
          File.write(target, content, perm: 0o600)
          target
        end

        # 提交标记的写入必须按「持久化」而不是「写进去了」来要求：标记是崩溃
        # 恢复唯一的判据，掉电后丢一条标记就等于丢一次恢复机会。fsync 内容 →
        # rename → fsync 目录项（POSIX）。
        def write_marker(marker : Marker) : Nil
          Dir.mkdir_p(@dir)
          target = @dir / MARKER_FILE
          temp = "#{target}.tmp"
          File.write(temp, marker.to_json, perm: 0o600)
          File.open(temp, "r+", &.fsync)
          File.rename(temp, target)
          Staging.sync_directory_entry(@dir)
        end

        # 目录项 fsync（POSIX）：rename 后同步父目录，保证掉电后目录项在盘上。
        # Windows 无此语义（NTFS 元数据日志自行保证）。
        def self.sync_directory_entry(dir : Path) : Nil
          {% if flag?(:windows) %}
            nil
          {% else %}
            fd = LibC.open(dir.to_s, LibC::O_RDONLY)
            raise ::Exception.new("directory open for fsync failed") if fd < 0

            ret = LibC.fsync(fd)
            LibC.close(fd)
            raise ::Exception.new("directory fsync failed") if ret != 0
          {% end %}
        end

        # 暂存区整体删除（含标记）。提交成功或回滚彻底完成后调用。
        def cleanup : Nil
          FileUtils.rm_rf(@dir) if Dir.exists?(@dir)
        end
      end
    end
  end
end
