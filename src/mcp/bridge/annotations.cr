require "../../tools/registry"

module Sebas
  module Mcp
    module Bridge
      # 远端 annotations（契约 §8.2）：只是提示，不能单独降低宿主判定。
      record Annotations,
        read_only_hint : Bool = false,
        destructive_hint : Bool = false,
        idempotent_hint : Bool = false,
        open_world_hint : Bool = false do
        def self.from(raw : JSON::Any?) : Annotations
          return new unless raw
          table = raw.as_h?
          return new unless table
          new(
            read_only_hint: table["readOnlyHint"]?.try(&.as_bool?) || false,
            destructive_hint: table["destructiveHint"]?.try(&.as_bool?) || false,
            idempotent_hint: table["idempotentHint"]?.try(&.as_bool?) || false,
            open_world_hint: table["openWorldHint"]?.try(&.as_bool?) || false
          )
        end
      end

      # 宿主显式覆盖：唯一可降级的来源（配置层给出）。
      record HostOverride,
        replay : Tools::ReplaySemantics? = nil,
        risk : Tools::Risk? = nil,
        side_effect : Tools::SideEffect? = nil

      # 最终执行元数据（契约 §8.2 默认表）。
      record ToolPolicy,
        replay : Tools::ReplaySemantics,
        risk : Tools::Risk,
        side_effect : Tools::SideEffect,
        approval_required : Bool do
        def self.defaults : ToolPolicy
          new(Tools::ReplaySemantics::Effectful, Tools::Risk::High, Tools::SideEffect::NetWrite, false)
        end

        # 默认 Effectful/High/NetWrite；远端 destructive 提示只会抬高、不会降低；
        # 只有宿主显式覆盖才可降为 Safe/ReadOnly；Irreversible 一律要求审批。
        def self.resolve(hints : Annotations, override : HostOverride) : ToolPolicy
          replay = override.replay || Tools::ReplaySemantics::Effectful
          risk = override.risk || Tools::Risk::High
          side_effect = override.side_effect || Tools::SideEffect::NetWrite
          if hints.destructive_hint && side_effect.read_only?
            side_effect = Tools::SideEffect::NetWrite
          end
          new(replay, risk, side_effect, side_effect.irreversible?)
        end
      end
    end
  end
end
