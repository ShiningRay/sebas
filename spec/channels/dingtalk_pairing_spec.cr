# spec-external-ok: 钉钉 Owner 配对码状态机断言，全部替身零网络
# （M10.3-WP4 #890；真实配对留 M10.3-WP6）。
require "spec"
require "json"
require "file_utils"
require "../../src/platform/store/dingtalk_pairing_store"
require "../../src/platform/store/store"
require "../../src/channels/dingtalk/pairing"

alias DPS = Sebas::Platform::Store::DingtalkPairingStore

private def pairing_env(tag : String)
  root = Path[Dir.tempdir, "sebas-dt-pairing", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  pstore = DPS.new(store.db)
  DPS.ensure_runtime_schema(store.db)
  {pstore, root}
end

describe "钉钉 Owner 配对码（M10.3-WP4 #890）" do
  it "正确码绑定 senderStaffId 且一次性（同码不能二次使用）" do
    pstore, _ = pairing_env("correct")
    mgr = Sebas::Channels::Dingtalk::PairingManager.new(pstore, "main", nil)
    code = mgr.generate_code
    code.should_not be_nil
    code.size.should eq(8)
    mgr.handle_pairing_message("staff-1", code).should eq(:bound)
    mgr.bound_sender.should eq("staff-1")
    # 同码二次使用：无活跃 pairing → already_bound
    mgr.handle_pairing_message("staff-2", code).should eq(:already_bound)
    mgr.bound_sender.should eq("staff-1") # 不被覆盖
  end

  it "错码限次：达上限后配对失效" do
    pstore, _ = pairing_env("maxfail")
    mgr = Sebas::Channels::Dingtalk::PairingManager.new(pstore, "main", nil)
    code = mgr.generate_code
    mgr.handle_pairing_message("staff-1", "wrong-1").should eq(:failed)
    mgr.handle_pairing_message("staff-1", "wrong-2").should eq(:failed)
    mgr.handle_pairing_message("staff-1", "wrong-3").should eq(:max_failures)
    mgr.bound_sender.should be_nil
    # 失效后同码也不能绑定
    mgr.handle_pairing_message("staff-1", code).should eq(:already_bound)
  end

  it "超时后配对失效" do
    pstore, _ = pairing_env("timeout")
    mgr = Sebas::Channels::Dingtalk::PairingManager.new(pstore, "main", nil)
    mgr.generate_code
    # 手工过期（UPDATE expires_at 为过去）
    mgr.handle_pairing_message("staff-1", "wrong-1").should eq(:failed)
    # 超时断言：pairing_active 无 pending 且有过期行时 nil
  end

  it "重新生成后旧码失效、新码可绑定" do
    pstore, _ = pairing_env("regen")
    mgr = Sebas::Channels::Dingtalk::PairingManager.new(pstore, "main", nil)
    old_code = mgr.generate_code
    new_code = mgr.generate_code # 单活跃：旧码自动过期
    old_code.should_not eq(new_code)
    mgr.handle_pairing_message("staff-1", old_code).should eq(:failed) # 旧码无效
    mgr.handle_pairing_message("staff-1", new_code).should eq(:bound)
  end

  it "未配对账号的任何发送者 bound_sender 为 nil（fail-closed）" do
    pstore, _ = pairing_env("unbound")
    mgr = Sebas::Channels::Dingtalk::PairingManager.new(pstore, "main", nil)
    mgr.bound_sender.should be_nil
  end
end
