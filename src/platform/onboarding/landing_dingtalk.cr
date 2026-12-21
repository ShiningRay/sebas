# 钉钉落地账号的载体（M10.3-WP1 #887）。
#
# `Setup::ChannelAccount` 的渠道闭表由 setup 入口维护（M10.3-WP5 #891 才把
# dingtalk 加入向导），而 WP1 已要求 Landing 可写 dingtalk 账号。此处在
# onboarding 层携带仅 Landing 需要的字段，并通过同类的 `Setup::Document`
# 结构化合并写回，不触碰 setup 的闭表，也不另造配置写路径。
require "./landing"

module Sebas
  module Platform
    module Onboarding
      record LandingAccount,
        channel : String,
        id : String,
        fields : Hash(String, String),
        credential_refs : Hash(String, String)
    end
  end
end

class Sebas::Platform::Setup::Document
  # 与既有 `merge_landing(Array(Setup::ChannelAccount), …)` 同一合并语义，
  # 只是账号载体换成 LandingAccount（字段 + 凭据引用，不含明文秘密）。
  def merge_landing(accounts : Array(::Sebas::Platform::Onboarding::LandingAccount),
                    binding : AccessBinding?) : MergeResult
    doc = parse_root
    changes = [] of String
    notes = [] of String
    warnings = [] of String

    accounts.each { |account| merge_landing_account(doc, account, changes) }
    merge_landing_binding(doc, binding, changes, notes) if binding
    MergeResult.new(doc.to_yaml, changes, notes, warnings)
  end

  private def merge_landing_account(doc : YAML::Any,
                                    account : ::Sebas::Platform::Onboarding::LandingAccount,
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
end
