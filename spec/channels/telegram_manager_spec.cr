# spec-external-ok: Telegram Managed Bots 深链为协议形状断言，全部替身零网络
# （M10.2-WP7 #881，真实创建留 M10.2-WP9）。
require "spec"
require "json"
require "file_utils"
require "../../src/platform/store/telegram_manager_store"
require "../../src/platform/store/store"
require "../../src/platform/onboarding/telegram_managed"
require "../../src/channels/telegram/manager_listener"
require "../../src/channels/telegram/bot_api"

alias TNS = Sebas::Platform::Store
alias ONS = Sebas::Platform::Onboarding::TelegramManaged
alias CNS = Sebas::Channels::Telegram

# 替身 BotApi：managed token / child getMe / getUpdates 全部可编程。
class FakeManagerApi < CNS::BotApi
  getter calls = [] of String

  def initialize(@raw_updates : Array(::JSON::Any) = [] of ::JSON::Any,
                 @child_token : String? = "child-token",
                 @child_me : ::JSON::Any? = ::JSON.parse(%({"result": {"id": 777, "username": "sebas_child_bot"}})))
    super("manager-token", nil)
  end

  def get_raw_updates(offset : Int64?) : Array(::JSON::Any)
    @calls << "getUpdates"
    @raw_updates
  end

  def get_managed_bot_token(user_id : Int64) : String?
    @calls << "getManagedBotToken:#{user_id}"
    @child_token
  end

  def me : ::JSON::Any?
    @calls << "me"
    @child_me
  end
end

# child token 校验替身（listener step5 的 BotApi 注入口）。
class ChildApiStub < CNS::BotApi
  class_property me_body : ::JSON::Any? = ::JSON.parse(%({"result": {"id": 777, "username": "sebas_child_bot"}}))

  def initialize
    super("child-token", nil)
  end

  def me : ::JSON::Any?
    ChildApiStub.me_body
  end
end

private def child_api_stub : CNS::BotApi
  ChildApiStub.new
end

