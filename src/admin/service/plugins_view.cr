require "json"
require "../../plugins/service"
require "../../plugins/package"
require "../../plugins/multi_file"
require "./result"

# plugins 域只读视图（M9.7-WP1 #743，契约 plugins-admin.md §4）。
#
# 三命令：`plugins.list` / `plugins.get {id}`（匿名，只读 registry）与
# `plugins.validate {path}`（token；读服务器本地目录的 manifest.json 与包根
# 白名单，不写盘）。全部薄封装 `Plugins::PluginService`，不直连 registry 文件、
# 不复制插件生命周期逻辑。
#
# `validate` 走 token 的理由（契约 §4 末段）：它按路径读本地 manifest，匿名开放
# 等于路径存在性探测。`errors` 与 CLI `sebas plugin validate` 同口径——逐条
# FAIL 消息，不返回半个 OK。
module Sebas
  module Admin
    module Service
      class PluginsView
        # 开发目录容忍（CLI `plugin_validate` 同口径）：源码树里同时放 spec/examples
        # 不算包污染；安装包解压路径另由 `Package.validate_names` 管。
        DEV_ENTRIES = %w[spec examples]

        def initialize(@service : ::Sebas::Plugins::PluginService)
        end

        # 列表：按 id 升序（`PluginService#list` 已排序），字段与 service 一一对应。
        def list(params : Hash(String, JSON::Any)) : Result
          entries = @service.list.map do |rec|
            JSON::Any.new(entry(rec[:id], rec[:versions], rec[:active], rec[:enabled], rec[:approved_capabilities]))
          end
          Result.ok({"plugins" => JSON::Any.new(entries)})
        rescue error : ::Sebas::Plugins::InstallError
          # registry 缺失=空表；损坏/未知 schema 是 fail-closed 拒绝，不静默空态。
          Result.failure("registry unavailable: #{error.message}", 500)
        end

        # 单条：未安装 id → 404 not_found；附每版本 manifest 摘要（契约 §4）。
        def get(params : Hash(String, JSON::Any)) : Result
          id = params["id"]?.try(&.as_s?)
          return Result.invalid("id is required") if id.nil?
          id = id.strip
          return Result.invalid("id must be a non-empty string") if id.empty?

          registry = @service.installer.registry
          rec = registry[id]?
          return Result.failure("not_found: plugin #{id}", 404) unless rec

          payload = entry(id, rec.version_list, rec.active_version, rec.enabled?, rec.approved_capabilities)
          payload["version_details"] = JSON::Any.new(version_details(id, rec))
          Result.ok(payload)
        rescue error : ::Sebas::Plugins::InstallError
          Result.failure("registry unavailable: #{error.message}", 500)
        end

        # 校验本地包目录：合法/非法都回 200 + `valid` 标志（契约 §4 形状）；
        # 缺 path → 400。`errors` 为空才 valid:true。
        def validate(params : Hash(String, JSON::Any)) : Result
          path = params["path"]?.try(&.as_s?)
          return Result.invalid("path is required") if path.nil?
          path = path.strip
          return Result.invalid("path must be a non-empty string") if path.empty?

          dir = Path[path]
          errors = [] of String
          manifest = validate_directory(dir, errors)
          payload = {
            "valid"        => JSON::Any.new(errors.empty?),
            "id"           => JSON::Any.new(manifest.try(&.id)),
            "version"      => JSON::Any.new(manifest.try(&.version)),
            "capabilities" => JSON::Any.new(json_strings(manifest.try(&.capabilities_list))),
            "hooks"        => JSON::Any.new(json_strings(manifest.try(&.hooks_list))),
            "errors"       => JSON::Any.new(json_strings(errors)),
          } of String => JSON::Any
          Result.ok(payload)
        end

        # 单条基础形状（list 元素与 get 共用字段）。
        private def entry(id : String, versions : Array(String), active : String?,
                          enabled : Bool, approved : Array(String)) : Hash(String, JSON::Any)
          {
            "id"                    => JSON::Any.new(id),
            "versions"              => JSON::Any.new(json_strings(versions)),
            "active"                => JSON::Any.new(active),
            "enabled"               => JSON::Any.new(enabled),
            "approved_capabilities" => JSON::Any.new(json_strings(approved)),
          } of String => JSON::Any
        end

        private def version_details(id : String, rec : ::Sebas::Plugins::PluginRecord) : Array(JSON::Any)
          rec.version_list.map do |version|
            info = rec.versions[version]?
            manifest = begin
              @service.installer.version_manifest(id, version)
            rescue ::Sebas::Plugins::ManifestError | ::Sebas::Plugins::InstallError
              nil
            end
            JSON::Any.new({
              "version"      => JSON::Any.new(version),
              "api_version"  => JSON::Any.new(info.try(&.api_version) || manifest.try(&.api_version)),
              "capabilities" => JSON::Any.new(json_strings(manifest.try(&.capabilities_list))),
              "hooks"        => JSON::Any.new(json_strings(manifest.try(&.hooks_list))),
              "entry"        => JSON::Any.new(manifest.try(&.entrypoint)),
              "sha256"       => JSON::Any.new(info.try(&.sha256)),
            } of String => JSON::Any)
          end
        end

        private def json_strings(values : Array(String)?) : Array(JSON::Any)
          (values || [] of String).map { |value| JSON::Any.new(value) }
        end

        # 目录校验：路径存在性 → manifest 解析（含名/版本/hook 闭集等语义校验）
        # → 包根白名单（multi-file 声明才放行 lib）。能读到的 manifest 即使有
        # 包根错误也回填 id/version，便于前端展示「哪个包坏了」。
        private def validate_directory(dir : Path, errors : Array(String)) : ::Sebas::Plugins::Manifest?
          unless Dir.exists?(dir.to_s)
            errors << "path is not a directory: #{dir}"
            return
          end
          manifest_path = dir / ::Sebas::Plugins::Package::MANIFEST_ENTRY
          unless File.exists?(manifest_path.to_s)
            errors << "manifest.json not found: #{manifest_path}"
            return
          end

          manifest = begin
            ::Sebas::Plugins::Manifest.parse(File.read(manifest_path.to_s, encoding: "UTF-8"))
          rescue error : ::Sebas::Plugins::ManifestError
            errors << error.message.to_s
            return
          rescue error : ::File::Error
            errors << "cannot read manifest.json: #{error.message}"
            return
          end

          multi = manifest.features.try(&.includes?(::Sebas::Plugins::MultiFile::MULTI_FILE_FEATURE)) || false
          allowed = ::Sebas::Plugins::Package::WHITELIST.dup
          allowed << "lib" if multi
          extra = Dir.children(dir.to_s).sort.reject { |name| allowed.includes?(name) || DEV_ENTRIES.includes?(name) }
          errors << "non-whitelist entries: #{extra.join(", ")}" unless extra.empty?
          manifest
        rescue error : ::File::Error
          # 目录在读间隙被删/权限不足：按非法包返回，不让 500 吞掉形状。
          errors << "cannot read package directory: #{error.message}"
          nil
        end
      end
    end
  end
end
