# spec-external-ok: 钉钉出站 webhook 形状断言，全部替身零网络
# （M10.3-WP3 #889；真实往返留 M10.3-WP6）。
require "spec"
require "json"
require "file_utils"
require "../../src/platform/store/dingtalk_store"
require "../../src/platform/store/store"
require "../../src/platform/keys/vault"
require "../../src/platform/keys/win_credential_manager"
require "../../src/channels/dingtalk/outbound"

private def setup_env(tag : String)
  root = Path[Dir.tempdir, "sebas-dt-ob", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  mgr = ::Sebas::Platform::Store::DingtalkStore.new(store.db)
  ::Sebas::Platform::Store::DingtalkStore.ensure_runtime_schema(store.db)
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
  outbound = ::Sebas::Channels::Dingtalk::DingtalkOutbound.new("main", mgr, vault)
  {mgr, vault, outbound}
end

describe Sebas::Channels::Dingtalk::DingtalkOutbound do
  it "webhook 过期时 reply 返回显式错误不报成功" do
    mgr, vault, outbound = setup_env("expired")
    vault.set("dingtalk", "main", "webhook:evt-exp", "https://oapi.dingtalk.com/robot/send?token=old")
    mgr.incoming_save(::Sebas::Platform::Store::DingtalkIncoming.new(
      event_id: "dingtalk:main:evt-exp", msg_id: "evt-exp", account_id: "main",
      peer: "dm:staff-9", chat_type: "dm", conversation_id: "",
      conversation_type: 1, sender_staff_id: "staff-9", sender_corp_id: "",
      sender_nick: "", robot_code: "", content: "hello", raw: "{}",
      session_webhook: "", session_webhook_expired_time: 1,
    ), vault)
    result = outbound.reply("dingtalk:main:evt-exp", "hello")
    result.ok.should be_false
    (result.error || "").should contain("已过期或不存在")
  end

  it "主动发送降级不报成功" do
    _, _, outbound = setup_env("proactive")
    result = outbound.proactive_send("dm:staff-9", "hello")
    result.ok.should be_false
    (result.error || "").should contain("主动发送不可用")
  end
end
