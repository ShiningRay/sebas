require "json"
require "./manifest"
require "./installer"
require "./context_contract"

# 上下文管理扩展点选择校验（M12.7-WP1 #1154，契约 §5.2–§5.3）：
# - 安装态插件（data_dir/plugins/registry.json）：必须启用、active 版本存在、
#   manifest 声明对应 provides，且 manifest.capabilities 全部已批准；
# - 开发目录插件（plugins.dir，§12.5 开发语义）：目录内合法 manifest 可视作
#   已启用，capability 由 manifest 自身声明（开发布局无 registry 批准记录）；
# - 未安装/未启用/未声明 provides/未批准 capability/与 llm.request.before
#   冲突的选择 fail-closed，返回稳定 code；不自动把 builtin 替换为插件。
module Sebas
  module Plugins
    module ContextExtensions
      BUILTIN           = "builtin"
      PLUGIN_PREFIX     = "plugin:"
      BUILDER_PROVIDE   = "context.builder"
      COMPACTOR_PROVIDE = "session.compactor"
      SLOT_PROVIDES     = {
        "builder"   => BUILDER_PROVIDE,
        "compactor" => COMPACTOR_PROVIDE,
      }
      PLUGIN_ID_PATTERN = /\A[a-z][a-z0-9-]{0,63}\z/

      ERROR_INVALID_SELECTION     = "invalid_selection"
      ERROR_UNKNOWN_PLUGIN        = "unknown_plugin"
      ERROR_PLUGIN_DISABLED       = "plugin_disabled"
      ERROR_UNDECLARED_PROVIDE    = "undeclared_provide"
      ERROR_UNAPPROVED_CAPABILITY = "unapproved_capability"
      ERROR_CONFLICTING_SELECTION = "conflicting_selection"
      ERROR_PLUGIN_STATE          = "plugin_state_error"
      ERROR_PLUGIN_CATALOG        = "plugin_catalog_error"
      ERROR_CODES                 = [
        ERROR_INVALID_SELECTION,
        ERROR_UNKNOWN_PLUGIN,
        ERROR_PLUGIN_DISABLED,
        ERROR_UNDECLARED_PROVIDE,
        ERROR_UNAPPROVED_CAPABILITY,
        ERROR_CONFLICTING_SELECTION,
        ERROR_PLUGIN_STATE,
        ERROR_PLUGIN_CATALOG,
      ]

      class SelectionError < Exception
        getter code : String

        def initialize(@code : String, message : String)
          super(message)
        end
      end

      record Selection, id : String, version : String, manifest : Manifest,
        source : String, approved_capabilities : Array(String),
        source_dir : String? = nil

      record PluginState, id : String, enabled : Bool, active_version : String?,
        manifest : Manifest?, approved_capabilities : Array(String),
        source : String, error : String? = nil, source_dir : String? = nil

      # 解析配置值：builtin → nil；plugin:<id> → id；其它非法语法 → SelectionError。
      def self.plugin_id_for(slot : String, value : String) : String?
        return if value == BUILTIN
        if value.starts_with?(PLUGIN_PREFIX)
          id = value[PLUGIN_PREFIX.size..]
          return id if PLUGIN_ID_PATTERN.matches?(id)
        end
        raise SelectionError.new(ERROR_INVALID_SELECTION,
          "#{slot} must be builtin or plugin:<id> (got '#{value}')")
      end

      class Catalog
        getter states : Hash(String, PluginState)
        getter error : String?
        getter load_errors : Array(String)

        def initialize(@states : Hash(String, PluginState),
                       @error : String? = nil,
                       @load_errors : Array(String) = [] of String)
        end

        def self.load(data_dir : Path?, plugins_dir : Path?) : Catalog
          states = {} of String => PluginState
          load_errors = [] of String
          begin
            if plugins_dir
              load_dev(states, plugins_dir, load_errors)
            else
              load_installed(states, data_dir, load_errors)
            end
            Catalog.new(states, nil, load_errors)
          rescue ex : InstallError | ManifestError | File::Error | JSON::ParseException
            Catalog.new(states, ex.message || ex.class.name, load_errors)
          end
        end

        private def self.load_dev(states : Hash(String, PluginState), dir : Path,
                                  load_errors : Array(String)) : Nil
          unless Dir.exists?(dir)
            load_errors << "plugins dir not found: #{dir}"
            return
          end
          Dir.children(dir).sort.each do |entry|
            plugin_dir = dir / entry
            next unless Dir.exists?(plugin_dir)
            manifest_path = plugin_dir / "manifest.json"
            unless File.exists?(manifest_path)
              load_errors << "#{plugin_dir}: missing manifest.json"
              next
            end
            begin
              manifest = Manifest.parse(File.read(manifest_path, encoding: "UTF-8"))
            rescue ex : ManifestError
              load_errors << "#{plugin_dir}: #{ex.message}"
              next
            end
            if states.has_key?(manifest.id)
              load_errors << "#{plugin_dir}: duplicate plugin id '#{manifest.id}'"
              next
            end
            states[manifest.id] = PluginState.new(
              manifest.id, true, manifest.version, manifest,
              manifest.capabilities_list.dup, "plugins.dir", nil, plugin_dir.to_s)
          end
        end

        private def self.load_installed(states : Hash(String, PluginState),
                                        data_dir : Path?,
                                        load_errors : Array(String)) : Nil
          return unless data_dir
          root = data_dir / "plugins"
          registry_path = root / "registry.json"
          return unless File.exists?(registry_path)
          registry = Installer.new(root).registry
          registry.each do |id, rec|
            manifest : Manifest? = nil
            state_error : String? = nil
            active = rec.active_version
            if active
              manifest_path = root / "installed" / id / "versions" / active / "manifest.json"
              if File.exists?(manifest_path)
                begin
                  manifest = Manifest.parse(File.read(manifest_path, encoding: "UTF-8"))
                  if manifest.id != id
                    state_error = "manifest id '#{manifest.id}' does not match registry id '#{id}'"
                    manifest = nil
                  elsif manifest.version != active
                    state_error = "manifest version '#{manifest.version}' does not match active version '#{active}'"
                    manifest = nil
                  end
                rescue ex : ManifestError
                  state_error = "invalid manifest for active version #{active}: #{ex.message}"
                end
              else
                state_error = "missing manifest for active version #{active}"
              end
            end
            enabled = rec.enabled? && !active.nil? && manifest != nil && state_error.nil?
            states[id] = PluginState.new(
              id, enabled, active, manifest, rec.approved_capabilities.dup,
              "registry", state_error,
              active ? (root / "installed" / id / "versions" / active).to_s : nil)
          end
        end
      end

      # 校验一个选择值（builtin 返回 nil；plugin:<id> 返回已解析选择）。
      def self.resolve_selection(catalog : Catalog, slot : String, value : String) : Selection?
        id = plugin_id_for(slot, value)
        return unless id
        state = fetch_state!(catalog, id)
        manifest = ensure_selectable!(state, slot, id)
        Selection.new(id, manifest.version, manifest, state.source,
          state.approved_capabilities, state.source_dir)
      end

      def self.fetch_state!(catalog : Catalog, id : String) : PluginState
        if error = catalog.error
          raise SelectionError.new(ERROR_PLUGIN_CATALOG,
            "plugin catalog is invalid: #{error}")
        end
        state = catalog.states[id]?
        unless state
          detail = catalog.load_errors.empty? ? "" : " (catalog: #{catalog.load_errors.first})"
          raise SelectionError.new(ERROR_UNKNOWN_PLUGIN,
            "unknown plugin '#{id}' (not installed or not loaded)#{detail}")
        end
        state
      end

      def self.ensure_selectable!(state : PluginState, slot : String, id : String) : Manifest
        if err = state.error
          raise SelectionError.new(ERROR_PLUGIN_STATE,
            "plugin '#{id}' active state is invalid: #{err}")
        end
        manifest = state.manifest
        unless state.enabled && manifest
          raise SelectionError.new(ERROR_PLUGIN_DISABLED,
            "plugin '#{id}' is not enabled")
        end
        provide = SLOT_PROVIDES[slot]? || slot
        unless manifest.declares_provide?(provide)
          raise SelectionError.new(ERROR_UNDECLARED_PROVIDE,
            "plugin '#{id}' does not declare provides '#{provide}'")
        end
        unapproved = manifest.capabilities_list - state.approved_capabilities
        unless unapproved.empty?
          raise SelectionError.new(ERROR_UNAPPROVED_CAPABILITY,
            "plugin '#{id}' has unapproved capabilities: #{unapproved.sort.join(", ")}")
        end
        if slot == "builder" && manifest.declares_hook?("llm.request.before")
          raise SelectionError.new(ERROR_CONFLICTING_SELECTION,
            "plugin '#{id}' declares hook 'llm.request.before', conflicting with context.builder")
        end
        manifest
      end

      def self.validate_selection!(catalog : Catalog, slot : String, value : String) : Selection?
        resolve_selection(catalog, slot, value)
      end
    end
  end
end
