# frozen_string_literal: true

require "json"
require "./face"

# 工具面只读投影共享原语（M12.9-WP1 #1164，契约 agent-config-self-view.md §4.4）：
# 管理面 `ToolsView` 与 Agent 侧 `SelfConfigView` 共用同一份 allow 归一化、
# 来源词映射、副作用词映射与 Face 差集序列化，不复制第二套「真正生效的工具」算法。
# 只消费调用方传入的 Face/allow，不读配置、不读文件、不装配工具。
module Sebas
  module Tools
    module ViewProjection
      def self.allow_payload(allow_raw : Array(String)) : Hash(String, JSON::Any)
        {
          "raw"        => JSON::Any.new(allow_raw.map { |item| JSON::Any.new(item) }),
          "normalized" => normalized_allow(allow_raw),
        } of String => JSON::Any
      end

      # allow 归一化（契约 capability-admin-view.md §3.2）：nil 与 ["*"] 统一为 "*"，
      # 空数组为 []，精确名单原样。与 turn 期 allow 口径一致。
      def self.normalized_allow(allow : Array(String)) : JSON::Any
        return JSON::Any.new("*") if allow.includes?("*")
        JSON::Any.new(allow.map { |item| JSON::Any.new(item) })
      end

      def self.excluded_payload(face : Face) : Array(JSON::Any)
        face.excluded.map do |entry|
          JSON::Any.new({
            "name"   => JSON::Any.new(entry.name),
            "source" => JSON::Any.new(contract_source(entry.source)),
            "reason" => JSON::Any.new(entry.reason),
          } of String => JSON::Any)
        end
      end

      def self.tools_payload(effective : Face, full : Face) : Array(JSON::Any)
        excluded_by = effective.excluded.each_with_object({} of String => String) do |entry, memo|
          memo[entry.name] ||= entry.reason
        end
        included_names = effective.effective.names.to_set
        names = (full.effective.names + included_names.to_a).uniq.sort!

        names.map do |name|
          tool = effective.effective.find(name) || full.effective.find(name)
          entry = {
            "name"        => JSON::Any.new(name),
            "source"      => JSON::Any.new(contract_source(::Sebas::Tools::Face.source_of(name))),
            "side_effect" => JSON::Any.new(wire_side_effect(tool.try(&.side_effect))),
            "risk"        => JSON::Any.new(tool.try(&.risk).try(&.to_s.downcase) || "low"),
            "included"    => JSON::Any.new(included_names.includes?(name)),
          } of String => JSON::Any
          entry["excluded_by"] = JSON::Any.new(excluded_by[name]) if excluded_by[name]?
          JSON::Any.new(entry)
        end
      end

      # 工具面来源 → 契约词（builtin / skills / assembly / web / dialog_fork / plugin）。
      def self.contract_source(source : String) : String
        case source
        when ::Sebas::Tools::Face::SOURCE_SKILLS        then "skills"
        when ::Sebas::Tools::Face::SOURCE_WEB           then "web"
        when ::Sebas::Tools::Face::SOURCE_PLUGIN        then "plugin"
        when ::Sebas::Tools::Face::SOURCE_FORK          then "dialog_fork"
        when ::Sebas::Tools::Face::SOURCE_COLLABORATION then "assembly"
        when ::Sebas::Tools::Face::SOURCE_COMMAND       then "assembly"
        when ::Sebas::Tools::Face::SOURCE_MCP           then "mcp"
        when ::Sebas::Tools::Face::SOURCE_CONFIG        then "builtin"
        else                                                 "builtin"
        end
      end

      # 副作用四级 → 线上词（read_only / file_write / net_write / irreversible）。
      def self.wire_side_effect(effect : ::Sebas::Tools::SideEffect?) : String
        case effect
        when ::Sebas::Tools::SideEffect::ReadOnly     then "read_only"
        when ::Sebas::Tools::SideEffect::FileWrite    then "file_write"
        when ::Sebas::Tools::SideEffect::NetWrite     then "net_write"
        when ::Sebas::Tools::SideEffect::Irreversible then "irreversible"
        else                                               "read_only"
        end
      end
    end
  end
end
