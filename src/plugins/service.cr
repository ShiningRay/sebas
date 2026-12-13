require "file_utils"
require "semantic_version"
require "../log"
require "./installer"
require "./migration"
require "./lifecycle_actions"
require "./cache_store"

# 插件生命周期统一命令面（M3-WP6，#18；§12.10；演进 P2，#26）：CLI 与管理面
# 共用同一 service，不允许 CLI 绕过 registry/授权直接改运行目录。提供
# validate/pack/install/run-install/enable/disable/activate/rollback/upgrade/
# uninstall 与 list/get；pack/dev/bench 为离线开发命令，不需要 gateway 权限。
#
# 路径约定（§12.6）：data_dir 为根——plugins/（代码+registry）、
# plugin-config/<id>.yaml（或 <id>/，用户配置，升级不覆盖）、
# plugin-data/<id>/（状态，卸载默认保留）。
module Sebas
  module Plugins
    # 管理面确认清单与 capability_diff 不一致（§9.2）：missing 为漏报，
    # unexpected 为盲发/失效项；两者任一非空即拒绝，registry 不变。
    class CapabilityConfirmationMismatch < InstallError
      getter missing : Array(String)
      getter unexpected : Array(String)

      def initialize(@missing : Array(String), @unexpected : Array(String))
        super("capability confirmation mismatch; missing=#{@missing.join(", ")} unexpected=#{@unexpected.join(", ")}")
      end
    end

    class PluginService
      Log = Sebas::Log.for("plugins.service")

      getter data_dir : Path
      property lifecycle : LifecycleExecutor? = nil
      property cache_store : VersionedCacheStore? = nil
      getter last_lifecycle_outcome : CallOutcome? = nil

      def initialize(@data_dir : Path,
                     @lifecycle : LifecycleExecutor? = nil,
                     @cache_store : VersionedCacheStore? = nil)
      end

      def installer : Installer
        Installer.new(@data_dir / "plugins")
      end

      # 安装透传（默认禁用；幂等/同版本异摘要拒绝语义在 Installer）。
      # 演进 P2（#26；§12.3 / §3.1）：包落盘为 disabled 后，若配置了 lifecycle
      # 执行器且 manifest 声明 install 动作，则显式触发幂等 install action；
      # 严格按当前 approved_capabilities 快照执行（新装未批准即空集，绝不向
      # 未审查包放行宿主 driver）；action 失败不回滚包安装，包保持 disabled。
      def install(path : String | Path, approve_capabilities : Bool = false) : {String, String, String, Bool}
        id, version, sha, fresh = installer.install(path)
        loaded = loaded_version(id, version)
        if approve_capabilities && !loaded.manifest.capabilities_list.empty?
          installer.approve(id, loaded.manifest.capabilities_list)
        end
        if fresh && (executor = @lifecycle) && loaded.manifest.declares_action?("install")
          approved = installer.registry[id]?.try(&.approved_capabilities) || [] of String
          @last_lifecycle_outcome = run_best_effort_lifecycle(executor, loaded, "install",
            idempotency_key: "lifecycle:install:#{id}:#{version}:#{sha}",
            approved_capabilities: approved)
        end
        {id, version, sha, fresh}
      end

      # 显式重跑幂等 install 生命周期动作（适用于安装后补批 capability 再跑，
      # 或首次失败后重试，§12.3：外部效应不属于包安装）。
      def run_install_action(id : String, version : String? = nil) : CallOutcome
        executor = @lifecycle || raise InstallError.new("lifecycle executor not configured")
        rec = installer.registry[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        target_ver = version || rec.active_version || rec.version_list.last?
        raise InstallError.new("plugin has no versions: #{id}") if target_ver.nil?
        info = rec.versions[target_ver]? || raise InstallError.new("version #{target_ver} not installed")
        loaded = loaded_version(id, target_ver)
        outcome = executor.execute(loaded, "install",
          idempotency_key: "lifecycle:install:#{id}:#{target_ver}:#{info.sha256}",
          approved_capabilities: rec.approved_capabilities)
        @last_lifecycle_outcome = outcome
        outcome
      end

      # 配置与数据目录（§12.6 布局）：目录化而非单文件，purge 边界清晰。
      private def config_dir(id : String) : Path
        @data_dir / "plugin-config" / id
      end

      private def plugin_data_dir(id : String) : Path
        @data_dir / "plugin-data" / id
      end

      # 升级（§12.8）：只新增版本目录；配置与数据目录永不被升级触碰
      # （installer 不感知这两个路径）。api 主版本不兼容在 installer 拒绝。
      def upgrade(id : String, path : String | Path) : String
        installer.upgrade(id, path)
      end

      # activate：换指针的唯一入口（§12.5/§12.8）。
      # 前置闸（全部在进入数据迁移与 upgrade 动作之前完成，杜绝未授权执行或
      # 「数据已迁移、指针未换」分裂态）：
      #   1. 目标版本必须已安装；
      #   2. 目标版本声明的全部 capability 必须已在 approved_capabilities 内；
      #   3. 若配置了 lifecycle 执行器，先过 config_schema + driver 预检。
      # 仅在真升级（target > current）时执行 upgrade 生命周期动作；rollback 或
      # 同版本重复 activate 不误触 upgrade。disabled 态直接 activate 且声明了
      # enable 动作时先执行 enable 动作，失败不激活。
      def activate(id : String, version : String,
                   migration : Proc(Path, Bool)? = nil) : NamedTuple(
        activated: Bool, migrated: Bool, restored: Bool)
        installer_handle = installer
        rec = installer_handle.registry[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        raise InstallError.new("version #{version} not installed") unless rec.versions[version]?

        target = installer_handle.version_manifest(id, version)
        unapproved = target.capabilities_list - rec.approved_capabilities
        raise InstallError.new("unapproved capabilities for #{version}: #{unapproved.join(", ")}") if unapproved.present?

        loaded_target = loaded_version(id, version)
        preflight_config = run_activate_preflight!(loaded_target)
        current = rec.active_version

        coordinator = MigrationCoordinator.new(plugin_data_dir(id))
        migrated, restored = run_activate_transaction(
          installer_handle, coordinator, id, current, version, target,
          rec.approved_capabilities, migration)

        run_enable_before_activate!(rec, loaded_target, preflight_config, coordinator, migrated)

        begin
          installer_handle.activate(id, version)
        rescue e : InstallError
          # 迁移成功但 activate 校验失败：数据已在新 schema，禁止回退
          # 旧版本——保持封锁并上抛（宿主重试 activate 或执行回退事务）。
          coordinator.hold_for_activation if migrated
          raise e
        end
        coordinator.unseal if migrated
        @cache_store.try(&.invalidate_plugin(id))
        {activated: true, migrated: migrated, restored: restored}
      end

      def rollback(id : String, version : String) : NamedTuple(activated: Bool, migrated: Bool, restored: Bool)
        rec = installer.registry[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        raise InstallError.new("version #{version} not installed") unless rec.versions[version]?
        active = rec.active_version
        if active
          cur = installer.version_manifest(id, active).data_schema || 0
          tgt = installer.version_manifest(id, version).data_schema || 0
          if tgt < cur
            raise InstallError.new("rollback to older data schema #{tgt} < #{cur} requires restoring the matching backup")
          end
        end
        activate(id, version)
      end

      # 显式启用（§12.7 / 演进 P2 §3.1）：重复 enable 幂等短路；否则校验能力
      # 批准、config_schema 与宿主 driver，再执行 enable 动作——任一失败即抛
      # InstallError、不激活且保持旧态。
      def enable(id : String, approve_new_capabilities : Bool = false) : Nil
        rec = installer.registry[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        raise InstallError.new("plugin has no versions: #{id}") if rec.version_list.empty?
        target_ver = rec.active_version || rec.version_list.last
        # §12.3：重复 enable 幂等，已启用同版本直接短路，不重跑 enable 动作
        return if rec.enabled? && rec.active_version == target_ver
        # §9.2 确认闸门：CLI 布尔语义保留，但拒绝消息逐项列出新增能力名
        # （管理面必须走 enable_with_confirmation 的清单比对）。
        reject_unapproved_enable!(id, target_ver) unless approve_new_capabilities

        if executor = @lifecycle
          loaded = loaded_version(id, target_ver)
          effective_approved = resolve_approved_for_enable!(rec, loaded.manifest, approve_new_capabilities)
          begin
            config = executor.preflight_enable!(loaded)
            if loaded.manifest.declares_action?("enable")
              outcome = executor.execute(loaded, "enable",
                idempotency_key: "lifecycle:enable:#{id}:#{target_ver}",
                config: config,
                approved_capabilities: effective_approved)
              @last_lifecycle_outcome = outcome
              unless outcome.ok
                raise InstallError.new("enable lifecycle action failed (#{outcome.error_code}): #{outcome.error_message}")
              end
            end
          rescue e : LifecycleError
            raise InstallError.new("enable preflight failed (#{e.code}): #{e.message}")
          end
        end
        installer.enable(id, approve_new_capabilities)
      end

      # 显式批准 capability（升级新增能力激活的前置，§12.8）。
      def approve_capabilities(id : String, capabilities : Array(String)) : Nil
        installer.approve(id, capabilities)
      end

      # §9.2 能力差集：目标集取目标版本 manifest 的 capabilities_list，
      # 已授权集取 registry 的 approved_capabilities；new = 差集，already = 交集。
      def capability_diff(id : String, version : String? = nil) : NamedTuple(new: Array(String), already: Array(String))
        rec = installer.registry[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        target_ver = version || rec.active_version || rec.version_list.last?
        raise InstallError.new("plugin has no versions: #{id}") if target_ver.nil?
        target = installer.version_manifest(id, target_ver).capabilities_list
        approved = rec.approved_capabilities
        {new: (target - approved).sort, already: (target & approved).sort}
      end

      # 管理面 install：先从包内 manifest 取目标集比对确认清单，通过后才落盘；
      # 拒绝路径 registry 与版本目录均无变化（闸门在 install 之前）。
      def install_with_confirmation(path : String | Path,
                                    confirm_new_capabilities : Array(String)? = nil) : {String, String, String, Bool}
        diff = package_capability_diff(path)
        check_capability_confirmation!(diff[:new], confirm_new_capabilities)
        install(path)
      end

      # 包级差集（M9.7-WP3 #745）：目标集取包内 manifest，已授权集取 registry。
      # 管理面 install 回执与确认闸门共用同一份减法，避免两处口径漂移。
      def package_capability_diff(path : String | Path) : NamedTuple(new: Array(String), already: Array(String))
        manifest = Package.read_manifest(path)
        rec = installer.registry[manifest.id]?
        approved = rec.try(&.approved_capabilities) || [] of String
        target = manifest.capabilities_list
        {new: (target - approved).sort, already: (target & approved).sort}
      end

      # 引用扫描公开入口（M9.7-WP3 #745）：disable 回执与 uninstall 的引用
      # 裁决共用 find_references，不复制扫描逻辑。
      def references(id : String, config_root : Path? = nil) : Array(String)
        find_references(id, config_root)
      end

      # 管理面 enable：确认清单与 capability_diff 的 new 集合排序后逐项比对，
      # 不等即抛 CapabilityConfirmationMismatch，不调用 installer.enable、不写 registry。
      def enable_with_confirmation(id : String,
                                   confirm_new_capabilities : Array(String)? = nil) : Nil
        diff = capability_diff(id)
        check_capability_confirmation!(diff[:new], confirm_new_capabilities)
        enable(id, approve_new_capabilities: true)
      end

      # CLI enable 的确认闸门：首装首次 enable 与 installer 口径一致
      # （无 active 且无历史批准即自动登记），不在此拒绝。
      private def reject_unapproved_enable!(id : String, target_ver : String) : Nil
        rec = installer.registry[id]?
        return if rec.nil?
        return if rec.active_version.nil? && rec.approved_capabilities.empty?
        pending = capability_diff(id, target_ver)[:new]
        return if pending.empty?
        raise InstallError.new("unapproved capabilities:\n#{format_capability_lines(pending)}\napprove explicitly")
      end

      private def check_capability_confirmation!(new_capabilities : Array(String),
                                                 confirm : Array(String)?)
        expected = new_capabilities.sort
        provided = (confirm || [] of String).uniq.sort!
        missing = expected - provided
        unexpected = provided - expected
        return if missing.empty? && unexpected.empty?
        raise CapabilityConfirmationMismatch.new(missing, unexpected)
      end

      private def format_capability_lines(capabilities : Array(String)) : String
        capabilities.sort.map { |capability| "  - #{capability}" }.join("\n")
      end

      # 禁用（§12.9 / 演进 P2 §3.1）：已禁用时幂等短路；活动插件尽力触发
      # disable 动作释放自有逻辑资源，动作失败不阻断宿主禁用；随后摘除指针
      # 并失效本插件缓存。
      def disable(id : String) : Nil
        if (executor = @lifecycle) && (rec = installer.registry[id]?)
          if rec.enabled? && (active_ver = rec.active_version)
            loaded = loaded_version(id, active_ver)
            if loaded.manifest.declares_action?("disable")
              @last_lifecycle_outcome = run_best_effort_lifecycle(executor, loaded, "disable",
                idempotency_key: "lifecycle:disable:#{id}:#{active_ver}",
                approved_capabilities: rec.approved_capabilities)
            end
          end
        end
        installer.disable(id)
        @cache_store.try(&.invalidate_plugin(id))
      end

      # 卸载（§12.9）：默认要求先 disable；agent 后端/binding/workflow/
      # 其他插件仍引用时列出引用并 fail-closed 拒绝。默认只删代码与
      # 注册项，保留 plugin-config/ 与 plugin-data/；再次安装同 ID 不
      # 自动恢复授权或启用（注册项重建 enabled=false）。
      def uninstall(id : String, purge : Bool = false,
                    confirmed : Bool = false, config_root : Path? = nil) : NamedTuple(
        removed_code: Bool, purged: Bool, references: Array(String))
        rec = installer.registry[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        if rec.enabled?
          raise InstallError.new("plugin #{id} is enabled; disable first")
        end
        refs = find_references(id, config_root)
        raise InstallError.new("plugin #{id} referenced by: #{refs.join(", ")}; switch away first") if refs.present?
        # purge 确认必须在校验段完成——任何拒绝都发生在删代码/删数据之前
        # （fail-before-mutate：确认缺失时插件保持完整安装状态）。
        if purge && !confirmed
          raise InstallError.new("purge requires explicit confirmation (scope: #{config_dir(id)} + #{plugin_data_dir(id)})")
        end

        installer.uninstall_code(id)
        @cache_store.try(&.invalidate_plugin(id))
        purged = false
        if purge
          FileUtils.rm_rf(config_dir(id)) if Dir.exists?(config_dir(id))
          FileUtils.rm_rf(plugin_data_dir(id)) if Dir.exists?(plugin_data_dir(id))
          single_cfg = @data_dir / "plugin-config" / "#{id}.yaml"
          File.delete(single_cfg) if File.exists?(single_cfg)
          purged = true
        end
        {removed_code: true, purged: purged, references: refs}
      end

      private def run_activate_preflight!(loaded : LoadedPlugin) : JSON::Any?
        executor = @lifecycle
        return unless executor
        executor.preflight_enable!(loaded)
      rescue e : LifecycleError
        raise InstallError.new("activate preflight failed (#{e.code}): #{e.message}")
      end

      private def run_activate_transaction(installer_handle : Installer,
                                           coordinator : MigrationCoordinator,
                                           id : String, current : String?,
                                           version : String, target : Manifest,
                                           approved_capabilities : Array(String),
                                           migration : Proc(Path, Bool)?) : {Bool, Bool}
        return {false, false} unless current
        current_schema = installer_handle.version_manifest(id, current).data_schema || 0
        target_schema = target.data_schema || 0
        run_upgrade_action = should_run_upgrade_action?(current, version, target)
        return {false, false} unless target_schema > current_schema || run_upgrade_action

        result = coordinator.migrate do |data_path|
          next false if migration && !migration.call(data_path)
          next true unless run_upgrade_action
          execute_upgrade_action(id, current, version, current_schema, target_schema, approved_capabilities)
        end
        unless result.migrated
          raise MigrationError.new("migration failed; data restored from checkpoint; old version stays active (#{id} #{version} not activated)")
        end
        {result.migrated, result.restored}
      end

      private def should_run_upgrade_action?(current : String, target_ver : String, target : Manifest) : Bool
        !@lifecycle.nil? && upgrade_version?(current, target_ver) && target.declares_action?("upgrade")
      end

      private def upgrade_version?(current : String, target : String) : Bool
        SemanticVersion.parse(target) > SemanticVersion.parse(current)
      rescue ArgumentError
        false
      end

      private def execute_upgrade_action(id : String, current : String, version : String,
                                         current_schema : Int32, target_schema : Int32,
                                         approved_capabilities : Array(String)) : Bool
        executor = @lifecycle
        return true unless executor
        upgrade_payload = JSON.parse({
          from_version:     current,
          to_version:       version,
          from_data_schema: current_schema,
          to_data_schema:   target_schema,
        }.to_json)
        outcome = executor.execute(loaded_version(id, version), "upgrade",
          payload: upgrade_payload,
          idempotency_key: "lifecycle:upgrade:#{id}:#{current}->#{version}",
          approved_capabilities: approved_capabilities)
        @last_lifecycle_outcome = outcome
        outcome.ok
      end

      private def run_enable_before_activate!(rec : PluginRecord, loaded_target : LoadedPlugin,
                                              preflight_config : JSON::Any?,
                                              coordinator : MigrationCoordinator,
                                              migrated : Bool) : Nil
        executor = @lifecycle
        return unless executor
        return if rec.enabled?
        return unless loaded_target.manifest.declares_action?("enable")

        outcome = executor.execute(loaded_target, "enable",
          idempotency_key: "lifecycle:enable:#{loaded_target.id}:#{loaded_target.manifest.version}",
          config: preflight_config,
          approved_capabilities: rec.approved_capabilities)
        @last_lifecycle_outcome = outcome
        unless outcome.ok
          coordinator.hold_for_activation if migrated
          raise InstallError.new("enable lifecycle action failed (#{outcome.error_code}): #{outcome.error_message}")
        end
      end

      private def loaded_version(id : String, version : String) : LoadedPlugin
        version_dir = installer.installed_dir(id) / "versions" / version
        manifest = installer.version_manifest(id, version)
        LoadedPlugin.new(version_dir, manifest)
      end

      private def resolve_approved_for_enable!(rec : PluginRecord, manifest : Manifest,
                                               approve_new_capabilities : Bool) : Array(String)
        # 首装首次 enable（无 active 且无历史批准记录）：与 installer.enable 口径一致，
        # manifest 声明集合即首次审查起点；非首装且含未批准项须显式批准。
        if rec.active_version.nil? && rec.approved_capabilities.empty?
          return manifest.capabilities_list
        end
        unapproved = manifest.capabilities_list - rec.approved_capabilities
        if !unapproved.empty? && !approve_new_capabilities
          raise InstallError.new("unapproved capabilities: #{unapproved.join(", ")}; approve explicitly")
        end
        (rec.approved_capabilities + manifest.capabilities_list).uniq
      end

      private def run_best_effort_lifecycle(executor : LifecycleExecutor, loaded : LoadedPlugin,
                                            action : String, idempotency_key : String,
                                            approved_capabilities : Array(String)) : CallOutcome
        outcome = executor.execute(loaded, action,
          idempotency_key: idempotency_key,
          approved_capabilities: approved_capabilities)
        unless outcome.ok
          Log.warn { "lifecycle #{action} failed (non-blocking): plugin=#{loaded.id} code=#{outcome.error_code} msg=#{outcome.error_message}" }
        end
        outcome
      rescue ex : ::Exception
        Log.warn { "lifecycle #{action} raised (non-blocking): plugin=#{loaded.id} (#{ex.message})" }
        CallOutcome.error("lifecycle_error", (ex.message || "lifecycle action failed")[0, 500], 0_i64)
      end

      # 引用扫描（§12.9）：在配置根下递归扫文本引用 `plugin:<id>` 与
      # `plugins.<id>`（agent 后端/binding/workflow 都在配置里声明）。
      # 扫描不到的根按「无引用」处理——引用裁决的完整性由调用方给全
      # 配置根保证，服务只认可见文件。
      private def find_references(id : String, config_root : Path?) : Array(String)
        return [] of String if config_root.nil?
        root = config_root
        return [] of String unless Dir.exists?(root)
        refs = [] of String
        tokens = ["plugin:#{id}", "plugins.#{id}"]
        yaml_files = [] of Path
        each_yaml_under(root, yaml_files)
        yaml_files.each do |file|
          text = File.read(file, encoding: "UTF-8")
          next unless tokens.any? { |token| text.includes?(token) }
          text.each_line do |line|
            refs << "#{file.relative_to(root)}: #{line.strip[0, 80]}" if tokens.any? { |token2| line.includes?(token2) }
          end
        end
        refs.first(10)
      end

      # 字面递归收集 yaml（#314 review）：root 不进 glob 模式——POSIX
      # 目录名中的反斜杠/元字符与 Windows UNC 根都会被 glob 改写语义，
      # 漏检等于引用守卫失效后误删插件代码。
      private def each_yaml_under(dir : Path, acc : Array(Path),
                                  visited : Set(String) = Set(String).new) : Nil
        # 按实际目录身份去重：loop -> . 这类符号链接环在 ELOOP 前终止
        # （卸载引用扫描异常退出会变成不受控退出而非受控结果）
        key = File.realpath(dir.to_s)
        return if visited.includes?(key)
        visited << key
        Dir.each_child(dir.to_s) do |child|
          p = dir / child
          begin
            next if File.symlink?(p)
            if Dir.exists?(p)
              each_yaml_under(p, acc, visited)
            elsif child.ends_with?(".yaml") && File.file?(p)
              acc << p
            end
          rescue File::Error
            # 读间隙被删/瞬时占用：只跳过该条目
          end
        end
      rescue File::Error
        # 子树在读间隙被删/瞬时占用：跳过（同「服务只认可见文件」口径）
      end

      def list : Array(NamedTuple(id: String, versions: Array(String), active: String?, enabled: Bool,
        approved_capabilities: Array(String)))
        installer.registry.map do |id, rec|
          {id: id, versions: rec.version_list, active: rec.active_version,
           enabled: rec.enabled?, approved_capabilities: rec.approved_capabilities}
        end.sort_by!(&.[:id])
      end
    end
  end
end
