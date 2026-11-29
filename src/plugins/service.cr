require "file_utils"
require "semantic_version"
require "./installer"
require "./migration"

# 插件生命周期统一命令面（M3-WP6，#18；§12.10）：CLI 与管理面共用同一
# service，不允许 CLI 绕过 registry/授权直接改运行目录。提供
# validate/pack/install/enable/disable/activate/rollback/upgrade/uninstall
# 与 list/get；pack/dev 为离线开发命令，不需要 gateway 权限。
#
# 路径约定（§12.6）：data_dir 为根——plugins/（代码+registry）、
# plugin-config/<id>/（用户配置，升级不覆盖）、plugin-data/<id>/（状态，
# 卸载默认保留）。
module Sebas
  module Plugins
    class PluginService
      getter data_dir : Path

      def initialize(@data_dir : Path)
      end

      def installer : Installer
        Installer.new(@data_dir / "plugins")
      end

      # 安装透传（默认禁用；幂等/同版本异摘要拒绝语义在 Installer）。
      def install(path : String | Path) : {String, String, String, Bool}
        installer.install(path)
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

      # activate：换指针的唯一入口（§12.5/§12.8）。数据 schema 兼容性
      # 在此裁决：目标 data_schema 大于当前即走迁移协调器——关闸排空 →
      # 检查点 → 迁移事务 → 校验 → 换指针 → 解封；迁移失败恢复检查点并
      # 解封（不要求 activate，§12.8 不变量 c），指针保持旧版本。
      def activate(id : String, version : String,
                   migration : Proc(Path, Bool)? = nil) : NamedTuple(
        activated: Bool, migrated: Bool, restored: Bool)
        installer_handle = installer
        rec = installer_handle.registry[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        target = installer_handle.version_manifest(id, version)
        current = rec.active_version
        current_schema = current ? (installer_handle.version_manifest(id, current).data_schema || 0) : 0
        target_schema = target.data_schema || 0

        coordinator = MigrationCoordinator.new(plugin_data_dir(id))
        migrated = false
        restored = false
        if target_schema > current_schema && current
          result = coordinator.migrate do |data_path|
            migration ? migration.call(data_path) : true
          end
          migrated = result.migrated
          restored = result.restored
          unless migrated
            raise MigrationError.new("migration failed; data restored from checkpoint; old version stays active (#{id} #{version} not activated)")
          end
        end

        begin
          installer_handle.activate(id, version)
        rescue e : InstallError
          # 迁移成功但 activate 校验失败：数据已在新 schema，禁止回退
          # 旧版本——保持封锁并上抛（宿主重试 activate 或执行回退事务）。
          coordinator.hold_for_activation if migrated
          raise e
        end
        coordinator.unseal if migrated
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

      def enable(id : String, approve_new_capabilities : Bool = false) : Nil
        installer.enable(id, approve_new_capabilities)
      end

      # 显式批准 capability（升级新增能力激活的前置，§12.8）。
      def approve_capabilities(id : String, capabilities : Array(String)) : Nil
        installer.approve(id, capabilities)
      end

      def disable(id : String) : Nil
        installer.disable(id)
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
        purged = false
        if purge
          FileUtils.rm_rf(config_dir(id)) if Dir.exists?(config_dir(id))
          FileUtils.rm_rf(plugin_data_dir(id)) if Dir.exists?(plugin_data_dir(id))
          purged = true
        end
        {removed_code: true, purged: purged, references: refs}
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
            next if File.info(p, follow_symlinks: false).type.symlink?
            if Dir.exists?(p)
              each_yaml_under(p, acc, visited)
            elsif child.ends_with?(".yaml") && File.file?(p)
              acc << p
            end
          rescue File::NotFoundError
            # 读间隙被删：只跳过该条目
          end
        end
      rescue File::NotFoundError
        # 子树在读间隙被删：跳过（同「服务只认可见文件」口径）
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
