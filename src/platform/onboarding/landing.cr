# 扫码落地服务（M8.7-WP4 #823；提案 §3.3、§3.4；issue #823 验收口径）。
#
# 一条链路：凭据形状校验 → 生成 `credential_refs` → 先写 vault → 写配置
# （复用 `Setup::Rollback#write_atomic` 与 `Setup::Transaction` 的基线守卫）
# → 失败按引用回滚已写 vault 条目 → 探测 → 回执。
#
# 安全口径：
# - 回执、消息、notes 一律不含 secret 或完整凭据；
# - 同 app_id / bot_id 已挂在别的账号上时拒绝写入（避免长连接互踢）；
# - 平台未返回创建者标识时不写任何访问绑定（不降级成全开放）。
require "yaml"
require "path"
require "../../log"
require "../config/loader"
require "../keys/vault"
require "../setup/answers"
require "../setup/channel_accounts"
require "../setup/document"
require "../setup/rollback"
require "../setup/staging"
require "../setup/transaction"
require "./probe"

module Sebas
  module Platform
    module Onboarding
      # 落地请求：扫码流程（或未来的 `accounts create --qr`）产出的账号草稿。
      # `platform` 目前只有 lark 用到（feishu.cn / larksuite.com）。
      # `account_fields`（M10.2-WP1 #875）：平台返回的非秘密元数据，按渠道
      # 白名单（ACCOUNT_FIELD_KEYS）显式登记后并入账号字段；缺省空——lark/
      # wecom 行为不变，不作任意透传口。
      record LandingRequest,
        channel : String,
        account_id : String,
        platform : String,
        credentials : Hash(String, String),
        creator : String?,
        agent_id : String,
        account_fields : Hash(String, String) = {} of String => String

      enum ReceiptStatus
        Accepted
        Unverified
        Duplicate
        Rejected
        Failed
      end

      record Receipt,
        status : ReceiptStatus,
        channel : String,
        account_id : String,
        message : String,
        notes : Array(String) = [] of String,
        probe : ProbeResult? = nil,
        conflict : Symbol = :none do
        # Duplicate 也视为成功（已存在即幂等目标态），其余成功态只有 Accepted/Unverified。
        def ok? : Bool
          {ReceiptStatus::Accepted, ReceiptStatus::Unverified, ReceiptStatus::Duplicate}.includes?(@status)
        end

        def summary_line : String
          "扫码落地 #{@channel}/#{@account_id}：#{@message}"
        end

        # 同账号 id 但凭据不同：入口可询问用户后以 overwrite=true 重新落地。
        def overwrite_conflict? : Bool
          @conflict == :same_account_credentials
        end
      end

      class Landing
        include Setup::Rollback

        Log = ::Sebas::Log.for("onboarding.landing")

        SUPPORTED_CHANNELS = {"lark", "wecom", "weixin", "qqbot", "telegram", "dingtalk"}

        # 新写路径的凭据形状（提案 §3.2/§3.3）：键集必须精确一致。
        CREDENTIAL_KEYS = {
          "lark"   => %w[app_id app_secret],
          "wecom"  => %w[bot_id aibot_secret],
          "weixin" => %w[bot_token],         # M10.2-WP3 #877：iLink 唯一秘密（Loader 亦强制）
          "qqbot"  => %w[app_id app_secret], # M10.2-WP5 #879
          # telegram（M10.2-WP7 #881）：Managed Bots 唯一秘密同 weixin 形态
          # （Loader 三形态强制 credential_refs > credentials > 旧 bot_token）。
          "telegram" => %w[bot_token],
          # dingtalk（M10.3-WP1 #887）：客户端身份与密钥成对写入 vault。
          "dingtalk" => %w[client_id client_secret],
        }

        # 各渠道可登记的非秘密账号元数据字段（M10.2-WP1 #875，契约 §4）：
        # 显式白名单——平台返回的元数据只映射到登记过的键，未知键整单拒绝
        # （不作任意透传口）；值不可为空。lark/wecom 现版为空集（行为不变）；
        # weixin/qqbot/telegram 在各自 WP 登记自己的键集。
        ACCOUNT_FIELD_KEYS = {
          "lark"  => [] of String,
          "wecom" => [] of String,
          # weixin（M10.2-WP3 #877）：bot_id 为 ilink 身份、api_base_url 为
          # confirmed.baseurl（运行期出站主机）——均非秘密结构字段。
          "weixin" => %w[bot_id api_base_url],
          # qqbot（M10.2-WP5 #879）：手工凭据路径，暂无非秘密元数据字段。
          "qqbot" => [] of String,
          # telegram（M10.2-WP7 #881）：bot_username 为非秘密 immutable 身份
          # （Landing 以 bot id/username 判重，不按 token）。
          "telegram" => %w[bot_username],
          # dingtalk：平台不返回额外元数据；client_id 由 Landing 从凭据写入账号
          # 身份字段（详见 build_account）。
          "dingtalk" => [] of String,
        }

        LARK_PLATFORMS = {"feishu.cn", "larksuite.com"}

        getter config_path : Path
        getter vault : Keys::EncryptedFileVault
        getter prober : Prober
        getter vault_path : Path

        def initialize(@config_path : Path, @vault : Keys::EncryptedFileVault,
                       @prober : Prober = NetworkProber.new,
                       @hooks : Setup::Transaction::Hooks = Setup::Transaction::Hooks.new)
          @vault_path = @vault.file
        end

        # 落地一条扫码请求，绝不抛异常：所有失败转成 Rejected / Failed 回执。
        def land(request : LandingRequest, overwrite : Bool = false) : Receipt
          if problem = validate_request(request)
            return rejected(request, problem)
          end

          account = begin
            build_account(request)
          rescue ex : Setup::AnswerError
            return rejected(request, "账号形状不合法：#{ex.problems.join("; ")}")
          end

          if error = reload_vault
            return failed(request, "无法读取 vault：#{error}")
          end

          original = read_config
          existing = existing_accounts(original, request.channel)
          if conflict = check_existing(request, existing, overwrite)
            return conflict
          end

          merge = build_merged(request, account, original)
          return merge if merge.is_a?(Receipt)
          merge = merge.as(Setup::MergeResult)
          @hooks.fire("after_validate")

          notes = merge.notes.dup
          if overwrite && existing.any? { |entry| entry.id == request.account_id }
            notes << "已覆盖原有账号 #{request.channel}/#{request.account_id} 的配置与凭据"
          end
          if request.creator.nil?
            if landing_solo?(merge.yaml)
              notes << "平台未返回创建者标识：未自动生成访问绑定；solo 模式默认路由仍放行入站到唯一 agent。"
            elsif request.channel == "dingtalk"
              notes << "平台未返回创建者标识：未自动生成访问绑定，账号尚未配对；" \
                       "请完成钉钉 owner 配对后再使用（配对前不会放行任何发送者）。"
            else
              notes << "平台未返回创建者标识：未自动生成访问绑定，当前不会放行任何发送者；请手工配置 bindings 后再使用。"
            end
          end

          if failure = publish(request, merge.yaml, notes)
            return failure
          end
          probe_and_receipt(request, notes)
        end

        # notes 文案判定与已通过的 build_merged 校验用同一 Loader（含 env 展开）；失败不会到这里，兜底 false。
        private def landing_solo?(yaml : String) : Bool
          Config::Loader.from_content(yaml, @config_path.parent).solo?
        rescue Config::ConfigError
          false
        end

        private def read_config : String
          File.exists?(@config_path) ? File.read(@config_path) : ""
        end

        private def reload_vault : String?
          @vault.reload!
          nil
        rescue ex : Keys::VaultError
          ex.message || ex.class.name
        end

        private def build_merged(request : LandingRequest,
                                 account : Setup::ChannelAccount | LandingAccount,
                                 original : String) : Setup::MergeResult | Receipt
          binding = request.creator.try do |creator|
            Setup::AccessBinding.new(request.channel, request.account_id, creator, request.agent_id)
          end
          document = Setup::Document.new(@config_path.parent, original)
          merge = if account.is_a?(LandingAccount)
                    document.merge_landing([account], binding)
                  else
                    document.merge_landing([account], binding)
                  end
          begin
            Config::Loader.from_content(merge.yaml, @config_path.parent)
          rescue ex : Config::ConfigError
            return rejected(request, "合并后的配置未通过校验，未写入：#{ex.message}")
          end
          merge
        rescue ex : Setup::DocumentError
          failed(request, "合并配置失败：#{ex.message}")
        end

        # 返回 nil 表示写入成功；非 nil 为失败回执（已回滚本次凭据）。
        private def publish(request : LandingRequest, yaml : String,
                            notes : Array(String)) : Receipt?
          baseline = Setup::Baseline.capture(@config_path, @vault_path)
          if baseline.config_changed?(@config_path) || baseline.vault_changed?(@vault_path)
            return failed(request, "写入前检测到配置或 vault 被外部修改，未写入；请重试。", notes)
          end
          written = [] of {name: String, previous: String?}
          begin
            last_vault_digest = write_vault_entries(request, baseline, written)
            @hooks.fire("after_vault_write")
            if baseline.config_changed?(@config_path) ||
               Setup::Transaction.file_digest(@vault_path) != last_vault_digest
              raise "配置或 vault 在写入期间被外部修改"
            end
            write_atomic(@config_path, yaml, 0o600)
            nil
          rescue ex
            rollback_vault(request, written)
            failed(request, "写入失败，已回滚本次凭据：#{ex.message}", notes)
          end
        end

        private def write_vault_entries(request : LandingRequest, baseline : Setup::Baseline,
                                        written : Array({name: String, previous: String?})) : String?
          last_vault_digest = baseline.vault_digest
          request.credentials.each do |name, value|
            @vault.reload!
            if Setup::Transaction.file_digest(@vault_path) != last_vault_digest
              raise "vault 在写入期间被外部修改"
            end
            previous = @vault.get(request.channel, request.account_id, name)
            written << {name: name, previous: previous}
            @vault.set(request.channel, request.account_id, name, value)
            last_vault_digest = Setup::Transaction.file_digest(@vault_path)
          end
          last_vault_digest
        end

        private def probe_and_receipt(request : LandingRequest,
                                      notes : Array(String)) : Receipt
          probe_result = begin
            @prober.probe(request.channel, request.platform, request.credentials)
          rescue ex
            ProbeResult.failed("探测异常：#{ex.message || ex.class.name}")
          end

          if probe_result.verified
            Receipt.new(ReceiptStatus::Accepted, request.channel, request.account_id,
              "accepted：账号已写入并探测通过", notes, probe_result)
          else
            Receipt.new(ReceiptStatus::Unverified, request.channel, request.account_id,
              "已保存、连接未验证：账号已写入，但探测未通过（#{probe_result.message}）",
              notes, probe_result)
          end
        end

        private def rejected(request : LandingRequest, message : String,
                             notes : Array(String) = [] of String) : Receipt
          Receipt.new(ReceiptStatus::Rejected, request.channel, request.account_id, message, notes)
        end

        private def failed(request : LandingRequest, message : String,
                           notes : Array(String) = [] of String) : Receipt
          Receipt.new(ReceiptStatus::Failed, request.channel, request.account_id, message, notes)
        end

        private def validate_request(request : LandingRequest) : String?
          unless SUPPORTED_CHANNELS.includes?(request.channel)
            return "渠道 #{request.channel} 不支持扫码落地"
          end
          expected = CREDENTIAL_KEYS[request.channel]
          keys = request.credentials.keys.sort!
          unless keys == expected.sort
            return "凭据形状不合法：期望 #{expected.sort.join(", ")}，实际 #{keys.join(", ")}"
          end
          if request.credentials.any? { |_, value| value.strip.empty? }
            return "凭据含空值，已拒绝写入"
          end
          if request.channel == "lark" && !request.platform.empty? &&
             !LARK_PLATFORMS.includes?(request.platform)
            return "lark 账号 platform 只能是 #{LARK_PLATFORMS.join(" / ")}（实际 #{request.platform}）"
          end
          if request.channel == "dingtalk" && !request.account_id.matches?(Setup::Answers::ID_PATTERN)
            return "dingtalk 账号 id 必须是稳定小写标识（实际 '#{request.account_id}'）"
          end
          if request.agent_id.strip.empty?
            return "缺少访问绑定目标 agent_id"
          end
          if problem = validate_account_fields(request)
            return problem
          end
          nil
        end

        # 账号元数据字段校验（M10.2-WP1 #875）：空值先拒（值卫生），未登记键
        # 整单拒绝——非秘密元数据按渠道显式登记才可落账号字段。
        private def validate_account_fields(request : LandingRequest) : String?
          if request.account_fields.any? { |_, value| value.strip.empty? }
            return "账号字段含空值，已拒绝写入"
          end
          allowed = ACCOUNT_FIELD_KEYS[request.channel]
          unknown = request.account_fields.keys.reject { |key| allowed.includes?(key) }
          unless unknown.empty?
            return "账号字段不合法：#{unknown.sort.join(", ")} 不在渠道 #{request.channel} 的可登记字段内"
          end
          nil
        end

        private def build_account(request : LandingRequest) : Setup::ChannelAccount | LandingAccount
          fields = if request.channel == "lark"
                     platform = request.platform.empty? ? "feishu.cn" : request.platform
                     {"platform" => platform, "receive" => "ws-longconn"}
                   elsif request.channel == "weixin"
                     # M10.2-WP3 #877：bot_type 是 schema 缺省（=3），不显式落
                     # 字段（CHANNEL_FIELDS 白名单不含它）；bot_id/api_base_url
                     # 由 confirmed 元数据经 account_fields 白名单并入（下方 merge）。
                     {} of String => String
                   elsif request.channel == "dingtalk"
                     # client_id 是非秘密身份字段，供 Loader 做同渠道唯一性校验；
                     # client_id/client_secret 仍按凭据键集写入 vault 与引用。
                     {"client_id" => request.credentials["client_id"]? || ""}
                   elsif request.channel == "qqbot"
                     # app_id 是 Loader 强制的顶层非秘密身份字段（跨账号唯一）；
                     # 走 LandingAccount 不经 ChannelAccount::CHANNEL_FIELDS 闭表，
                     # 避免 setup 手工向导把 app_id 当非秘密字段再问一遍（#1124）。
                     {"app_id" => request.credentials["app_id"]? || ""}
                   else
                     {"mode" => "aibot-longconn"}
                   end
          # 白名单内的账号元数据并入结构字段（凭据走 credential_refs/vault，
          # 互不混写；lark/wecom 空集 → 行为与既有 spec 完全一致）。
          request.account_fields.each do |key, value|
            fields = fields.merge({key => value})
          end
          if request.channel == "dingtalk" || request.channel == "qqbot"
            refs = {} of String => String
            request.credentials.each_key do |name|
              refs[name] = "keyring:#{request.channel}/#{request.account_id}/#{name}"
            end
            return LandingAccount.new(request.channel, request.account_id, fields, refs)
          end
          account = Setup::ChannelAccount.new(request.channel, request.account_id, fields)
          request.credentials.each do |name, value|
            account = account.with_credential(name, value)
          end
          account
        end

        private def existing_accounts(original : String,
                                      channel : String) : Array(ExistingAccount)
          list = [] of ExistingAccount
          return list if original.strip.empty?
          root = begin
            YAML.parse(original)
          rescue YAML::ParseException
            return list
          end
          accounts_node = root["channels"]?.try(&.[channel]?).try(&.["accounts"]?)
          return list unless accounts_node
          array = accounts_node.as_a?
          return list unless array
          array.each do |node|
            id = node["id"]?.try(&.as_s?)
            next unless id
            values = {} of String => String
            if refs = node["credential_refs"]?.try(&.as_h?)
              refs.each do |key, value|
                ref = value.as_s?
                next unless ref
                if resolved = resolve_reference(ref)
                  values[key.to_s] = resolved
                end
              end
            end
            if creds = node["credentials"]?.try(&.as_h?)
              creds.each do |key, value|
                plain = value.as_s?
                next unless plain
                values[key.to_s] ||= plain
              end
            end
            # dingtalk 的非秘密 client_id 身份字段（WP1）：即使 vault 引用暂时
            # 解析不到，也能对已有账号做同 client_id 拒绝。
            if cid = node["client_id"]?.try(&.as_s?)
              values["client_id"] ||= cid
            end
            list << ExistingAccount.new(id, values)
          end
          list
        end

        private def resolve_reference(ref : String) : String?
          return unless ref.starts_with?("keyring:")
          parts = ref.lchop("keyring:").split("/")
          return unless parts.size == 3
          @vault.get(parts[0], parts[1], parts[2])
        rescue Keys::VaultError
          nil
        end

        # 同账号 id 且凭据一致 → Duplicate；同 id 不同凭据默认 Rejected 并标
        # overwrite_conflict?（入口可询问后带 overwrite=true 重试）；仍被同
        # 应用挂在别的账号 → Rejected（提案 §5：避免长连接互踢）。
        private def check_existing(request : LandingRequest,
                                   existing : Array(ExistingAccount),
                                   overwrite : Bool = false) : Receipt?
          if same = existing.find { |account| account.id == request.account_id }
            if receipt = same_account_receipt(request, same, overwrite)
              return receipt
            end
          end
          identity_conflict(request, existing, overwrite)
        end

        private def same_account_receipt(request : LandingRequest, same : ExistingAccount,
                                         overwrite : Bool) : Receipt?
          if request.credentials.all? { |name, value| same.value(name) == value }
            return Receipt.new(ReceiptStatus::Duplicate, request.channel, request.account_id,
              "已存在：账号 #{request.channel}/#{request.account_id} 及凭据一致，未重复写入。")
          end
          return if overwrite
          Receipt.new(ReceiptStatus::Rejected, request.channel, request.account_id,
            "账号 #{request.channel}/#{request.account_id} 已存在且凭据不同；" \
            "请先删除旧账号再创建（避免长连接互踢）。",
            conflict: :same_account_credentials)
        end

        private def identity_conflict(request : LandingRequest, existing : Array(ExistingAccount),
                                      overwrite : Bool) : Receipt?
          identity_names = if request.channel == "lark" || request.channel == "qqbot"
                             ["app_id"]
                           elsif request.channel == "dingtalk"
                             ["client_id"]
                           else
                             ["bot_id", "corpid"]
                           end
          # weixin（M10.2-WP3 #877）：ilink 身份在账号字段 bot_id（非秘密），
          # 不在凭据（唯一秘密 bot_token）；同 bot_id 只允许一个账号。
          identity_value = if request.channel == "lark" || request.channel == "qqbot"
                             request.credentials["app_id"]?
                           elsif request.channel == "weixin"
                             request.account_fields["bot_id"]?
                           elsif request.channel == "dingtalk"
                             request.credentials["client_id"]?
                           else
                             request.credentials["bot_id"]?
                           end
          return unless identity_value

          existing.each do |candidate|
            next if overwrite && candidate.id == request.account_id
            next unless identity_names.any? { |name| candidate.value(name) == identity_value }
            return Receipt.new(ReceiptStatus::Rejected, request.channel, request.account_id,
              "同一应用（#{identity_names.first}）已绑定在账号 #{request.channel}/#{candidate.id}；" \
              "请先删除旧账号再创建（避免长连接互踢）。",
              conflict: :identity_bound_elsewhere)
          end
          nil
        end

        private def rollback_vault(request : LandingRequest,
                                   written : Array({name: String, previous: String?})) : Nil
          begin
            @vault.reload!
          rescue ex
            Log.warn { "落地回滚：vault reload 失败（#{ex.message}），按内存快照继续" }
          end
          written.reverse_each do |entry|
            if previous = entry[:previous]
              @vault.set(request.channel, request.account_id, entry[:name], previous)
            else
              @vault.delete(request.channel, request.account_id, entry[:name])
            end
          rescue ex
            Log.warn { "落地回滚：vault 条目恢复失败（#{entry[:name]}）：#{ex.message}" }
          end
        end

        record ExistingAccount, id : String, values : Hash(String, String) do
          def value(name : String) : String?
            @values[name]?
          end
        end

        # ---- binded_redirect 幂等判定入口（M10.2-WP1 #875，契约 §4）----

        # 判定结果：恰一 → duplicate（幂等目标态，带唯一账号 id）；零/多 →
        # ambiguous（失败并提示选择已有账号）。不猜测身份、不覆盖 vault。
        record BindedRedirectDecision, duplicate : Bool, account_id : String? do
          def duplicate? : Bool
            @duplicate
          end
        end

        # `binded_redirect` 的身份唯一性判定：调用方先按本地 token 解析候选
        # 账号 id 集（解析机制归各渠道适配器），本入口只做闭集判定——仅当
        # 「本次发送的本地 token 恰好对应一个账号」时返回 duplicate。
        def self.binded_redirect(matches : Array(String)) : BindedRedirectDecision
          if matches.size == 1
            BindedRedirectDecision.new(true, matches[0])
          else
            BindedRedirectDecision.new(false, nil)
          end
        end
      end
    end
  end
end

require "./landing_dingtalk"
