require "digest/sha256"
require "json"
require "process"
require "system"
require "file_utils"
require "./codes"
require "./version"
require "./manifest"
require "./state_store"
require "./fetcher"
require "./release_source"
require "./archive"

module Sebas
  module Platform
    module Update
      # 更新获取与暂存编排（self-update.md §6，M13-WP2，E2 全链 / E4 / E5）。
      # 顺序固定且不可重排：取清单原始字节 → 验签（先于解析）→ 解析判定 →
      # 下载资产 → 核 size/sha256 → 流式安全解包 → 包根检查 → `version` 冒烟 →
      # 幂等落 `versions/<semver>` → 原子写 `pending.json`（phase=staged）。
      # 任一失败：清理本次 staging、不触碰 `current.json`、不留可用半成品、不写
      # pending；锁在 ensure 释放。下载、解包、冒烟、落盘各自只消费 WP1 原语。
      class Stager
        MANIFEST_LIMIT  = 64 * 1024
        ASSET_LIMIT     = 256 * 1024 * 1024
        SMOKE_TIMEOUT   = 15.seconds
        ASSET_SIDECAR   = ".sebas-update-asset.json"
        TERMINAL_PHASES = {"failed", "rolled_back", "blocked_schema_incompatible"}

        # 冒烟执行器：(可执行文件绝对路径) → {输出, 是否正常退出}。默认跑真实
        # `version` 子进程（15s 超时、最小 env、cwd=二进制所在目录）；spec 注入
        # 假执行器跨平台覆盖正负样本。
        alias SmokeRunner = Proc(String, Tuple(String, Bool))

        getter root : Path
        getter platform : String
        getter channel : String

        def initialize(@root : Path,
                       @keyring : UpdateKeyring = UpdateKeyring.default,
                       @fetcher : Fetcher = Fetcher.new,
                       @source : Proc(Fetcher, ReleaseSource::Location) = ->(f : Fetcher) { ReleaseSource.github_latest("ShiningRay", "sebas", f) },
                       @smoke : SmokeRunner = ->(exe : String) { Stager.default_smoke(exe) },
                       @platform : String = Update.platform_id,
                       @channel : String = "stable",
                       @host : String = System.hostname)
        end

        record Outcome, kind : Symbol, manifest : Manifest?, asset_sha256 : String?

        def self.no_op(manifest : Manifest) : Outcome
          Outcome.new(:no_op, manifest, nil)
        end

        def self.applied(manifest : Manifest, sha : String) : Outcome
          Outcome.new(:applied, manifest, sha)
        end

        # 一次 apply：返回 :applied（已落 versions 并写 pending(staged)）或 :no_op。
        def apply(allow_major : Bool = false, allow_prerelease : Bool = false) : Outcome
          if pending = StateStore.read_pending(@root)
            unless TERMINAL_PHASES.includes?(pending.phase)
              raise UpdateError.new(StageCode::UPDATE_IN_PROGRESS,
                "pending.json is in non-terminal phase #{pending.phase} (attempt #{pending.attempt_id})")
            end
          end
          StateStore.acquire_lock(@root, @host)
          attempt_id = Random::Secure.hex(8)
          staging = @root / "updates" / "staging" / attempt_id
          begin
            FileUtils.mkdir_p(staging)
            location = @source.call(@fetcher)
            manifest_bytes = @fetcher.get(location.manifest_url, MANIFEST_LIMIT).body
            sig_bytes = @fetcher.get(location.sig_url, MANIFEST_LIMIT).body
            manifest = Manifest.verify_and_parse(String.new(manifest_bytes), String.new(sig_bytes).strip, @keyring)
            current = StateStore.read_current(@root) ||
                      raise(UpdateError.new(RejectionCode::STATE_CORRUPT, "updates/current.json missing; cannot stage without a current version"))
            decision = UpdateDecision.evaluate(manifest, SemVer.parse(current.version), @platform, @channel,
              allow_major: allow_major, allow_prerelease: allow_prerelease)
            return Stager.no_op(manifest) if decision.action.no_op?
            asset = decision.asset || raise(UpdateError.new(ManifestCode::UNSUPPORTED_PLATFORM, "no asset selected"))

            asset_bytes = @fetcher.get(asset.url, ASSET_LIMIT).body
            raise UpdateError.new(StageCode::SIZE_MISMATCH,
              "asset #{asset.name} declared #{asset.size} bytes, got #{asset_bytes.size}") unless asset_bytes.size == asset.size
            sha = Digest::SHA256.hexdigest(asset_bytes)
            raise UpdateError.new(StageCode::SHA256_MISMATCH, "asset #{asset.name} sha256 mismatch") unless sha == asset.sha256

            pkg = staging / "pkg"
            extracted = Archive.extract(IO::Memory.new(asset_bytes), Archive.format_for(asset.name), pkg)
            exe = bundle_executable(extracted, pkg)
            output, ok = @smoke.call(exe.to_s)
            unless ok && output.matches?(/^sebas\s+#{Regex.escape(manifest.version)}\s+\(/)
              raise UpdateError.new(ok ? StageCode::SMOKE_MISMATCH : StageCode::SMOKE_FAILED,
                "version smoke failed: expected \"sebas #{manifest.version} (\", got #{output.strip.inspect[0, 120]}")
            end

            commit_versions(manifest, sha, asset.size, extracted, pkg)
            StateStore.write_pending(@root, StateStore::PendingState.new(
              schema_version: StateStore::STATE_SCHEMA_VERSION,
              attempt_id: attempt_id,
              target_version: manifest.version,
              target_platform: @platform,
              manifest_sha256: Digest::SHA256.hexdigest(manifest_bytes),
              asset_sha256: sha,
              db_target_schema: manifest.db.target_schema,
              db_rollback_ok_to: manifest.db.rollback_ok_to,
              phase: "staged",
              attempts: 0,
              max_attempts: StateStore::DEFAULT_MAX_ATTEMPTS,
              error: nil,
              updated_at: Time.utc.to_rfc3339))
            Stager.applied(manifest, sha)
          ensure
            FileUtils.rm_rf(staging)
            StateStore.release_lock(@root, @host)
          end
        end

        # 包根检查（§6）：根须含 `sebas`（Windows 为 `sebas.exe` 且同目录 `sqlite3.dll`）。
        # 返回可执行文件绝对路径。
        private def bundle_executable(extracted : Archive::Extracted, pkg : Path) : Path
          root_name = extracted.root
          base = root_name ? pkg / root_name : pkg
          if @platform == "windows_x86_64"
            exe = base / "sebas.exe"
            unless File.file?(exe) && File.file?(base / "sqlite3.dll")
              raise UpdateError.new(StageCode::ARCHIVE_ROOT_MISSING, "windows bundle must contain sebas.exe and sqlite3.dll in its root")
            end
            exe
          else
            exe = base / "sebas"
            raise UpdateError.new(StageCode::ARCHIVE_ROOT_MISSING, "package root must contain sebas") unless File.file?(exe)
            exe
          end
        end

        # 幂等落盘（§6）：`versions/<semver>` 已存在且 sidecar 摘要相同 → 复用；
        # 摘要不同 → version_conflict，绝不覆盖。首次落盘整包 rename（同卷原子）。
        private def commit_versions(manifest : Manifest, sha : String, size : Int64,
                                    extracted : Archive::Extracted, pkg : Path) : Nil
          target = @root / "versions" / manifest.version
          sidecar = target / ASSET_SIDECAR
          if Dir.exists?(target)
            recorded = read_sidecar_sha(sidecar)
            if recorded == sha
              return # 幂等复用
            end
            raise UpdateError.new(StageCode::VERSION_CONFLICT,
              "versions/#{manifest.version} already exists with a different asset digest")
          end
          FileUtils.mkdir_p(@root / "versions")
          root_name = extracted.root
          source_dir = root_name ? pkg / root_name : pkg
          if root_name
            File.rename(source_dir, target)
          else
            FileUtils.mkdir_p(target)
            Dir.children(source_dir).each { |child| File.rename(source_dir / child, target / child) }
          end
          StateStore.write_atomic(sidecar, JSON.build do |json|
            json.object do
              json.field "schema_version", 1
              json.field "sha256", sha
              json.field "size", size
              json.field "platform", @platform
              json.field "installed_at", Time.utc.to_rfc3339
            end
          end)
          {% if flag?(:unix) %}
            File.chmod(target / "sebas", 0o755) if File.file?(target / "sebas")
          {% end %}
        end

        # 读 sidecar 摘要；缺失或损坏返回 nil（视为「未知摘要」，按冲突处理）。
        private def read_sidecar_sha(sidecar : Path) : String?
          return unless File.file?(sidecar)
          raw = File.read(sidecar)
          return if raw.strip.empty?
          JSON.parse(raw)["sha256"]?.try(&.as_s?)
        rescue JSON::ParseException
          nil
        end

        # 默认冒烟：最小 env（不带 SEBAS_* / HOME 等，`version` 不读配置）、cwd=二进制
        # 所在目录、15s 超时后 terminate→kill。输出合并 stdout/stderr 供判定。
        def self.default_smoke(exe : String) : Tuple(String, Bool)
          output = IO::Memory.new
          process = Process.new(exe, ["version"],
            env: {"PATH" => ENV["PATH"]? || ""},
            clear_env: true,
            chdir: File.dirname(exe),
            output: output,
            error: output)
          deadline = Time.instant + SMOKE_TIMEOUT
          while process.exists? && Time.instant < deadline
            sleep 100.milliseconds
          end
          if process.exists?
            process.terminate rescue nil
            sleep 300.milliseconds
            process.terminate(graceful: false) rescue nil if process.exists?
            process.wait rescue nil
            return {"", false}
          end
          status = process.wait
          {output.to_s, status.success?}
        rescue ex
          {ex.message.to_s, false}
        end
      end
    end
  end
end
