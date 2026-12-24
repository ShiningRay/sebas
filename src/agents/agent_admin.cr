require "json"
require "yaml"
require "digest/sha256"
require "file_utils"
require "./agents"
require "./template_library"
require "./agent_config_document"
require "../platform/config/agent_manifest_parser"
require "../platform/store/store"
require "../platform/config/reload"
require "../log"

# agent 管理面写路径（M7.3-WP1 #429 · 提案 tui-agent-view.md §4.3）：
# agents.create / agents.update 的语义实现，独立于 IPC/HTTP 传输层。
#
# 不变量：
# ① 只写 `agents.<id>` 子树（AgentConfigDocument），其它配置键原样保留；
# ② create 的目录是「临时目录 → 校验 → 原子 rename」，任一步失败整体回滚；
# ③ 配置写入后必须经过 reload 校验，拒绝即回滚文件与目录（先验后换）；
# ④ 事件由调用方在事务提交之后发布（AgentAdmin 不持有锁就返回），
#    避免在配置写锁内做通道发送；
# ⑤ 审计走 store.ledger_append，与其它管理面写命令同账本。
module Sebas
  module Agents
    # 管理面 agent 写命令的错误（IPC 层统一转 error_response，不抛裸异常给客户端）
    class AgentAdminError < ::Exception
    end

    class AgentAdmin
      Log = Sebas::Log.for("agents.admin")

      # 原子发布单元（M11.2-WP3 #938）：create 与 import 共用同一发布原语。
      # 先写配置 → 再 rename 目录 → 一次 reload；失败由调用方 rollback_units 回滚。
      private class PublishUnit
        getter agent_id : String
        getter staged : Path
        getter target_dir : Path
        getter write_config : -> Nil
        getter restore_config : -> Nil

        def initialize(@agent_id : String, @staged : Path, @target_dir : Path,
                       @write_config : -> Nil, @restore_config : -> Nil)
        end
      end

      # 导入准备完成的一条（M11.2-WP3 #938）：解析/校验通过后才创建 staging。
      private record ImportEntry,
        manifest : ::Sebas::Platform::Config::AgentManifest,
        origin : String,
        sha256 : String,
        config : ::Sebas::Platform::Config::AgentConfig,
        normalized_yaml : String,
        template_dir : Path?,
        soul_content : String?

      # agent id 同时也是目录名与会话键段：限定小写/数字/下划线/连字符，
      # 避免路径穿越（CWE-22）与会话键歧义（`:` 分隔）。
      ID_PATTERN  = /\A[a-z0-9][a-z0-9_-]*\z/
      ID_MAX_SIZE = 64
      # tags 与 config.schema 的校验口径一致（loader 亦按此正则校验）
      TAG_PATTERN      = /\A[a-z0-9][a-z0-9-]*\z/
      TAG_MAX_SIZE     = 32
      DISPLAY_NAME_MAX = 80
      CATEGORY_MAX     = 64
      # update 只接受补丁里显式出现的字段；agent_id 出现即拒绝（不可改身份）
      UPDATE_FIELDS = %w[display_name model tags persona_file category avatar]

      getter config_path : Path

      @config_path : Path

      # on_reload：与 `config.reload` 命令同一入口（gateway#trigger_reload），
      # 返回值至少含 "accepted"（Bool）；false 表示配置未通过校验、旧配置仍生效。
      def initialize(@registry : AgentRegistry,
                     @store : ::Sebas::Platform::Store::Store,
                     config_path : String | Path,
                     @library : TemplateLibrary? = nil,
                     &@on_reload : -> Hash(String, JSON::Any))
        @document = AgentConfigDocument.new(config_path)
        @config_path = @document.path
        @mutex = Mutex.new
      end

      # 创建 agent。template 非空 = 从该 agent 目录克隆；template 空 = 从零
      # 建档（默认 SOUL.md 起步，2026-12-19 Maintainer 裁决，#162 模板语义改写）。
      # avatar 可选（2026-12-19 Q9 写放开）：emoji 单字素簇或绝对 http(s) URL，
      # 校验复用 Config::Avatar；空串等同未设置。
      # 成功返回回执（agent_id/template/created_at/display_name）。
      # 失败抛 AgentAdminError；抛错时目录与配置文件都已回滚。
      def create(template : String, agent_id : String, display_name : String? = nil,
                 model : String? = nil, tags : Array(String)? = nil,
                 persona_patch : String? = nil, avatar : String? = nil,
                 provider : String? = nil, memory_window : Int32? = nil,
                 tools_allow : Array(String)? = nil, category : String? = nil) : Hash(String, JSON::Any)
        validate_agent_id!(agent_id)
        validate_display_name!(display_name) if display_name
        validate_tags!(tags) if tags
        validated_avatar = validated_avatar!(avatar)
        validate_category!(category) if category
        validate_provider!(provider) if provider
        validate_tools_allow!(tools_allow) if tools_allow
        resolved_model = resolve_model!(template, model)
        overrides = build_create_overrides(provider, memory_window, tools_allow, category)
        @mutex.synchronize do
          ensure_agent_absent!(agent_id)
          if template.strip.empty?
            publish_staged(stage_fresh(agent_id, persona_patch), "", agent_id,
              resolved_model, display_name, tags, validated_avatar, nil, overrides, nil, nil)
          else
            resolved = resolve_template!(template)
            publish_staged(stage_clone(resolved.dir, agent_id, persona_patch),
              template, agent_id, resolved_model, display_name, tags, validated_avatar,
              resolved.source, overrides, template_version_for(resolved) || template_version_label(resolved), resolved_sha(resolved))
          end
        end
      end

      # 局部更新：只改补丁里显式出现的字段；返回 changed 字段名数组。
      def update(agent_id : String, patch : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        validate_agent_id!(agent_id)
        if patch.has_key?("agent_id")
          raise AgentAdminError.new("agent_id is immutable and must not appear in the patch")
        end
        unknown = patch.keys.reject { |key| UPDATE_FIELDS.includes?(key) }
        unless unknown.empty?
          raise AgentAdminError.new("unknown patch field(s): #{unknown.join(", ")} " \
                                    "(allowed: #{UPDATE_FIELDS.join(", ")})")
        end
        raise AgentAdminError.new("patch must contain at least one field") if patch.empty?
        fields = build_patch_fields(patch)

        @mutex.synchronize do
          unless ::Sebas::Platform::Config::CURRENT.get.agents.has_key?(agent_id)
            raise AgentAdminError.new("unknown agent: #{agent_id}")
          end
          validate_persona_file!(fields["persona_file"]?.try(&.as_s?)) if patch.has_key?("persona_file")
          if source = agents_d_source_for(agent_id)
            update_agents_d!(agent_id, source, fields)
          else
            previous_raw = @document.raw
            apply_document(agent_id, create: false) do |entry|
              fields.each { |key, value| set_field(entry, key, value) }
            end
            reload_or_rollback!(previous_raw, nil)
          end
          receipt = {
            "agent_id"   => JSON::Any.new(agent_id),
            "changed"    => JSON::Any.new(fields.keys.map { |field| JSON::Any.new(field) }),
            "updated_at" => JSON::Any.new(::Time.utc.to_rfc3339),
          } of String => JSON::Any
          ledger(agent_id, "agent.updated", receipt)
          Log.info { "agent updated: #{agent_id} (fields=#{fields.keys.join(",")})" }
          receipt
        end
      end

      # 批量导入（M11.2-WP3 #938，契约 agent-manifest-format.md §4.4/§6）：
      # 形态 A 目录 / 形态 B 单 manifest；解析全部 → 校验全部 → 全部通过才落盘 → 一次 reload。
      def import_path(path : String, dry_run : Bool = false) : Hash(String, JSON::Any)
        expanded = Path[path].expand
        if Dir.exists?(expanded)
          files = Dir.children(expanded).select do |name|
            ext = File.extname(name).downcase
            (ext == ".yml" || ext == ".yaml") && File.file?(expanded / name)
          end.sort!
          raise AgentAdminError.new("no AMF files found in directory: #{expanded}") if files.empty?
          manifests = [] of ::Sebas::Platform::Config::AgentManifest
          shas = {} of String => String
          errors = [] of String
          files.each do |name|
            file = expanded / name
            content = begin
              File.read(file)
            rescue ex : File::Error
              errors << "#{file}: cannot read: #{ex.message}"
              next
            end
            ext = File.extname(name)
            filename_id = name[0, name.size - ext.size]
            begin
              manifest = ::Sebas::Platform::Config::AgentManifestParser.parse(
                content, source: file.to_s, filename_id: filename_id,
                strictness: ::Sebas::Platform::Config::AgentManifest::Strictness::Import)
              manifests << manifest
              shas[manifest.id] = Digest::SHA256.hexdigest(content)
            rescue ex : ::Sebas::Platform::Config::AgentManifestError
              errors.concat(ex.errors)
            end
          end
          import_manifests(manifests, shas, errors, dry_run, expanded)
        elsif File.file?(expanded)
          content = File.read(expanded)
          begin
            manifests = ::Sebas::Platform::Config::AgentManifestParser.parse_batch(
              content, source: expanded.to_s,
              strictness: ::Sebas::Platform::Config::AgentManifest::Strictness::Import)
          rescue ex : ::Sebas::Platform::Config::AgentManifestError
            raise AgentAdminError.new(ex.errors.join("\n"))
          end
          sha = Digest::SHA256.hexdigest(content)
          shas = {} of String => String
          manifests.each { |manifest| shas[manifest.id] = sha }
          import_manifests(manifests, shas, [] of String, dry_run, expanded.parent)
        else
          raise AgentAdminError.new("import path not found: #{path}")
        end
      end

      # HTTP/内联 manifest 入口（HTTP 只接受本形态，不读服务器路径）。
      def import_manifest(manifest : String, dry_run : Bool = false,
                          source : String = "<manifest>") : Hash(String, JSON::Any)
        manifests = begin
          ::Sebas::Platform::Config::AgentManifestParser.parse_batch(
            manifest, source: source,
            strictness: ::Sebas::Platform::Config::AgentManifest::Strictness::Import)
        rescue ex : ::Sebas::Platform::Config::AgentManifestError
          raise AgentAdminError.new(ex.errors.join("\n"))
        end
        sha = Digest::SHA256.hexdigest(manifest)
        shas = {} of String => String
        manifests.each { |entry_manifest| shas[entry_manifest.id] = sha }
        import_manifests(manifests, shas, [] of String, dry_run, @config_path.parent)
      end

      private def import_manifests(manifests : Array(::Sebas::Platform::Config::AgentManifest),
                                   shas : Hash(String, String), errors : Array(String),
                                   dry_run : Bool, base_dir : Path) : Hash(String, JSON::Any)
        @mutex.synchronize do
          seen = Set(String).new
          entries = [] of ImportEntry
          manifests.each do |manifest|
            id = manifest.id
            unless seen.add?(id)
              errors << "#{manifest.origin}##{id}.id: duplicates an earlier agent id in the batch"
              next
            end
            if agent_id_exists?(id)
              errors << "#{manifest.origin}##{id}.id: agent_id already exists: #{id}"
              next
            end
            if entry = prepare_import_entry(manifest, shas[id]? || "", base_dir, errors)
              entries << entry
            end
          end
          raise AgentAdminError.new(errors.join("\n")) unless errors.empty?
          raise AgentAdminError.new("no agents to import") if entries.empty?
          batch_id = Random::Secure.hex(8)
          receipt = import_receipt(entries, batch_id, dry_run)
          return receipt if dry_run
          publish_import(entries, batch_id)
          receipt
        end
      end

      private def prepare_import_entry(manifest : ::Sebas::Platform::Config::AgentManifest,
                                       sha : String, base_dir : Path,
                                       errors : Array(String)) : ImportEntry?
        origin = manifest.origin
        id = manifest.id
        persona = manifest.persona
        template_dir : Path? = nil
        template_model : String? = nil
        if persona.template?
          template_id = persona.template || ""
          resolved = resolve_import_template(template_id)
          unless resolved
            errors << "#{origin}##{id}.template: template agent not found: #{template_id}"
            return
          end
          template_dir = resolved
          template_model = import_template_model(resolved, template_id, errors)
        end
        fallback_model = template_model || ::Sebas::Platform::Config::CURRENT.get.agents["main"]?.try(&.model)
        begin
          config = manifest.to_agent_config(fallback_model)
        rescue ex : ::Sebas::Platform::Config::AgentManifestError
          errors.concat(ex.errors)
          return
        end
        normalized = manifest.to_normalized_yaml(fallback_model)
        soul_ok, soul_content = import_soul_content(manifest, base_dir, errors)
        return unless soul_ok
        ImportEntry.new(manifest, origin, sha, config, normalized, template_dir, soul_content)
      end

      private def import_soul_content(manifest : ::Sebas::Platform::Config::AgentManifest,
                                      base_dir : Path,
                                      errors : Array(String)) : {Bool, String?}
        persona = manifest.persona
        return {true, persona.persona || ""} if persona.inline?
        return {true, nil} unless persona.file?
        pf = persona.persona_file || ""
        path = Path[pf].absolute? ? Path[pf] : base_dir / pf
        unless File.file?(path)
          errors << "#{manifest.origin}##{manifest.id}.persona_file: not found: #{pf}"
          return {false, nil}
        end
        begin
          {true, File.read(path)}
        rescue ex : File::Error
          errors << "#{manifest.origin}##{manifest.id}.persona_file: cannot read: #{pf} (#{ex.message})"
          {false, nil}
        end
      end

      private def resolve_import_template(template_id : String) : Path?
        if library = @library
          if resolved = library.resolve(template_id)
            return resolved.dir
          end
        end
        dir = @registry.root / template_id
        Dir.exists?(dir) && File.exists?(dir / "SOUL.md") ? dir : nil
      end

      private def import_template_model(dir : Path, template_id : String,
                                        errors : Array(String)) : String?
        meta = dir / "template.yml"
        return unless File.exists?(meta)
        begin
          manifest = ::Sebas::Platform::Config::AgentManifestParser.parse(
            File.read(meta), source: meta.to_s, filename_id: template_id,
            strictness: ::Sebas::Platform::Config::AgentManifest::Strictness::Template)
          manifest.model
        rescue ex : ::Sebas::Platform::Config::AgentManifestError
          errors.concat(ex.errors)
          nil
        end
      end

      private def stage_import_entry(entry : ImportEntry) : Path
        manifest = entry.manifest
        if template_dir = entry.template_dir
          stage_clone(template_dir, manifest.id, manifest.persona.persona_patch)
        else
          staged = stage_fresh(manifest.id, nil)
          if soul = entry.soul_content
            File.write(staged / "SOUL.md", soul)
          end
          staged
        end
      rescue ex
        raise ex.is_a?(AgentAdminError) ? ex : AgentAdminError.new("staging failed for #{entry.manifest.id}: #{ex.message}")
      end

      private def publish_import(entries : Array(ImportEntry), batch_id : String) : Nil
        agents_d = @config_path.parent / "agents.d"
        staged_units = [] of PublishUnit
        begin
          entries.each do |entry|
            staged = stage_import_entry(entry)
            id = entry.manifest.id
            config_path = agents_d / "#{id}.yml"
            content = entry.normalized_yaml
            write = -> {
              FileUtils.mkdir_p(agents_d)
              tmp = agents_d / ".#{id}.yml.tmp-#{Random::Secure.hex(4)}"
              begin
                File.write(tmp, content)
                File.rename(tmp, config_path)
              rescue ex
                File.delete(tmp) if File.exists?(tmp)
                raise ex
              end
            }
            restore = -> {
              File.delete(config_path) if File.exists?(config_path)
            }
            staged_units << PublishUnit.new(id, staged, @registry.root / id, write, restore)
          end
        rescue ex
          staged_units.each { |unit| FileUtils.rm_rf(unit.staged) if Dir.exists?(unit.staged) }
          raise ex.is_a?(AgentAdminError) ? ex : AgentAdminError.new(ex.message.to_s)
        end
        begin
          publish_units(staged_units)
          entries.each do |entry|
            config = entry.config
            @registry.get_or_create(entry.manifest.id, category: config.category, tags: config.tags)
          end
        rescue ex
          rollback_units(staged_units)
          raise ex.is_a?(AgentAdminError) ? ex : AgentAdminError.new(ex.message.to_s)
        end
        entries.each do |entry|
          manifest = entry.manifest
          payload = {
            "agent_id" => JSON::Any.new(manifest.id),
            "source"   => JSON::Any.new(manifest.source || entry.origin),
            "origin"   => JSON::Any.new(entry.origin),
            "batch_id" => JSON::Any.new(batch_id),
            "amf"      => JSON::Any.new(manifest.amf),
            "sha256"   => JSON::Any.new(entry.sha256),
          } of String => JSON::Any
          ledger(manifest.id, "agent.imported", payload)
        end
      end

      private def import_receipt(entries : Array(ImportEntry), batch_id : String,
                                 dry_run : Bool) : Hash(String, JSON::Any)
        agents = entries.map do |entry|
          manifest = entry.manifest
          JSON::Any.new({
            "agent_id"    => JSON::Any.new(manifest.id),
            "id"          => JSON::Any.new(manifest.id),
            "origin"      => JSON::Any.new("agents.d"),
            "config_path" => JSON::Any.new("agents.d/#{manifest.id}.yml"),
            "source"      => JSON::Any.new(manifest.source || entry.origin),
            "amf"         => JSON::Any.new(manifest.amf),
            "sha256"      => JSON::Any.new(entry.sha256),
            "model"       => JSON::Any.new(entry.config.model),
          } of String => JSON::Any)
        end
        {
          "batch_id" => JSON::Any.new(batch_id),
          "dry_run"  => JSON::Any.new(dry_run),
          "imported" => JSON::Any.new(agents),
          "agents"   => JSON::Any.new(agents),
          "count"    => JSON::Any.new(agents.size.to_i64),
          "notice"   => JSON::Any.new("imported agents are not bound to any channel; add a Binding to route messages（导入的 Agent 尚未绑定渠道）"),
        } of String => JSON::Any
      end

      # 未显式给 model 时继承模板/主 agent 的模型：agents.<id> 缺 model 过不了
      # Config::Loader 校验，缺省即失败对调用方不友好。
      private def resolve_model!(template : String, model : String?) : String
        raise AgentAdminError.new("model must not be empty") if model && model.strip.empty?
        resolved = model
        unless resolved
          config = ::Sebas::Platform::Config::CURRENT.get
          resolved = config.agents[template]?.try(&.model) || config.agents["main"]?.try(&.model)
        end
        resolved || raise AgentAdminError.new("model is required (no template/main default)")
      end

      # 克隆基底双源解析单点（M10.5-WP2 #917，契约 §4.2）：模板库优先，
      # agents_root 现有目录回退（「以现有 agent 为原型」保留）。
      private def resolve_template!(template : String) : TemplateLibrary::Resolved
        @library.try(&.resolve(template)) ||
          begin
            dir = @registry.root / template
            if Dir.exists?(dir) && File.exists?(dir / "SOUL.md")
              TemplateLibrary::Resolved.new(dir, "directory")
            else
              raise AgentAdminError.new("template agent not found: #{template}")
            end
          end
      end

      private def ensure_agent_absent!(agent_id : String) : Nil
        raise AgentAdminError.new("agent_id already exists: #{agent_id}") if agent_id_exists?(agent_id)
      end

      # 撞名单点（M11.2-WP3 #938）：主配置 / agents.d / agents_root / 模板库
      # 任一已占用即存在。create 与 import 共用。
      private def agent_id_exists?(agent_id : String) : Bool
        return true if ::Sebas::Platform::Config::CURRENT.get.agents.has_key?(agent_id)
        return true if Dir.exists?(@registry.root / agent_id)
        agents_d = @config_path.parent / "agents.d"
        return true if File.exists?(agents_d / "#{agent_id}.yml") ||
                       File.exists?(agents_d / "#{agent_id}.yaml")
        if library = @library
          return true if Dir.exists?(library.root / agent_id)
        end
        false
      end

      # agents.d 条目的真相文件（配置来源由 Loader 记录；旧配置无记录时按 .yml/.yaml 探测）。
      private def agents_d_source_for(agent_id : String) : String?
        config = ::Sebas::Platform::Config::CURRENT.get
        if source = config.agent_sources[agent_id]?
          return source
        end
        return unless config.agent_origins[agent_id]? == "agents.d"
        agents_d = @config_path.parent / "agents.d"
        return "agents.d/#{agent_id}.yml" if File.exists?(agents_d / "#{agent_id}.yml")
        return "agents.d/#{agent_id}.yaml" if File.exists?(agents_d / "#{agent_id}.yaml")
        nil
      end

      # 写回 agents.d 真相文件（E12）：只改该文件根映射，不碰主配置。
      private def update_agents_d!(agent_id : String, source : String,
                                   fields : Hash(String, ::YAML::Any)) : Nil
        path = @config_path.parent / source
        unless File.exists?(path)
          raise AgentAdminError.new("agents.d source file not found for #{agent_id}: #{source}")
        end
        doc = AgentConfigDocument.new(path)
        previous_raw = doc.raw
        root = doc.document
        unless root.as_h?
          raise AgentAdminError.new("agents.d source must be a YAML mapping: #{source}")
        end
        fields.each { |key, value| set_field(root, key, value) }
        doc.write(root)
        reload_or_rollback!(previous_raw, nil, doc)
      end

      # 建档（克隆或从零）→ 写配置 → 原子 rename 发布 → reload 校验；
      # 任一步失败回滚目录与配置。template 仅进回执/日志与事件（空 = 从零）。
      private def publish_staged(staged : Path, template : String, agent_id : String,
                                 model : String, display_name : String?,
                                 tags : Array(String)?, avatar : String? = nil,
                                 clone_source : String? = nil,
                                 overrides : Hash(String, ::YAML::Any)? = nil,
                                 template_version : String? = nil,
                                 template_sha : String? = nil) : Hash(String, JSON::Any)
        target_dir = @registry.root / agent_id
        previous_raw = @document.raw
        unit = PublishUnit.new(agent_id, staged, target_dir,
          -> {
            apply_document(agent_id) do |entry|
              set_field(entry, "model", ::YAML::Any.new(model))
              if tags
                set_field(entry, "tags", ::YAML::Any.new(tags.map { |tag| ::YAML::Any.new(tag) }))
              end
              set_field(entry, "display_name", ::YAML::Any.new(display_name)) if display_name
              set_field(entry, "avatar", ::YAML::Any.new(avatar)) if avatar
              overrides.try(&.each { |key, value| set_field(entry, key, value) })
            end
          },
          -> { @document.restore(previous_raw) })
        begin
          publish_units([unit])
          # 人格 patch 已由 staging 写入发布后的 SOUL.md；注册时不再传 persona，
          # 否则 AgentInstance 会用 patch 覆写整份 SOUL.md（模板人格丢失）。
          @registry.get_or_create(agent_id, category: nil, tags: tags || [] of String)
        rescue ex
          rollback_units([unit])
          raise ex
        end
        receipt = build_create_receipt(agent_id, template, display_name, clone_source,
          template_version, template_sha)
        ledger(agent_id, "agent.created", receipt)
        Log.info { "agent created: #{agent_id} (template=#{template.empty? ? "none" : template})" }
        receipt
      end

      # 发布原语单点（M11.2-WP3 #938）：先写配置（主配置或 agents.d）→ 再
      # 原子 rename 目录 → 一次 reload；调用方失败时统一 rollback_units。
      private def publish_units(units : Array(PublishUnit)) : Nil
        units.each(&.write_config.call)
        units.each { |unit| File.rename(unit.staged, unit.target_dir) }
        reload_units!
      end

      private def reload_units! : Nil
        result = @on_reload.call
        accepted = result["accepted"]?.try(&.as_bool?) || false
        return if accepted
        errors = result["errors"]?.try(&.as_a?).try(&.map(&.as_s?)).try(&.compact.join("; "))
        detail = errors && !errors.empty? ? errors : "unknown error"
        raise AgentAdminError.new("config rejected by reload: #{detail}")
      rescue ex : AgentAdminError
        raise ex
      rescue ex
        raise AgentAdminError.new("config reload failed: #{ex.message}")
      end

      private def rollback_units(units : Array(PublishUnit)) : Nil
        units.each { |unit| restore_unit_config(unit) }
        units.each do |unit|
          FileUtils.rm_rf(unit.target_dir) if Dir.exists?(unit.target_dir)
          FileUtils.rm_rf(unit.staged) if Dir.exists?(unit.staged)
        end
      end

      private def restore_unit_config(unit : PublishUnit) : Nil
        unit.restore_config.call
      rescue ex
        Log.warn(exception: ex) { "agent publish rollback config failed (#{unit.agent_id})" }
      end

      private def build_create_receipt(agent_id : String, template : String,
                                       display_name : String?, clone_source : String? = nil,
                                       template_version : String? = nil,
                                       template_sha : String? = nil) : Hash(String, JSON::Any)
        receipt = {
          "agent_id"   => JSON::Any.new(agent_id),
          "template"   => JSON::Any.new(template),
          "created_at" => JSON::Any.new(::Time.utc.to_rfc3339),
        } of String => JSON::Any
        receipt["source"] = JSON::Any.new(clone_source) if clone_source
        # 审计载荷（M10.5-WP3 #918，契约 §4.3）：library 基底记 template_version
        # 与目录 sha256；directory 回退基底记 directory 与目录 sha256。从零建档无模板，省略。
        if clone_source
          receipt["template_version"] = JSON::Any.new(template_version || "")
          receipt["template_sha256"] = JSON::Any.new(template_sha || "")
        end
        if name = display_name
          receipt["display_name"] = JSON::Any.new(name)
        end
        receipt
      end

      # 覆盖集 → YAML 字段（M10.5-WP3 #918 契约 §4.3 首版八项的剩余四项）：
      # 写入仍只动 agents.<id> 子树；校验复用 loader 同判据。
      private def build_create_overrides(provider : String?, memory_window : Int32?,
                                         tools_allow : Array(String)?,
                                         category : String?) : Hash(String, ::YAML::Any)
        overrides = {} of String => ::YAML::Any
        overrides["provider"] = ::YAML::Any.new(provider) if provider
        if memory_window
          window = memory_window
          overrides["memory"] = ::YAML::Any.new({
            ::YAML::Any.new("window") => ::YAML::Any.new(window.to_i64),
          } of ::YAML::Any => ::YAML::Any)
        end
        if tools_allow
          overrides["tools"] = ::YAML::Any.new({
            ::YAML::Any.new("allow") => ::YAML::Any.new(tools_allow.map { |item| ::YAML::Any.new(item) }),
          } of ::YAML::Any => ::YAML::Any)
        end
        overrides["category"] = ::YAML::Any.new(category) if category
        overrides
      end

      # provider 引用装配校验：providers.<name> 必须已存在（契约 §4.3）。
      private def validate_provider!(provider : String) : Nil
        return if ::Sebas::Platform::Config::CURRENT.get.providers.has_key?(provider)
        raise AgentAdminError.new("unknown provider: " + provider + " (providers.<name> must exist)")
      end

      # tools.allow 只收窄（契约非目标：不增面）；形状校验：非空字符串数组。
      private def validate_tools_allow!(tools_allow : Array(String)) : Nil
        raise AgentAdminError.new("tools_allow must be a non-empty array of strings") if tools_allow.empty?
        tools_allow.each do |item|
          raise AgentAdminError.new("tools_allow entries must be non-empty strings") if item.strip.empty?
        end
      end

      private def template_version_for(resolved : TemplateLibrary::Resolved) : String?
        return unless resolved.source == "library"
        library = @library
        return unless library
        entry = library.entries.find { |e| e.id == File.basename(resolved.dir) }
        entry.try(&.template_version)
      end

      private def template_version_label(resolved : TemplateLibrary::Resolved) : String?
        resolved.source == "directory" ? "directory" : nil
      end

      private def resolved_sha(resolved : TemplateLibrary::Resolved) : String
        library = @library
        return Digest::SHA256.hexdigest(resolved.dir.to_s) unless library
        library.dir_sha256(resolved.dir)
      end

      # patch → YAML 值：只收显式出现的字段，值不合法即拒绝（不静默忽略）。
      private def build_patch_fields(patch : Hash(String, JSON::Any)) : Hash(String, ::YAML::Any)
        fields = {} of String => ::YAML::Any
        patch.each do |key, raw|
          case key
          when "display_name"
            name = raw.as_s? || raise AgentAdminError.new("display_name must be a non-empty string")
            validate_display_name!(name)
            fields[key] = ::YAML::Any.new(name)
          when "model"
            model = raw.as_s? || raise AgentAdminError.new("model must be a non-empty string")
            validate_model!(model)
            fields[key] = ::YAML::Any.new(model)
          when "persona_file"
            path = raw.as_s? || raise AgentAdminError.new("persona_file must be a non-empty path")
            fields[key] = ::YAML::Any.new(path)
          when "tags"
            tags = parse_tags(raw) || raise AgentAdminError.new("tags must be an array of strings")
            validate_tags!(tags)
            fields[key] = ::YAML::Any.new(tags.map { |tag| ::YAML::Any.new(tag) })
          when "category"
            fields[key] = category_field(raw)
          when "avatar"
            fields[key] = avatar_field(raw)
          end
        end
        fields
      end

      # YAML::Any 只有 as_h! 取底层 Hash，没有 []=——写字段统一走这里
      private def set_field(entry : ::YAML::Any, key : String, value : ::YAML::Any) : Nil
        mapping = entry.as_h?
        raise AgentAdminError.new("agent config entry is not a mapping") unless mapping
        mapping[::YAML::Any.new(key)] = value
      end

      private def apply_document(agent_id : String, create : Bool = true, &block : ::YAML::Any -> Nil) : Nil
        doc = @document.document
        entry = @document.agent_entry(doc, agent_id, create)
        raise AgentAdminError.new("unknown agent: #{agent_id}") unless entry
        block.call(entry)
        @document.write(doc)
      end

      # 临时目录克隆 + 人格 patch：校验产物含 SOUL.md 后才允许 rename 发布。
      private def stage_clone(template_dir : Path, agent_id : String,
                              persona_patch : String?) : Path
        staged = @registry.root / ".staging-#{agent_id}-#{::Random::Secure.hex(4)}"
        begin
          FileUtils.cp_r(template_dir, staged)
          # 克隆产物剥离 template.yml（M10.5-WP2 #917，E4：实例目录不进模板清单）
          FileUtils.rm_rf(staged / "template.yml")
          soul = staged / "SOUL.md"
          raise AgentAdminError.new("template lacks SOUL.md: #{template_dir}") unless File.exists?(soul)
          if patch = persona_patch
            File.write(soul, File.read(soul) + "\n\n## Persona Patch\n\n" + patch)
          end
          staged
        rescue ex
          FileUtils.rm_rf(staged) if Dir.exists?(staged)
          raise ex
        end
      end

      # 从零建档：默认 SOUL.md（与 registry 首建同文案，AgentInstance.default_soul）
      # + 可选人格 patch（同为追加段）。
      private def stage_fresh(agent_id : String, persona_patch : String?) : Path
        staged = @registry.root / ".staging-#{agent_id}-#{::Random::Secure.hex(4)}"
        begin
          Dir.mkdir_p(staged)
          soul = staged / "SOUL.md"
          content = AgentInstance.default_soul(agent_id)
          content = content + "\n\n## Persona Patch\n\n" + persona_patch if persona_patch
          File.write(soul, content)
          staged
        rescue ex
          FileUtils.rm_rf(staged) if Dir.exists?(staged)
          raise ex
        end
      end

      private def reload_or_rollback!(previous_raw : String, target_dir : Path?,
                                      document : AgentConfigDocument? = nil) : Nil
        result = @on_reload.call
        accepted = result["accepted"]?.try(&.as_bool?) || false
        return if accepted
        if doc = document
          doc.restore(previous_raw)
        else
          @document.restore(previous_raw)
        end
        FileUtils.rm_rf(target_dir) if target_dir
        errors = result["errors"]?.try(&.as_a?).try(&.map(&.as_s?)).try(&.compact.join("; "))
        detail = errors && !errors.empty? ? errors : "unknown error"
        raise AgentAdminError.new("config rejected by reload: #{detail}")
      rescue ex : AgentAdminError
        raise ex
      rescue ex
        if doc = document
          doc.restore(previous_raw)
        else
          @document.restore(previous_raw)
        end
        FileUtils.rm_rf(target_dir) if target_dir
        raise AgentAdminError.new("config reload failed: #{ex.message}")
      end

      private def ledger(agent_id : String, kind : String, payload : Hash(String, JSON::Any)) : Nil
        @store.ledger_append("agent-admin:#{agent_id}", kind, payload.to_json)
      rescue ex
        # 审计失败不回滚已提交的创建/更新（账本是旁路），但必须留痕
        Log.warn(exception: ex) { "agent admin ledger append failed (#{kind} #{agent_id})" }
      end

      private def validate_agent_id!(agent_id : String) : Nil
        if agent_id.empty? || agent_id.size > ID_MAX_SIZE || !(agent_id =~ ID_PATTERN)
          raise AgentAdminError.new("invalid agent_id: #{agent_id.inspect} " \
                                    "(expected #{ID_PATTERN.source}, max #{ID_MAX_SIZE} chars)")
        end
      end

      # category 写入值：空串/null → null（清除分类回到未分类）；非空走长度校验。
      private def category_field(raw : ::JSON::Any) : ::YAML::Any
        if raw.nil? || raw.as_s?.try(&.strip.empty?)
          ::YAML::Any.new(nil)
        else
          value = raw.as_s? || raise AgentAdminError.new("category must be a string")
          validate_category!(value)
          ::YAML::Any.new(value)
        end
      end

      # 分类口径与 loader 装配校验一致（2026-12-16 裁决放开）：Unicode 字母/数字
      # 开头、之后可含连字符，1..64 字符（中文分类名合法）；先验后换仍 fail-closed。
      private def validate_category!(category : String) : Nil
        if category.strip.empty? || category.size > CATEGORY_MAX || !(category =~ /\A[\p{L}\p{N}][\p{L}\p{N}-]*\z/)
          raise AgentAdminError.new("category must be 1..#{CATEGORY_MAX} characters of unicode letters/digits/hyphen (got '#{category}')")
        end
      end

      # avatar 写入值：空串/null → null（清除头像，同 category 清除口径）；
      # 非空走 Config::Avatar 双形态校验（emoji / 绝对 http(s) URL），先验后换。
      private def avatar_field(raw : ::JSON::Any) : ::YAML::Any
        if raw.nil? || raw.as_s?.try(&.strip.empty?)
          ::YAML::Any.new(nil)
        else
          value = raw.as_s? || raise AgentAdminError.new("avatar must be a string")
          reason = ::Sebas::Platform::Config::Avatar.error?(value)
          raise AgentAdminError.new("invalid avatar: #{reason}") if reason
          ::YAML::Any.new(value)
        end
      end

      private def validate_display_name!(display_name : String) : Nil
        if display_name.strip.empty? || display_name.size > DISPLAY_NAME_MAX
          raise AgentAdminError.new("display_name must be 1..#{DISPLAY_NAME_MAX} characters")
        end
      end

      # avatar 写入校验单点走 Config::Avatar（与 Loader/agents.list 同一份判定）：
      # 合法返回归一值；nil/空串归 nil（create 不写字段，update 语义在 patch 侧）。
      private def validated_avatar!(avatar : String?) : String?
        return if avatar.nil? || avatar.strip.empty?
        reason = ::Sebas::Platform::Config::Avatar.error?(avatar)
        raise AgentAdminError.new("invalid avatar: #{reason}") if reason
        avatar
      end

      private def validate_model!(model : String?) : Nil
        if model.nil? || model.strip.empty?
          raise AgentAdminError.new("model must be a non-empty string")
        end
      end

      private def validate_tags!(tags : Array(String)) : Nil
        tags.each do |tag|
          unless tag.size <= TAG_MAX_SIZE && tag =~ TAG_PATTERN
            raise AgentAdminError.new("invalid tag: #{tag.inspect} (expected #{TAG_PATTERN.source})")
          end
        end
        duplicates = tags.group_by(&.itself).select { |_, values| values.size > 1 }.keys
        raise AgentAdminError.new("duplicate tags: #{duplicates.join(", ")}") unless duplicates.empty?
      end

      private def parse_tags(field : ::JSON::Any?) : Array(String)?
        return if field.nil?
        values = field.as_a?
        raise AgentAdminError.new("tags must be an array of strings") unless values
        values.map do |value|
          value.as_s? || raise AgentAdminError.new("tags must be an array of strings")
        end
      end

      # persona_file 与 Config::Loader 同口径：相对配置文件所在目录解析
      private def validate_persona_file!(persona_file : String?) : Nil
        if persona_file.nil? || persona_file.strip.empty?
          raise AgentAdminError.new("persona_file must be a non-empty path")
        end
        candidate = Path[persona_file].expand(@config_path.dirname)
        raise AgentAdminError.new("persona_file not found: #{persona_file}") unless File.exists?(candidate)
      end
    end
  end
end