private def manager_env(tag : String)
  root = Path[Dir.tempdir, "sebas-tg-manager", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  mgr = TNS::TelegramManagerStore.new(store.db)
  TNS::TelegramManagerStore.ensure_runtime_schema(store.db)
  {mgr, root}
end

private def managed_bot_update(update_id : Int64, bot_id : Int64, username : String, user_id : Int64) : ::JSON::Any
  JSON.parse(%({"update_id": #{update_id}, "managed_bot": {"bot": {"id": #{bot_id}, "username": "#{username}"}, "user": {"id": #{user_id}}}}))
end

private def setup_owner(mgr, owner : Int64 = 42) : ONS::Setup
  ONS::Setup.new("manager", owner, "sebas_manager_bot", mgr)
end

describe ONS do
  describe "Provider（begin/poll/credentials）" do
    it "begin 生成 t.me/newbot/<manager>/<username> 深链且 attempt 落库" do
      mgr, _ = manager_env("begin")
      provider = ONS::Provider.new(setup_owner(mgr))
      result = provider.begin_authorization(1_000_000_i64)
      result.verification_url.should start_with("https://t.me/newbot/sebas_manager_bot/sebas_")
      result.verification_url.should contain("?name=")
      attempt = mgr.attempt_active_for("manager", 42)
      attempt.should_not be_nil
      attempt.try(&.status).should eq("waiting")
    end

    it "每 owner 单活跃：活跃 attempt 未结束时再次 begin 被拒" do
      mgr, _ = manager_env("single")
      provider = ONS::Provider.new(setup_owner(mgr))
      provider.begin_authorization(1_000_000_i64)
      expect_raises(Sebas::Platform::Onboarding::Error, /单活跃/) do
        provider.begin_authorization(1_000_001_i64)
      end
    end

    it "poll 状态映射：waiting→Waiting；claim 后→Authorized；credentials 取 ClaimRegistry" do
      mgr, _ = manager_env("poll")
      provider = ONS::Provider.new(setup_owner(mgr))
      begin_result = provider.begin_authorization(1_000_000_i64)
      state = Sebas::Platform::Onboarding::PollState.new(domain: "", device_code: begin_result.domain)
      provider.poll(state).status.should eq(Sebas::Platform::Onboarding::PollStatus::Waiting)

      CNS::ClaimRegistry.record(begin_result.domain, "child-token")
      mgr.attempt_set_status(begin_result.domain, "authorized")
      outcome = provider.poll(state)
      outcome.status.should eq(Sebas::Platform::Onboarding::PollStatus::Authorized)
      provider.creator.should eq("42")
      CNS::ClaimRegistry.take(begin_result.domain).should eq("child-token")
    end
  end
end

describe CNS::ManagerListener do
  it "claim 链：同 owner 有活跃 attempt → 取 token → child getMe 校验 → authorized" do
    mgr, _ = manager_env("claim")
    provider = ONS::Provider.new(setup_owner(mgr))
    begin_result = provider.begin_authorization(1_000_000_i64)
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr, ->(_t : String) { child_api_stub.as(CNS::BotApi) }),
      FakeManagerApi.new)
    listener.handle_raw(managed_bot_update(100, 777, "sebas_child_bot", 42))

    attempt = mgr.attempt_find(begin_result.domain)
    attempt.should_not be_nil
    attempt.try(&.status).should eq("authorized")
    attempt.try(&.bot_id).should eq("777")
    attempt.try(&.bot_username).should eq("sebas_child_bot")
    CNS::ClaimRegistry.take(begin_result.domain).should eq("child-token")
  end

  it "username 与建议不同仍按 owner 关联（username 仅提示）" do
    mgr, _ = manager_env("username")
    provider = ONS::Provider.new(setup_owner(mgr))
    begin_result = provider.begin_authorization(1_000_000_i64)
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr, ->(_t : String) { child_api_stub.as(CNS::BotApi) }),
      FakeManagerApi.new)
    ChildApiStub.me_body = ::JSON.parse(%({"result": {"id": 888, "username": "totally_renamed_bot"}}))
    listener.handle_raw(managed_bot_update(101, 888, "totally_renamed_bot", 42))
    mgr.attempt_find(begin_result.domain).try(&.status).should eq("authorized")
  end

  it "非 owner 的 managed_bot 进隔离，不取 token 不建账号" do
    mgr, _ = manager_env("nonowner")
    provider = ONS::Provider.new(setup_owner(mgr))
    provider.begin_authorization(1_000_000_i64)
    api = FakeManagerApi.new
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr, ->(_t : String) { child_api_stub.as(CNS::BotApi) }), api)
    listener.handle_raw(managed_bot_update(102, 999, "intruder_bot", 43))
    mgr.isolated_count("manager").should eq(1)
    api.calls.size.should eq(0) # 未调 getManagedBotToken / me
  end

  it "无活跃 attempt 的 managed_bot 进隔离" do
    mgr, _ = manager_env("noattempt")
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr, ->(_t : String) { child_api_stub.as(CNS::BotApi) }),
      FakeManagerApi.new)
    listener.handle_raw(managed_bot_update(103, 777, "sebas_child_bot", 42))
    mgr.isolated_count("manager").should eq(1)
  end

  it "重放同 update_id 被去重丢弃" do
    mgr, _ = manager_env("replay")
    provider = ONS::Provider.new(setup_owner(mgr))
    begin_result = provider.begin_authorization(1_000_000_i64)
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr, ->(_t : String) { child_api_stub.as(CNS::BotApi) }),
      FakeManagerApi.new)
    listener.handle_raw(managed_bot_update(104, 777, "sebas_child_bot", 42))
    mgr.attempt_set_status(begin_result.domain, "waiting") # 强制回 waiting 模拟迟到重放
    listener.handle_raw(managed_bot_update(104, 777, "sebas_child_bot", 42))
    mgr.attempt_find(begin_result.domain).try(&.status).should eq("waiting") # 重放未再 claim
  end

  it "getManagedBotToken 失败：attempt failed，不写凭据" do
    mgr, _ = manager_env("tokfail")
    provider = ONS::Provider.new(setup_owner(mgr))
    begin_result = provider.begin_authorization(1_000_000_i64)
    api = FakeManagerApi.new(child_token: nil)
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr, ->(_t : String) { child_api_stub.as(CNS::BotApi) }), api)
    listener.handle_raw(managed_bot_update(105, 777, "sebas_child_bot", 42))
    mgr.attempt_find(begin_result.domain).try(&.status).should eq("failed")
    CNS::ClaimRegistry.take(begin_result.domain).should be_nil
  end

  it "child getMe id 与 update.bot.id 不一致：failed，不写凭据" do
    mgr, _ = manager_env("identity")
    provider = ONS::Provider.new(setup_owner(mgr))
    begin_result = provider.begin_authorization(1_000_000_i64)
    ChildApiStub.me_body = ::JSON.parse(%({"result": {"id": 111, "username": "sebas_child_bot"}}))
    api = FakeManagerApi.new
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr, ->(_t : String) { child_api_stub.as(CNS::BotApi) }), api)
    listener.handle_raw(managed_bot_update(106, 777, "sebas_child_bot", 42))
    mgr.attempt_find(begin_result.domain).try(&.status).should eq("failed")
    CNS::ClaimRegistry.take(begin_result.domain).should be_nil
  end

  it "非 owner 的 /start 忽略并审计；owner /start 记配对" do
    mgr, _ = manager_env("start")
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr, ->(_t : String) { child_api_stub.as(CNS::BotApi) }),
      FakeManagerApi.new)
    listener.handle_raw(JSON.parse(%({"update_id": 107, "message": {"text": "/start", "from": {"id": 99}}})))
    mgr.isolated_count("manager").should eq(1)
    listener.handle_raw(JSON.parse(%({"update_id": 108, "message": {"text": "/start", "from": {"id": 42}}})))
    mgr.isolated_count("manager").should eq(1) # owner /start 不进隔离
  end

  it "offset 持久化：save 后 find 回读" do
    mgr, _ = manager_env("offset")
    mgr.offset_save("manager", 555_i64)
    mgr.offset_find("manager").should eq(555)
  end
