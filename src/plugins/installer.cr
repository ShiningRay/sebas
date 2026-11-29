require "file_utils"
require "digest"
require "semantic_version"
require "json"
require "./multi_file"
require "./package"

# 插件安装器与注册表（M3-WP6，#18；§12.6/§12.7）。
#
# 布局（gateway.data_dir 为根，代码/配置/数据严格分离）：
#   plugins/installed/<id>/versions/<semver>/…   版本目录（代码）
#   plugins/installed/<id>/current.json          原子版本指针（不依赖 symlink）
#   plugins/staging/                             仅安装器写入；永不直接执行
#   plugins/registry.json                        版本/active/启停/授权/摘要
#
# 状态机（§12.7）：absent → staged → installed(disabled) → enabled(active)。
# 安装默认不启用；当前版本指针只在显式 enable/activate 成功时原子切换。
# 原子性三件套：staging 目录整体 rename 进 versions/（同盘原子）、
# registry.json 临时文件写全量后 rename、current.json 同法。
module Sebas
  module Plugins
    class InstallError < ::Exception; end

    # 注册表条目（registry.json 单插件部分）。
    class PluginRecord
      include JSON::Serializable

      getter schema_version : Int32 = 1
      property versions : Hash(String, VersionInfo) = {} of String => VersionInfo
      property active_version : String?
      property? enabled : Bool = false
      # 显式批准过的 capability（§12.8：新增/提升 capability 未批准不激活）
      property approved_capabilities : Array(String) = [] of String

      def initialize; end

      def version_list : Array(String)
        versions.keys.sort_by! { |v| SemanticVersion.parse(v) }
      end
    end

    class VersionInfo
      include JSON::Serializable

      property sha256 : String
      property manifest_sha256 : String
      property api_version : String
      property capabilities : Array(String) = [] of String
      property features : Array(String) = [] of String
      property installed_at : String

      def initialize(@sha256 : String, @manifest_sha256 : String,
                     @api_version : String, @capabilities : Array(String),
                     @installed_at : String = Time.utc.to_rfc3339,
                     @features : Array(String) = [] of String)
      end
    end

    class Installer
      REGISTRY_SCHEMA = 1

      getter root : Path

      def initialize(@root : Path)
      end

      # 全量注册表读：文件缺失 = 空注册表（首装）；损坏或 schema 版本
      # 不认识 = fail-closed 拒绝（不静默当空表——那会把已装插件当
      # absent 覆盖掉）。
      def registry : Hash(String, PluginRecord)
        path = @root / "registry.json"
        return {} of String => PluginRecord unless File.exists?(path)
        parsed = JSON.parse(File.read(path, encoding: "UTF-8"))
        obj = parsed.as_h
        unless obj["schema_version"]?.try(&.as_i?) == REGISTRY_SCHEMA
          raise InstallError.new("registry.json schema_version unknown: #{obj["schema_version"]?.inspect}")
        end
        out = {} of String => PluginRecord
        obj.each do |id, node|
          next if id == "schema_version"
          out[id] = PluginRecord.from_json(node.to_json)
        end
        out
      rescue e : JSON::ParseException
        raise InstallError.new("registry.json corrupted: #{e.message}")
      end

      # 全量注册表原子写：临时文件写全 → rename（同目录原子覆盖）。
      def save_registry(reg : Hash(String, PluginRecord)) : Nil
        path = @root / "registry.json"
        FileUtils.mkdir_p(File.dirname(path))
        tmp = "#{path}.tmp"
        File.write(tmp, build_registry_json(reg), encoding: "UTF-8")
        File.rename(tmp, path)
      end

      private def build_registry_json(reg : Hash(String, PluginRecord)) : String
        JSON.build do |json|
          json.object do
            json.field("schema_version", REGISTRY_SCHEMA)
            reg.each do |id, record|
              json.field(id) { record.to_json(json) }
            end
          end
        end
      end

      # 安装（§12.7）：校验包 → staging 解压 → 目标版本目录原子落位 →
      # 注册表登记（enabled=false，指针不动）。
      # 同 ID 同版本同摘要：幂等返回已安装；同版本不同摘要：拒绝覆盖
      # （必须递增版本）。返回 {id, version, sha256, installed?(false=幂等)}。
      # ameba:disable Metrics/CyclomaticComplexity — 安装闸闭集，分支即语义
      def install(path : String | Path) : {String, String, String, Bool}
        manifest = Package.read_manifest(path)
        features = manifest.features || [] of String
        multi = features.includes?(MultiFile::MULTI_FILE_FEATURE)
        unknown = features - MultiFile::SUPPORTED_FEATURES
        raise InstallError.new("unsupported package features: #{unknown.join(", ")}; host supports #{MultiFile::SUPPORTED_FEATURES.join(", ")}") if unknown.present?
        names = Package.validate_names(path, multi_file: multi)
        # §2.4：出现 lib/ 必须显式声明多文件特性，安装器不得静默猜测；
        # 声明了特性但包内无 lib/ 属声明冗余，放行（无行为差异）。
        has_lib = Zip.scan(path).any?(&.name.starts_with?("lib/"))
        MultiFile.validate_features(features, has_lib)
        validate_semver(manifest.version)
        package_sha = Digest::SHA256.hexdigest(File.read(path.to_s))
        record = registry[manifest.id]?

        if record && (info = record.versions[manifest.version]?)
          if info.sha256 == package_sha
            return {manifest.id, manifest.version, package_sha, false}
          end
          raise InstallError.new("same version #{manifest.version} with different digest already installed; bump version")
        end

        staging = @root / "staging" / "#{manifest.id}-#{manifest.version}-#{Time.utc.to_unix_ms}"
        FileUtils.mkdir_p(staging)
        Package.extract_to(path, staging, multi_file: multi)
        extracted_manifest = Manifest.parse(File.read(staging / Package::MANIFEST_ENTRY, encoding: "UTF-8"))
        raise InstallError.new("manifest drift between package and staging") if extracted_manifest.id != manifest.id || extracted_manifest.version != manifest.version
        names.each do |name|
          raise InstallError.new("staging missing #{name}") unless File.exists?(staging / name)
        end
        if multi
          # §2.5：全包静态依赖闭包在安装时可见——缺失/成环/动态加载/
          # 越界 require 在此 fail-closed，不进版本目录。入口与运行期
          # 一致（manifest.entrypoint，缺省 plugin.rb）。
          files = {} of String => String
          names.each do |name|
            files[name] = File.read(staging / name, encoding: "UTF-8")
          end
          entry_name = manifest.entrypoint || MultiFile::ENTRY
          begin
            MultiFile.closure(files, entry_name, Path["."])
          rescue e : MultiFileError
            raise InstallError.new(e.message.to_s)
          end
        end

        versions_dir = @root / "installed" / manifest.id / "versions"
        FileUtils.mkdir_p(versions_dir)
        target = versions_dir / manifest.version
        raise InstallError.new("version dir already exists: #{manifest.version}") if File.exists?(target)
        FileUtils.mv(staging.to_s, target.to_s)

        reg = registry
        rec = reg[manifest.id]? || PluginRecord.new
        rec.versions[manifest.version] = VersionInfo.new(
          sha256: package_sha,
          manifest_sha256: Digest::SHA256.hexdigest(Package.entry_body(path, Package::MANIFEST_ENTRY)),
          api_version: manifest.api_version,
          capabilities: manifest.capabilities_list,
          features: features)
        reg[manifest.id] = rec
        save_registry(reg)
        {manifest.id, manifest.version, package_sha, true}
      rescue e : ZipError | PackageError | ManifestError
        raise InstallError.new(e.message.to_s)
      end

      # 显式启用（§12.7）：enable 再校验已批准 capability ⊇ manifest 声明；
      # 通过后 enabled=true 且原子切换 current.json 指针。
      # 首装首次 enable：manifest 的 capability 集合即审查同意的起点，自动
      # 登记；升级带来的新增 capability（相对之前 active 版本）未显式批准
      # 则拒绝激活（§12.8：新增/提升 capability 必须再次显式批准）。
      def enable(id : String, approve_new_capabilities : Bool = false) : PluginRecord
        mutate(id) do |rec, versions_dir, manifest|
          previous = rec.active_version
          if previous.nil?
            manifest.capabilities_list.each do |capability|
              rec.approved_capabilities << capability unless rec.approved_capabilities.includes?(capability)
            end
          else
            prev_caps = rec.versions[previous].try(&.capabilities) || [] of String
            new_caps = manifest.capabilities_list - prev_caps
            unapproved = new_caps - rec.approved_capabilities
            if !unapproved.empty? && !approve_new_capabilities
              raise InstallError.new("unapproved capabilities: #{unapproved.join(", ")}; approve explicitly")
            end
            (new_caps + manifest.capabilities_list).each do |capability|
              rec.approved_capabilities << capability unless rec.approved_capabilities.includes?(capability)
            end
          end
          write_pointer(versions_dir, manifest.version)
          rec.enabled = true
          rec.active_version = manifest.version
        end
      end

      # 显式批准 capability（§12.8：升级新增/提升 capability 必须再次
      # 显式批准）。批准集合只增不减——已批准项不可被降级撤销。
      def approve(id : String, capabilities : Array(String)) : PluginRecord
        reg = registry
        rec = reg[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        capabilities.each do |capability|
          rec.approved_capabilities << capability unless rec.approved_capabilities.includes?(capability)
        end
        reg[id] = rec
        save_registry(reg)
        rec
      end

      def disable(id : String) : PluginRecord
        mutate(id) do |rec, versions_dir, _manifest|
          rec.enabled = false
          pointer = versions_dir / "current.json"
          File.delete(pointer) if File.exists?(pointer)
          rec.active_version = nil
        end
      end

      # activate/rollback 共用：切指针到已安装版本（§12.8）。数据兼容性由
      # 迁移协调器在调用 activate 前裁决；这里只做注册表层面的硬校验。
      def activate(id : String, version : String) : PluginRecord
        mutate(id) do |rec, versions_dir, _manifest|
          raise InstallError.new("version #{version} not installed") unless rec.versions[version]?
          unapproved = (manifest_capabilities(versions_dir, version) - rec.approved_capabilities)
          raise InstallError.new("unapproved capabilities for #{version}: #{unapproved.join(", ")}") if unapproved.present?
          write_pointer(versions_dir, version)
          rec.enabled = true
          rec.active_version = version
        end
      end

      # 升级（§12.8）：只新增版本目录，不动指针/配置/数据；api_version
      # 主版本不兼容拒绝自动升级。api_version 是主版本契约（"1"、"2.1"
      # 皆取首段整数比较）。返回新增版本号。
      def upgrade(id : String, path : String | Path) : String
        _id, version, _sha, _fresh = install(path)
        reg = registry
        rec = reg[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        current = rec.active_version
        if current
          current_api = rec.versions[current].try(&.api_version) || "1"
          new_api = rec.versions[version].api_version
          if api_major(current_api) != api_major(new_api)
            raise InstallError.new("api major version mismatch: #{current_api} → #{new_api}; manual review required")
          end
        end
        version
      end

      private def api_major(api : String) : Int32
        major = api.split(".").first?.to_s.to_i?
        raise InstallError.new("invalid api_version: #{api.inspect}") if major.nil?
        major
      end

      # 卸载（§12.9）：默认只删代码与注册项，保留 plugin-config/ 与
      # plugin-data/；purge 与引用检查归 Service（跨域裁决）。
      def uninstall_code(id : String) : Nil
        reg = registry
        rec = reg[id]?
        return if rec.nil?
        installed_dir = @root / "installed" / id
        FileUtils.rm_rf(installed_dir) if Dir.exists?(installed_dir)
        reg.delete(id)
        save_registry(reg)
      end

      def installed_dir(id : String) : Path
        @root / "installed" / id
      end

      def version_manifest(id : String, version : String) : Manifest
        Manifest.parse(File.read(versions_dir(id) / version / Package::MANIFEST_ENTRY, encoding: "UTF-8"))
      end

      private def versions_dir(id : String) : Path
        @root / "installed" / id / "versions"
      end

      # 单插件记录的锁内变更：读 → 块校验/改写 → 全量原子写回。块内抛
      # InstallError 即中止，注册表不被改写。
      private def mutate(id : String, &block : PluginRecord, Path, Manifest -> Nil) : PluginRecord
        reg = registry
        rec = reg[id]?
        raise InstallError.new("plugin not installed: #{id}") if rec.nil?
        raise InstallError.new("plugin has no versions: #{id}") if rec.version_list.empty?
        active = rec.active_version || rec.version_list.last
        manifest = version_manifest(id, active)
        block.call(rec, versions_dir(id), manifest)
        reg[id] = rec
        save_registry(reg)
        rec
      end

      private def manifest_capabilities(versions_dir : Path, version : String) : Array(String)
        Manifest.parse(File.read(versions_dir / version / Package::MANIFEST_ENTRY, encoding: "UTF-8")).capabilities_list
      end

      # 原子版本指针：current.json 临时文件写全后 rename（§12.6：不依赖
      # Windows symlink）。内容含版本与摘要，切换即读即用。
      private def write_pointer(versions_dir : Path, version : String) : Nil
        manifest = Manifest.parse(File.read(versions_dir / version / Package::MANIFEST_ENTRY, encoding: "UTF-8"))
        payload = JSON.build do |json|
          json.object do
            json.field("version", version)
            json.field("manifest_sha256", Digest::SHA256.hexdigest(manifest.to_json))
            json.field("switched_at", Time.utc.to_rfc3339)
          end
        end
        tmp = versions_dir / "current.json.tmp"
        File.write(tmp, payload, encoding: "UTF-8")
        File.rename(tmp.to_s, (versions_dir / "current.json").to_s)
      end

      private def validate_semver(version : String) : Nil
        SemanticVersion.parse(version)
      rescue ArgumentError
        raise InstallError.new("invalid semver: #{version}")
      end
    end
  end
end
