require "json"
require "./agent_roster"

# Agent 元数据编辑草稿（M7.3-WP3 #431，契约 §3.4）。
#
# 只做「草稿 → patch」这一段纯逻辑：界面按键、IPC 往返与刷新都在 app 层。
# 字段集与 `Agents::AgentAdmin::UPDATE_FIELDS` 对齐（display_name / model /
# tags / persona_file），`agent_id` 不可改——它是键，不是属性。
#
# 两条与服务端一致的约定：
# - `persona_file` 留空表示「不改」，不是「清空」：`agents.update` 是部分更新，
#   不传的字段保持原值，而空串会被服务端当成非法路径拒绝；
# - `tags` 在界面上是逗号分隔的单行文本，提交时拆成数组，不做去重以外的加工
#   （合法性由 `AgentAdmin` 的 `TAG_PATTERN` 裁决，这里不重复实现一套）。
module Sebas
  module Admin
    module TUI
      # 可编辑字段（顺序即界面上 ↓ 的移动顺序）
      enum AgentField
        DisplayName
        Model
        Tags
        PersonaFile

        # 与 `agents.update` 的 patch 键同名
        def key : String
          case self
          in .display_name? then "display_name"
          in .model?        then "model"
          in .tags?         then "tags"
          in .persona_file? then "persona_file"
          end
        end

        def label : String
          case self
          in .display_name? then "display_name"
          in .model?        then "model"
          in .tags?         then "tags"
          in .persona_file? then "persona_file"
          end
        end

        # 输入框里的提示：告诉用户留空的语义，而不是让空行看起来像缺陷
        def hint : String
          case self
          in .display_name? then ""
          in .model?        then ""
          in .tags?         then "（逗号分隔）"
          in .persona_file? then "（留空＝不改）"
          end
        end
      end

      # 一次编辑会话。`original` 保存进入编辑时的值，`draft` 是正在编辑的副本；
      # 取消即丢弃草稿，`patch` 只产出**真正改过**的字段。
      class AgentEditor
        getter agent_id : String
        getter focus : Int32
        getter original : Hash(AgentField, String)
        getter draft : Hash(AgentField, String)
        # 上一次保存失败的原因；成功或取消后由 app 层清掉
        property error : String?

        def initialize(@agent_id : String, @original : Hash(AgentField, String), @focus : Int32 = 0)
          @draft = @original.dup
        end

        # 测试与「带初始焦点」用：草稿默认是原始值的副本
        def initialize(@agent_id : String, @original : Hash(AgentField, String),
                       @draft : Hash(AgentField, String), @focus : Int32 = 0)
        end

        # 从一个左栏条目起步：`persona_file` 不在 `agents.list` 的回执里，
        # 只能以空串开局（留空＝不改），不假装知道原值。
        def self.for(agent : AgentEntry) : AgentEditor
          original = {
            AgentField::DisplayName => agent.display_name,
            AgentField::Model       => agent.model,
            AgentField::Tags        => agent.tags.join(","),
            AgentField::PersonaFile => "",
          }
          new(agent.agent_id, original)
        end

        def focused_field : AgentField
          AgentField.values[@focus.clamp(0, AgentField.values.size - 1)]
        end

        def value(field : AgentField) : String
          @draft[field]
        end

        def focused_value : String
          value(focused_field)
        end

        # ↑↓：在四个字段之间移动焦点（不改变草稿）
        def move_focus(delta : Int32) : Nil
          @focus = (@focus + delta).clamp(0, AgentField.values.size - 1)
        end

        def focus_field(field : AgentField) : Nil
          @focus = field.value
        end

        # 字符输入：追加到焦点字段末尾（本期不做字段内光标移动）
        def insert(text : String) : Nil
          return if text.empty?
          @draft[focused_field] = focused_value + text
          @error = nil
        end

        def backspace : Nil
          current = focused_value
          return if current.empty?
          @draft[focused_field] = current[0, current.size - 1]
          @error = nil
        end

        # 改过的字段 → `agents.update` 的 patch；没有任何改动返回 nil。
        # 注意 `tags`：空白切分的空元素直接丢弃，避免 `a,,b` 生成空 tag。
        def patch : Hash(String, JSON::Any)?
          result = {} of String => JSON::Any
          AgentField.each do |field|
            next if field.tags? && tag_list(value(field)) == tag_list(@original[field])
            next if field.persona_file? && value(field).strip.empty?
            next if value(field) == @original[field]
            result[field.key] = json_value(field)
          end
          result.empty? ? nil : result
        end

        def changed_fields : Array(String)
          patch.try(&.keys) || [] of String
        end

        # 草稿是否与进入编辑时一致（Esc 取消、Enter 无改动都靠它判断）
        def dirty? : Bool
          !patch.nil?
        end

        private def json_value(field : AgentField) : JSON::Any
          return JSON::Any.new(tag_list(value(field)).map { |tag| JSON::Any.new(tag) }) if field.tags?
          JSON::Any.new(value(field))
        end

        private def tag_list(raw : String) : Array(String)
          raw.split(',').map(&.strip).reject(&.empty?)
        end
      end
    end
  end
end
