require "json"

module Sebas
  module Admin
    module TUI
      # New Agent 向导的步骤（M7.3-WP6 #434，契约 §3.7）。
      #
      # 只有两步：选模板 → 填身份。可选字段（display_name/model/tags）默认收起，
      # 在第二步用 Tab 展开——它们都是 `agents.create` 的可选参数，不是第三步。
      enum WizardStep
        Template
        Identity

        def label : String
          case self
          in .template? then "选择模板"
          in .identity? then "填写身份"
          end
        end

        def index : Int32
          value + 1
        end
      end

      # 第二步的编辑字段，顺序即 Tab 的移动顺序。`Id` 恒在；其余三项在展开后出现。
      enum WizardField
        Id
        DisplayName
        Model
        Tags

        def label : String
          case self
          in .id?           then "Agent ID（必填）"
          in .display_name? then "display_name"
          in .model?        then "model"
          in .tags?         then "tags（逗号分隔）"
          end
        end
      end

      # 一次向导会话：只做「草稿 → 请求参数」这一段纯逻辑。取模板、发请求、
      # 刷新列表与切 Tab 都在 app 层。
      #
      # 校验的边界与 `Agents::AgentAdmin` 对齐但更窄：向导只接受小写字母、数字
      # 与连字符（`_` 服务端允许，向导不提供——目录名与配置键里的下划线在
      # 会话键里不会出现歧义，但本卡要求的就是这条更严的口径）。
      class AgentWizard
        ID_PATTERN       = /\A[a-z0-9][a-z0-9-]*\z/
        ID_MAX_SIZE      = 64
        TAG_PATTERN      = /\A[a-z0-9][a-z0-9-]*\z/
        TAG_MAX_SIZE     =  32
        DISPLAY_NAME_MAX =  80
        MODEL_MAX        = 128

        getter step : WizardStep = WizardStep::Template
        getter templates : Array(String)
        getter cursor : Int32 = 0
        getter focus : WizardField = WizardField::Id
        getter? expanded = false
        getter error : String?

        @ids = {} of WizardField => String

        def initialize(@templates : Array(String))
        end

        def self.open(templates : Array(String)) : AgentWizard
          new(templates)
        end

        # 当前选中的模板；列表为空时 nil（此时不可进入第二步）
        def template : String?
          return if @templates.empty?
          @templates[@cursor]
        end

        def move(delta : Int32) : Nil
          return if @templates.empty?
          @cursor = (@cursor + delta).clamp(0, @templates.size - 1)
        end

        # 第一步 → 第二步。模板缺失时给出提示而不是静默失败
        def next_step : Bool
          if template.nil?
            @error = "没有可选模板：请先配置 templates 目录"
            return false
          end
          @error = nil
          @step = WizardStep::Identity
          @focus = WizardField::Id
          true
        end

        # 第二步 → 第一步（Esc 的第一层语义：不丢已选模板）
        def back_step : Nil
          @step = WizardStep::Template
          @error = nil
        end

        def identity_step? : Bool
          @step.identity?
        end

        # 可选字段展开；收起时把焦点拉回 Agent ID，避免焦点停在不可见字段
        def toggle_expanded : Nil
          @expanded = !@expanded
          @focus = WizardField::Id unless @expanded
        end

        def text(field : WizardField) : String
          @ids[field]? || ""
        end

        def insert(char : Char) : Nil
          return unless identity_step?
          @ids[@focus] = "#{text(@focus)}#{char}"
          @error = nil
        end

        def backspace : Nil
          return unless identity_step?
          current = text(@focus)
          @ids[@focus] = current[0, current.size > 0 ? current.size - 1 : 0]
          @error = nil
        end

        def move_focus(delta : Int32) : Nil
          return unless identity_step?
          if delta > 0 && !@expanded && @focus == WizardField::Id
            @expanded = true
            @focus = WizardField::DisplayName
            return
          end
          fields = visible_fields
          index = fields.index(@focus) || 0
          @focus = fields[(index + delta) % fields.size]
        end

        def visible_fields : Array(WizardField)
          return [WizardField::Id] of WizardField unless @expanded
          [WizardField::Id, WizardField::DisplayName, WizardField::Model, WizardField::Tags] of WizardField
        end

        # 本地校验：ID 语法、长度、与现有 agent 冲突，以及可选字段的边界。
        # 冲突判定用 `agents.list` 的可见集合；服务端仍会再判一次（不双写逻辑，
        # 这里只是为了不让用户提交后才看到 obvious 的冲突）。
        def validate(existing : Array(AgentEntry)) : Bool
          id = text(WizardField::Id).strip
          if id.empty?
            @error = "Agent ID 不能为空"
            @focus = WizardField::Id
            return false
          end
          if id.size > ID_MAX_SIZE
            @error = "Agent ID 最长 #{ID_MAX_SIZE} 位"
            @focus = WizardField::Id
            return false
          end
          unless id.matches?(ID_PATTERN)
            @error = "Agent ID 只能用小写字母、数字与连字符，且以字母或数字开头"
            @focus = WizardField::Id
            return false
          end
          if existing.any? { |entry| entry.agent_id == id }
            @error = "Agent ID 已存在：#{id}，请改名"
            @focus = WizardField::Id
            return false
          end
          display_name = text(WizardField::DisplayName).strip
          if display_name.size > DISPLAY_NAME_MAX
            @error = "display_name 最长 #{DISPLAY_NAME_MAX} 字符"
            @focus = WizardField::DisplayName
            return false
          end
          model = text(WizardField::Model).strip
          if model.size > MODEL_MAX
            @error = "model 最长 #{MODEL_MAX} 字符"
            @focus = WizardField::Model
            return false
          end
          tags = tags_value
          tags.each do |tag|
            if tag.size > TAG_MAX_SIZE || !tag.matches?(TAG_PATTERN)
              @error = "tag 不合法：#{tag}（小写字母、数字与连字符，≤#{TAG_MAX_SIZE} 位）"
              @focus = WizardField::Tags
              return false
            end
          end
          @error = nil
          true
        end

        # 服务端错误原话留在向导里：失败不关向导、不丢草稿
        def report_error(message : String) : Nil
          @error = message
        end

        # `tags` 是逗号分隔的单行文本；空项丢弃，重复项保序去重
        def tags_value : Array(String)
          tags = text(WizardField::Tags).split(',').map(&.strip).reject(&.empty?)
          tags.uniq!
        end

        def id_value : String
          text(WizardField::Id).strip
        end

        # `agents.create` 的请求字段：空的可选值不传（与 AgentAdmin 的「缺省即不写」一致）
        def params : Hash(String, JSON::Any)
          fields = {
            "agent_id" => JSON::Any.new(id_value),
            "template" => JSON::Any.new(template || ""),
          } of String => JSON::Any
          display_name = text(WizardField::DisplayName).strip
          fields["display_name"] = JSON::Any.new(display_name) unless display_name.empty?
          model = text(WizardField::Model).strip
          fields["model"] = JSON::Any.new(model) unless model.empty?
          tags = tags_value
          fields["tags"] = JSON::Any.new(tags.map { |tag| JSON::Any.new(tag) }) unless tags.empty?
          fields
        end
      end
    end
  end
end
