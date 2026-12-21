require "yaml"
require "./answers"

# 目标配置文档的结构化合并（M4x-Setup-WP1，#557；proposal §4、§5）。
#
# 只做「非秘密答案 → YAML AST 的就地合并」：整份文档读成 AST，按路径改需要的
# 子树，其余键（含未知字段、其他 provider/agent、插件与网关段）原样保留——
# 不做字符串拼接，也就不存在注释/顺序被「重排成另一种语义」的风险。
#
# 已知取舍（与 src/agents/agent_config_document.cr 同一代价）：整文档
# `YAML::Any` 往返会丢注释。proposal §5 的验收口径是「未知字段和值语义不丢，
# 格式保留另按库能力实测」，所以本实现保证语义无损、不承诺注释保留。
#
# 冲突口径（§3.1）：同名对象字段不同 → 默认报 `ConflictError` 要求改名或
# 显式编辑；只有 `Answers#adopt_existing?` 为真才覆盖同名对象。
module Sebas
  module Platform
    module Setup
      # 文档结构不合法（根不是 mapping、某段类型不对）——与答案值无关。
      class DocumentError < AnswerError
      end

      # 与既有对象冲突（§3.1）：「字段不同则要求改名或显式选择编辑该对象」。
      class ConflictError < AnswerError
        getter conflicts : Array(String)

        def initialize(@conflicts : Array(String))
          super(@conflicts)
        end
      end

      # persona 落地计划（§2 过渡约定 + §3.4）：
      # - `yaml_value` 写进 `agents.<id>.persona_file`（过渡期用配置目录内绝对
      #   路径，保证从任意 CWD 启动时 loader 的悬空引用校验都通过）；
      # - `target` 实际文件路径；`create` 为真时提交阶段按「不存在才建」写最小
      #   人格文件，已存在绝不覆盖；
      # - `outside_config_dir` 为真表示用户显式给了配置目录外的路径：只校验
      #   存在性，绝不代其创建（避免 answers 里一个越界路径让 setup 往任意位置
      #   写文件）。
      record PersonaPlan, yaml_value : String, target : Path, create : Bool,
        outside_config_dir : Bool

      # 合并结果：目标 YAML 文本 + 本次真正改动的路径 + 说明/警告。
      # `changes` 为空 = 幂等重跑（§8.1：重跑不重复 agent / binding / 凭据条目）。
      record MergeResult, yaml : String, changes : Array(String),
        notes : Array(String), warnings : Array(String) do
        def changed? : Bool
          !changes.empty?
        end
      end

      # 扫码落地默认访问策略的绑定（提案 §4 Q4=A）：只放行扫码者本人的单聊。
      record AccessBinding, channel : String, account : String, peer : String, agent : String

      class Document
        getter config_dir : Path
        getter existing : String

        def initialize(@config_dir : Path, @existing : String = "")
          @config_dir = @config_dir.expand
        end

        # 提交阶段要建/校验的 persona 文件（与 `merge` 写进 YAML 的值同源）。
        def self.persona_plan(answers : Answers, config_dir : Path) : PersonaPlan
          dir = config_dir.expand
          raw = answers.persona_file || "agents/#{answers.agent_id}/SOUL.md"
          candidate = Path[raw]
          target = (candidate.absolute? ? candidate : dir / candidate).expand
          inside = within?(target, dir)
          PersonaPlan.new(target.to_s, target, inside, !inside)
        end

        # 目录包含判定用规范化的绝对路径比较（Windows 上 `\` 与 `/` 混用，
        # 逐段比较前先统一分隔符）。大小写不折叠：判不准就当「目录外」，走
        # 「只校验不创建」的保守分支。
        def self.within?(target : Path, dir : Path) : Bool
          target_prefix = normalize(target)
          dir_prefix = normalize(dir)
          target_prefix == dir_prefix || target_prefix.starts_with?("#{dir_prefix}/")
        end

        private def self.normalize(path : Path) : String
          path.to_s.gsub('\\', '/').rstrip('/')
        end

        # 结构化合并：把非秘密答案写进 AST，保留无关配置。
        # 返回的 YAML 尚未经过 `Config::Loader` 校验（由提交事务在暂存态校验）。
        def merge(answers : Answers) : MergeResult
          doc = parse_root
          changes = [] of String
          notes = [] of String
          warnings = [] of String
          persona = Document.persona_plan(answers, @config_dir)

          merge_provider(doc, answers, changes)
          merge_agent(doc, answers, persona, changes, notes, warnings)
          merge_channel(doc, answers, changes, notes) if answers.tui?
          merge_channel_accounts(doc, answers, changes)
          merge_telegram_manager(doc, answers, changes)
          merge_gateway(doc, answers, changes)
          note_plaintext_secrets(doc, warnings)
          MergeResult.new(doc.to_yaml, changes, notes, warnings)
        end

        # 扫码落地（M8.7-WP4 #823）：只合并一个渠道账号；默认访问绑定有创建者
        # 标识时追加，已有同特异度绑定则保留既有（先声明者优先，与 Routing::Table 一致）。
        # 返回的 YAML 尚未经过 `Config::Loader` 校验（由落地服务在写 vault 前校验）。
        def merge_landing(accounts : Array(ChannelAccount), binding : AccessBinding?) : MergeResult
          doc = parse_root
          changes = [] of String
          notes = [] of String
          warnings = [] of String

          accounts.each { |account| merge_channel_account(doc, account, changes) }
          merge_landing_binding(doc, binding, changes, notes) if binding
          MergeResult.new(doc.to_yaml, changes, notes, warnings)
        end

        # 路由预览（§3.6）：用既有 binding 集解析 `tui/local/<peer>`，确保没有
        # 更具体的旧 binding 把本地 peer 路由到别的 agent。返回警告文本。
        def route_warnings(answers : Answers, resolved_agent : String?, peer : String = "operator") : Array(String)
          return [] of String unless answers.tui?

          if resolved_agent.nil?
            ["no binding matches #{answers.channel}/local/#{peer}; the TUI would refuse to route"]
          elsif resolved_agent != answers.agent_id
            ["existing binding routes #{answers.channel}/local/#{peer} to agent '#{resolved_agent}', " \
             "not '#{answers.agent_id}'"]
          else
            [] of String
          end
        end

        private def parse_root : YAML::Any
          return YAML.parse("{}") if @existing.strip.empty?

          parsed = begin
            YAML.parse(@existing)
          rescue ex : YAML::ParseException
            raise DocumentError.new(["existing config is not valid YAML: #{ex.message}"])
          end
          return parsed if parsed.as_h?

          raise DocumentError.new(["existing config root must be a YAML mapping"])
        end

        private def merge_provider(doc : YAML::Any, answers : Answers, changes : Array(String)) : Nil
          providers = ensure_mapping(doc, "providers", "providers")
          entry = ensure_mapping(providers, answers.provider_id, "providers.#{answers.provider_id}")
          tag = "providers.#{answers.provider_id}"
          conflicts = [] of String
          if (current = scalar(entry, "protocol")) && current != answers.protocol && !answers.adopt_existing?
            conflicts << "#{tag}.protocol is '#{current}', answers ask for '#{answers.protocol}'"
          end
          if (url = answers.base_url) && (current = scalar(entry, "base_url")) &&
             current != url && !answers.adopt_existing?
            conflicts << "#{tag}.base_url is '#{current}', answers ask for '#{url}'"
          end
          raise ConflictError.new(conflicts) unless conflicts.empty?

          set_scalar(entry, "protocol", answers.protocol, "#{tag}.protocol", changes)
          if url = answers.base_url
            set_scalar(entry, "base_url", url, "#{tag}.base_url", changes)
          end
        end

        private def merge_agent(doc : YAML::Any, answers : Answers, persona : PersonaPlan,
                                changes : Array(String), notes : Array(String),
                                warnings : Array(String)) : Nil
          agents = ensure_mapping(doc, "agents", "agents")
          entry = ensure_mapping(agents, answers.agent_id, "agents.#{answers.agent_id}")
          tag = "agents.#{answers.agent_id}"
          conflicts = agent_conflicts(entry, answers, persona, tag)
          raise ConflictError.new(conflicts) unless conflicts.empty?

          set_scalar(entry, "provider", answers.provider_id, "#{tag}.provider", changes)
          set_scalar(entry, "model", answers.model, "#{tag}.model", changes)
          set_scalar(entry, "persona_file", persona.yaml_value, "#{tag}.persona_file", changes)
          if name = answers.agent_display_name
            set_scalar(entry, "display_name", name, "#{tag}.display_name", changes)
          end
          if persona.outside_config_dir
            warnings << "persona_file points outside the config directory (#{persona.target}); " \
                        "setup only verifies it and will not create it"
          end
          notes << "persona_file is written as an absolute path inside the config directory " \
                   "(the #274 resolver is not delivered yet; WP2/WP3 switch to a config-relative path)"
        end

        # 同名 agent 的字段冲突（§3.1）：默认要求改名或显式编辑，只有
        # `adopt_existing?` 才允许覆盖。
        private def agent_conflicts(entry : YAML::Any, answers : Answers,
                                    persona : PersonaPlan, tag : String) : Array(String)
          conflicts = [] of String
          return conflicts if answers.adopt_existing?

          add_conflict(conflicts, entry, "model", answers.model, tag)
          add_conflict(conflicts, entry, "provider", answers.provider_id, tag)
          add_conflict(conflicts, entry, "persona_file", persona.yaml_value, tag)
          conflicts
        end

        private def add_conflict(conflicts : Array(String), entry : YAML::Any, key : String,
                                 wanted : String, tag : String) : Nil
          current = scalar(entry, key)
          return unless current && current != wanted

          conflicts << "#{tag}.#{key} is '#{current}', answers ask for '#{wanted}'"
        end

        private def merge_channel(doc : YAML::Any, answers : Answers, changes : Array(String),
                                  notes : Array(String)) : Nil
          channels = ensure_mapping(doc, "channels", "channels")
          tui = ensure_mapping(channels, "tui", "channels.tui")
          accounts = ensure_sequence(tui, "accounts", "channels.tui.accounts")
          unless accounts.any? { |account| scalar_any(account, "id") == "local" }
            accounts << mapping_node({"id" => "local"})
            changes << "channels.tui.accounts[id=local]"
          end

          bindings = ensure_sequence(doc, "bindings", "bindings")
          existing = bindings.compact_map do |binding|
            next unless scalar_any(binding, "channel") == "tui"
            next unless scalar_any(binding, "account") == "local"
            next unless scalar_any(binding, "peer") == answers.peer

            scalar_any(binding, "agent")
          end
          if existing.empty?
            bindings << mapping_node({
              "channel" => "tui",
              "account" => "local",
              "peer"    => answers.peer,
              "agent"   => answers.agent_id,
            })
            changes << "bindings[channel=tui,account=local,peer=#{answers.peer}]"
          elsif existing.all? { |agent| agent == answers.agent_id }
            notes << "binding tui/local/#{answers.peer} already routes to #{answers.agent_id} (reused)"
          else
            # 同特异度的旧 binding 先声明者优先（Routing::Table），所以追加一条
            # 新 binding 并不能把它纠正过来——只能让用户手工改那一条。
            raise ConflictError.new([
              "bindings[channel=tui,account=local,peer=#{answers.peer}] already routes to " \
              "#{existing.uniq.join(", ")}; edit that binding manually or pick another peer " \
              "(answers ask for #{answers.agent_id})",
            ])
          end
        end

        # 渠道账号（#560）：非秘密字段直接落盘，秘密只留下 `keyring:` 引用。
        # 已有同名账号时只补字段/引用，不重排既有条目（保 diff 稳定）。
        private def merge_channel_accounts(doc : YAML::Any, answers : Answers,
                                           changes : Array(String)) : Nil
          return if answers.channels.empty?

          answers.channels.each { |account| merge_channel_account(doc, account, changes) }
        end

        # 单个渠道账号：非秘密字段直接落盘，秘密只留下 `keyring:` 引用。
        private def merge_channel_account(doc : YAML::Any, account : ChannelAccount,
                                          changes : Array(String)) : Nil
          label = "channels.#{account.channel}.accounts[id=#{account.id}]"
          kind = ensure_mapping(ensure_mapping(doc, "channels", "channels"),
            account.channel, "channels.#{account.channel}")
          accounts = ensure_sequence(kind, "accounts", "channels.#{account.channel}.accounts")
          entry = ensure_account(accounts, account.id, changes, label)
          fields = account.fields.keys
          fields.sort!
          fields.each do |field|
            set_scalar(entry, field, account.fields[field], "#{label}.#{field}", changes)
          end
          refs = ensure_mapping(entry, "credential_refs", "#{label}.credential_refs")
          account.credential_refs.each do |name, reference|
            set_scalar(refs, name, reference, "#{label}.credential_refs.#{name}", changes)
          end
        end

        # manager bot 一次性配置（M10.2-WP8 #882）：配置只写 token_ref 指针
        # （vault 条目由事务的 publish_telegram_manager 写）与 owner_user_id。
        private def merge_telegram_manager(doc : YAML::Any, answers : Answers, changes : Array(String)) : Nil
          manager = answers.telegram_manager
          return unless manager

          telegram = ensure_mapping(ensure_mapping(doc, "channels", "channels"),
            "telegram", "channels.telegram")
          manager_node = ensure_mapping(telegram, "manager_bot", "channels.telegram.manager_bot")
          set_scalar(manager_node, "token_ref",
            "keyring:telegram/__manager__/bot_token",
            "channels.telegram.manager_bot.token_ref", changes)
          set_scalar(manager_node, "owner_user_id", manager.owner_user_id.to_s,
            "channels.telegram.manager_bot.owner_user_id", changes)
        end

        private def merge_landing_binding(doc : YAML::Any, binding : AccessBinding,
                                          changes : Array(String), notes : Array(String)) : Nil
          bindings = ensure_sequence(doc, "bindings", "bindings")
          existing = bindings.compact_map do |node|
            next unless scalar_any(node, "channel") == binding.channel
            next unless scalar_any(node, "account") == binding.account
            next unless scalar_any(node, "peer") == binding.peer

            scalar_any(node, "agent")
          end
          if existing.empty?
            bindings << mapping_node({
              "channel" => binding.channel,
              "account" => binding.account,
              "peer"    => binding.peer,
              "agent"   => binding.agent,
            })
            changes << "bindings[channel=#{binding.channel},account=#{binding.account},peer=#{binding.peer}]"
          elsif existing.all? { |agent| agent == binding.agent }
            notes << "binding #{binding.channel}/#{binding.account}/#{binding.peer} already routes to #{binding.agent} (reused)"
          else
            notes << "binding #{binding.channel}/#{binding.account}/#{binding.peer} already routes to " \
                     "#{existing.uniq.join(", ")}; kept as-is"
          end
        end

        private def ensure_account(accounts : Array(YAML::Any), id : String,
                                   changes : Array(String), label : String) : YAML::Any
          existing = accounts.find { |node| scalar_any(node, "id") == id }
          return existing unless existing.nil?

          created = mapping_node({"id" => id})
          accounts << created
          changes << label
          created
        end

        private def merge_gateway(doc : YAML::Any, answers : Answers, changes : Array(String)) : Nil
          dir = answers.data_dir
          return if dir.nil?

          gateway = ensure_mapping(doc, "gateway", "gateway")
          if (current = scalar(gateway, "data_dir")) && current != dir && !answers.adopt_existing?
            raise ConflictError.new(["gateway.data_dir is '#{current}', answers ask for '#{dir}'"])
          end
          set_scalar(gateway, "data_dir", dir, "gateway.data_dir", changes)
        end

        # 目标 YAML 本来应「只含非秘密」（§4）。既有配置里如果已经有明文
        # api_key，本工具不替用户删（那会把运行中的凭据链断掉），但必须明说
        # gateway 启动时会把它迁进 vault——否则「已安全配置」就是假象。
        private def note_plaintext_secrets(doc : YAML::Any, warnings : Array(String)) : Nil
          plaintext = [] of String
          if providers = section(doc, "providers")
            providers.each do |name, entry|
              plaintext << "providers.#{name.as_s? || "?"}.api_key" if scalar(entry, "api_key")
            end
          end
          if agents = section(doc, "agents")
            agents.each do |name, entry|
              plaintext << "agents.#{name.as_s? || "?"}.api_key" if scalar(entry, "api_key")
            end
          end
          unless plaintext.empty?
            warnings << "existing plaintext credentials stay in the YAML (#{plaintext.join(", ")}); " \
                        "the gateway migrates them to the vault on start — re-run setup to move them out"
          end
        end

        private def section(doc : YAML::Any, key : String) : Hash(YAML::Any, YAML::Any)?
          doc.as_h[YAML::Any.new(key)]?.try(&.as_h?)
        end

        private def ensure_mapping(parent : YAML::Any, key : String,
                                   path : String) : YAML::Any
          mapping = parent.as_h
          if node = mapping[YAML::Any.new(key)]?
            raise DocumentError.new(["#{path} is not a YAML mapping"]) unless node.as_h?

            return node
          end
          created = YAML.parse("{}")
          mapping[YAML::Any.new(key)] = created
          created
        end

        private def ensure_sequence(parent : YAML::Any, key : String,
                                    path : String) : Array(YAML::Any)
          mapping = parent.as_h
          node = mapping[YAML::Any.new(key)]?
          if node
            sequence = node.as_a?
            raise DocumentError.new(["#{path} is not a YAML sequence"]) unless sequence
            return sequence
          end
          created = YAML::Any.new([] of YAML::Any)
          mapping[YAML::Any.new(key)] = created
          created.as_a
        end

        # 建一个小 mapping 节点：走 YAML.parse 而不是手搓 YAML::Any 的 raw
        # 类型（YAML 的哈希键是 YAML::Any，手搓容易构造出对不上的类型）。
        private def mapping_node(pairs : Hash(String, String)) : YAML::Any
          YAML.parse(pairs.to_yaml)
        end

        private def scalar(hash : Hash(YAML::Any, YAML::Any), key : String) : String?
          hash[YAML::Any.new(key)]?.try(&.as_s?)
        end

        private def scalar(node : YAML::Any, key : String) : String?
          node.as_h?.try { |hash| scalar(hash, key) }
        end

        private def scalar_any(node : YAML::Any, key : String) : String?
          scalar(node, key)
        end

        private def set_scalar(parent : YAML::Any, key : String, value : String,
                               path : String, changes : Array(String)) : Nil
          mapping = parent.as_h
          return if scalar(parent, key) == value

          mapping[YAML::Any.new(key)] = YAML::Any.new(value)
          changes << path
        end
      end
    end
  end
end
