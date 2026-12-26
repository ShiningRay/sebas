# frozen_string_literal: true

require "json"

# 会话查询（M6.7-WP2，契约 fork-join-lifecycle.md §4.2 / §4.3）：
# ① sessions.list 的 status / kind 过滤表达式解析（逗号分隔或数组，`*` 不限，
#    `!value` 排除，非法元素一律拒绝不静默回退默认）；② sessions.read 的归档
#    回放（archived_path 非空时读 GC 导出的 JSON 数组，按数组原序重建 entries）。
#
# 归档回放的路径校验与 #55 的 resolve_archive_dir 同口径（CWE-22 词法 expand +
# CWE-59 realpath 复核），此处独立实现而非复用：本文件的 scope 属管理面
# （src/admin/ipc/），不越界改 sessions/lifecycle 的私有方法可见性。
module Sebas
  module Admin
    module IPC
      # 归档文件不可用（缺失 / 解析失败 / 路径越界）：一律映射为
      # `archive file missing or corrupted: <path>`，不静默返回空列表。
      class ArchiveUnavailable < ::Exception
      end

      # 过滤表达式：includes 为 nil 表示不限（`*` 或不传）；excludes 为排除集。
      record SessionFilter, includes : Array(String)?, excludes : Array(String)

      module SessionFilterParser
        STATUSES = %w[active dormant archived]
        # kind 词表（#429）：sessions.list 迁移后新增 subagent / collaboration；
        # notice 为 M12.6-WP2 #1066 内部通知会话（channel 段映射，见 SessionKey）。
        KINDS = %w[user fork_child subagent collaboration notice]

        # 解析单名过滤参数。缺省（未传）返回 nil，由调用方套默认值；
        # 传了但非法一律抛 ArgumentError，由管理面转 error_response。
        # allowed 为 nil 表示该维度无固定词表（如 agent_id：agent 可增删，
        # 过滤值由调用方按自由字符串处理，解析规则不变）。
        def self.parse(frame_field : ::JSON::Any?, name : String,
                       allowed : Array(String)?) : SessionFilter?
          return unless frame_field
          values = normalize(frame_field, name)
          # `*` 只接受独占形式：与具体值混用语义不明（既点名又全量），拒绝
          if values.includes?("*")
            unless values.size == 1
              raise ArgumentError.new("#{name} cannot combine \"*\" with other values")
            end
            return SessionFilter.new(nil, [] of String)
          end
          includes = [] of String
          excludes = [] of String
          values.each do |value|
            if value.starts_with?("!")
              term = value[1..]
              raise ArgumentError.new("#{name} element after \"!\" is empty") if term.empty?
              validate_element(term, name, allowed)
              excludes << term
            else
              validate_element(value, name, allowed)
              includes << value
            end
          end
          # 只给排除项（如 kind=!fork_child）= 不限包含集，仅减排除集
          return SessionFilter.new(nil, excludes) if includes.empty?
          SessionFilter.new(includes, excludes)
        end

        private def self.validate_element(value : String, name : String, allowed : Array(String)?) : Nil
          return if allowed.try(&.includes?(value)) || allowed.nil?
          raise ArgumentError.new("#{name} must be one of #{allowed.join("/")} (got #{value.inspect})")
        end

        # 逗号分隔字符串或 JSON 数组；空列表、非字符串元素、空元素一律拒绝
        private def self.normalize(field : ::JSON::Any, name : String) : Array(String)
          case raw = field.raw
          when String
            split_terms(raw, name)
          when Array
            values = [] of String
            field.as_a.each do |element|
              text = element.as_s?
              raise ArgumentError.new("#{name} array elements must be strings") unless text
              values.concat(split_terms(text, name))
            end
            raise ArgumentError.new("#{name} must not be empty") if values.empty?
            values
          else
            raise ArgumentError.new("#{name} must be a string or an array of strings")
          end
        end

        private def self.split_terms(raw : String, name : String) : Array(String)
          values = raw.split(',').map(&.strip)
          values.reject!(&.empty?) # "a, b" 的容忍；纯空串在下方判空
          raise ArgumentError.new("#{name} must not be empty") if values.empty?
          values
        end
      end

      # 归档会话回放：只读 JSON 数组，不写 SQLite、不重排（数组下标即原始
      # transcript 顺序——gc_archived 按 transcripts ORDER BY id 逐条写入）。
      module SessionArchive
        # 返回 entries（每项为 {created_at, role, content} 的 JSON 文本）。
        # 与 SQLite 路径的差别：归档回放按契约不带 cursor（无游标/全量），
        # SQLite 路径自 M6.5-WP2（#265）起每项多一个 `cursor` 字段。
        def self.replay(archived_path : String, base_dir : Path) : Array(::JSON::Any)
          entries = [] of ::JSON::Any
          begin
            # resolve 也纳入本 rescue：realpath/expand 的权限或解析失败同样
            # 归入「缺失或损坏」，避免裸 File::Error 逃逸管理面的
            # ArchiveUnavailable 映射（#502 review 发现）。
            resolved = resolve(archived_path, base_dir)
            raise ArchiveUnavailable.new(missing_message(archived_path)) if resolved.nil?
            content = File.read(resolved)
            parsed = ::JSON.parse(content)
            array = parsed.as_a? || raise ArchiveUnavailable.new(missing_message(archived_path))
            array.each do |item|
              object = item.as_h? || raise ArchiveUnavailable.new(missing_message(archived_path))
              # 严格契约：三项字段缺一或非字符串即判损坏，不静默补空串
              # （#502 review 发现：`[{"role":1,"content":null}]` 不得 fabricate）
              created_at = object["created_at"]?.try(&.as_s?)
              role = object["role"]?.try(&.as_s?)
              body = object["content"]?.try(&.as_s?)
              unless created_at && role && body
                raise ArchiveUnavailable.new(missing_message(archived_path))
              end
              # 与 SQLite 路径同 schema：三项固定字段的 JSON 文本；来源（迁移 v20
              # 后归档的会话才有）原样透传，并在带来源时投影 sender（M11-WP3 #929）。
              entry = {created_at: created_at, role: role, content: body}
              if source = object["source"]?
                entry = entry.merge({source: source, sender: sender_projection(source)})
              end
              entries << ::JSON::Any.new(entry.to_json)
            end
          rescue ex : ArchiveUnavailable
            raise ex
          rescue
            # 文件缺失、权限、路径解析失败、非法 JSON 一并归入「缺失或损坏」
            raise ArchiveUnavailable.new(missing_message(archived_path))
          end
          entries
        end

        def self.missing_message(archived_path : String) : String
          "archive file missing or corrupted: #{archived_path}"
        end

        # 归档条目的 sender 投影：兼容 #924 旧键名 sender；display_name 待 WP4
        # 名称缓存，当前 null。无 sender 事实时 id 显式 null。
        private def self.sender_projection(source : ::JSON::Any) : ::JSON::Any
          sender_id = source["sender_id"]?.try(&.as_s?) || source["sender"]?.try(&.as_s?)
          ::JSON::Any.new({
            "id"           => ::JSON::Any.new(sender_id),
            "display_name" => ::JSON::Any.new(nil),
          })
        end

        # 两层校验（与 resolve_archive_dir 同口径）：词法 expand 拦 `..`/绝对
        # 路径越界（CWE-22），再对「最深已存在祖先」取 realpath 复核拦中间
        # 组件 symlink（CWE-59）。任一不满足返回 nil（调用方转显式错误）。
        private def self.resolve(archived_path : String, base_dir : Path) : Path?
          # base_dir realpath 失败（权限 / 竞态删除）按 fail-closed 上抛，由
          # replay 归入「缺失或损坏」——不得以词法路径静默兜底（与后续
          # realpath 结果不可比，#502 review 发现）。
          base_s = normalize_separators(File.realpath(base_dir)).chomp('/')
          lexical = Path[archived_path].expand(base_dir)
          suffix = [] of String
          probe = lexical
          until File.exists?(probe) || probe.parent == probe
            suffix.unshift(probe.parts.last)
            probe = probe.parent
          end
          real = File.realpath(probe)
          suffix.each { |seg| real = File.join(real, seg) }
          resolved_s = normalize_separators(real)
          return unless resolved_s == base_s || resolved_s.starts_with?(base_s + "/")
          Path[real]
        end

        # 仅 Windows：反斜杠是分隔符；Unix 反斜杠是合法文件名字符，不得替换
        private def self.normalize_separators(path : String) : String
          {% if flag?(:windows) %}
            path.gsub("\\", "/")
          {% else %}
            path
          {% end %}
        end
      end
    end
  end
end