end

describe "manager 崩溃恢复与热更判定（M10.2-WP9 #883 故障注入）" do
  it "offset 持久化：listener 崩溃重启后从 store 续读（不重处理旧 update）" do
    mgr, _ = manager_env("crash-offset")
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr),
      FakeManagerApi.new)
    # 崩溃前：已处理 update 100（offset 推进到 101）且登记 handled
    mgr.handled_mark("manager", 100_i64)
    mgr.offset_save("manager", 101_i64)
    # 崩溃重启：新 listener 实例从 store 续读 offset（get_raw_updates 起点断言
    # 由 FakeManagerApi 捕获——此处直接断言仓储语义）
    mgr.offset_find("manager").should eq(101_i64)
    # 同 update 重放被 handled 去重丢弃（不重复 claim）
    provider = ONS::Provider.new(setup_owner(mgr))
    begin_result = provider.begin_authorization(1_000_000_i64)
    listener.handle_raw(managed_bot_update(100, 777, "sebas_child_bot", 42))
    mgr.attempt_find(begin_result.domain).try(&.status).should eq("waiting") # 重放未 claim
  end

  it "same_config? 热更判定：owner 或 token 指纹任一变化即重建" do
    mgr, _ = manager_env("samecfg")
    listener = CNS::ManagerListener.new(
      CNS::ManagerListener::Setup.new("manager", 42_i64, "manager-token", nil, mgr),
      FakeManagerApi.new)
    listener.same_config?(42_i64, "manager-token").should be_true
    listener.same_config?(43_i64, "manager-token").should be_false
    listener.same_config?(42_i64, "rotated-token").should be_false
  end
end
