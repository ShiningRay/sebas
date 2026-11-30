require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/capture"
require "../../src/orchestration/capture_clarification"
require "../../src/platform/store/store"

# 一句话捕获 spec（M5.3-WP1）：四条话术各产出合法 Commitment 且状态正确；
# 缺字段进澄清态不静默丢；补全走 update 不新建（T07）。时间锚固定为
# 2026-11-30（周一）12:00 UTC，时区 Asia/Shanghai（全年 +8，无 DST 干扰）。
CAP_NOW = ::Time.utc(2026, 11, 30, 12, 0, 0)
CAP_TZ  = ::Time::Location.load("Asia/Shanghai")

CAPTURE = ::Sebas::Orchestration::CommitmentCapture

# 枚举成员直取常量：经常量别名的成员路径在 Crystal 不可达
# （别名不展开命名空间成员），全路径一次取值即可
CAP_OK      = ::Sebas::Orchestration::CommitmentCapture::Status::Captured
CAP_CLARIFY = ::Sebas::Orchestration::CommitmentCapture::Status::NeedsClarification
CAP_REJECT  = ::Sebas::Orchestration::CommitmentCapture::Status::Rejected
CAP_APPLIER = ::Sebas::Orchestration::CommitmentCapture::Applier
CAP_BASIS   = ::Sebas::Orchestration::CommitmentCapture::ClarifyBasis
CAP_RESULT  = ::Sebas::Orchestration::CommitmentCapture::Result

def cap_tmp_store
  dir = Path[Dir.tempdir, "sebas-capture-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def cap_parse(text : String, tz : ::Time::Location? = CAP_TZ, now : ::Time = CAP_NOW,
              owner : String = "user") : ::Sebas::Orchestration::CommitmentCapture::Result
  CAPTURE.parse(text, now, tz, owner)
end

def cap_draft(r : ::Sebas::Orchestration::CommitmentCapture::Result) : ::Sebas::Orchestration::CommitmentCapture::Draft
  d = r.draft
  raise "捕获缺 draft：#{r.reason}" if d.nil?
  d
end

def cap_commitment(id : String, state : String = "needs_clarification",
                   missing : String? = nil, clarify_by : String? = nil,
                   due_at : String? = nil) : ::Sebas::Platform::Store::CommitmentRow
  ::Sebas::Platform::Store::CommitmentRow.new(
    id: id, outcome: "检查材料", source: "会议前两周帮我检查材料。", owner: "user", state: state,
    due_at: due_at, prepare_window: nil, due_wall: nil, due_tz: nil,
    completion_condition: nil, followup_policy: nil, remind_policy: nil,
    plan_version: 1, paused: false, missing_fields: missing, clarify_by: clarify_by,
    next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
    created_at: CAP_NOW.to_rfc3339, updated_at: CAP_NOW.to_rfc3339
  )
end

module Sebas
  describe "commitment capture (M5.3-WP1)" do
    it "话术一：远期日期提醒 → dormant（T01），关注时间换算 UTC" do
      r = cap_parse("明年三月提醒我准备搬家。")
      r.status.should eq(CAP_OK)
      d = cap_draft(r)
      d.state.should eq("dormant")
      d.outcome.should eq("准备搬家")
      d.source.should eq("明年三月提醒我准备搬家。")
      d.next_wake_at.should eq("2027-03-01T01:00:00Z") # 当地 2027-03-01 09:00 +08
      d.due_at.should be_nil
      d.ambiguous_local_time.should be_false
    end

    it "话术二：会前准备且事件时间未知 → needs_clarification（T02），带缺失字段与最晚澄清时间" do
      r = cap_parse("会议前两周帮我检查材料。")
      r.status.should eq(CAP_CLARIFY)
      d = cap_draft(r)
      d.state.should eq("needs_clarification")
      d.outcome.should eq("检查材料")
      d.missing_fields.should eq(["event_at"])
      d.clarify_by.should eq("2026-12-07T12:00:00Z") # 捕获 + 7 天
      d.next_wake_at.should be_nil
    end

    it "话术三：等回复转跟进 → waiting_condition（T03），三天轮询兜底" do
      r = cap_parse("等对方回复后提醒我；三天没回复再跟进。")
      r.status.should eq(CAP_OK)
      d = cap_draft(r)
      d.state.should eq("waiting_condition")
      d.outcome.should eq("跟进对方回复")
      d.next_wake_at.should eq("2026-12-03T12:00:00Z") # 捕获 + 3 天
      policy = JSON.parse(cap_draft(r).followup_policy.to_s)
      policy["kind"].should eq("wait")
      policy["condition"].should eq("对方已回复")
      policy["poll_days"].should eq(3)
    end

    it "话术四：周期检查至成功 → dormant + completion_condition + 周期 followup" do
      r = cap_parse("每周五检查订阅是否取消，成功就停止。")
      r.status.should eq(CAP_OK)
      d = cap_draft(r)
      d.state.should eq("dormant")
      d.outcome.should eq("订阅取消")
      d.completion_condition.should eq("订阅取消已达成")
      d.next_wake_at.should eq("2026-12-04T01:00:00Z") # 本周五 09:00 +08（周一捕获）
      policy = JSON.parse(cap_draft(r).followup_policy.to_s)
      policy["kind"].should eq("weekly")
      policy["weekday"].should eq(5)
    end

    it "四条话术经 Applier 落库为合法 Commitment，DB CHECK 与读回一致" do
      store = cap_tmp_store
      applier = CAP_APPLIER.new(store)
      rows = ["明年三月提醒我准备搬家。", "会议前两周帮我检查材料。",
              "等对方回复后提醒我；三天没回复再跟进。", "每周五检查订阅是否取消，成功就停止。"].map_with_index do |text, i|
        r = cap_parse(text)
        applier.capture(cap_draft(r), "cmt:#{i + 1}", CAP_NOW)
      end
      rows.map(&.state).should eq(["dormant", "needs_clarification",
                                   "waiting_condition", "dormant"])
      # 澄清态不静默丢：missing_fields/clarify_by 落列且读回一致（DB CHECK 同源）
      clarified = store.commitment("cmt:2")
      clarified.missing_fields.should eq("[\"event_at\"]")
      clarified.clarify_by.should eq("2026-12-07T12:00:00Z")
      clarified.outcome.should eq("检查材料")
      # 四行俱全：outcome/source/owner 必填列非空
      rows.each do |row|
        row.outcome.should_not be_empty
        row.source.should_not be_empty
        row.owner.should eq("user")
      end
    end

    it "outcome 解析不出即捕获失败（Rejected，不入库）" do
      r = cap_parse("今天天气不错。")
      r.status.should eq(CAP_REJECT)
      r.draft.should be_nil
      r.reason.should contain("outcome")
    end

    it "文法外话术有行动子句但无跟进依据 → 澄清 followup_basis（T02）" do
      r = cap_parse("帮我订机票。")
      r.status.should eq(CAP_CLARIFY)
      r.missing_fields.should eq(["followup_basis"])
      cap_draft(r).outcome.should eq("订机票")
      r.clarify_by.should_not be_nil
    end

    it "无法定时区 → 澄清 timezone，不给 UTC 兜底猜测" do
      r = cap_parse("明年三月提醒我准备搬家。", tz: nil)
      r.status.should eq(CAP_CLARIFY)
      r.missing_fields.should eq(["timezone"])
    end

    it "日期文法：明年X月X日 / X月X日年推断 / 下周W / 明天" do
      cap_draft(cap_parse("明年三月十五日提醒我体检。")).next_wake_at
        .should eq("2027-03-15T01:00:00Z")
      # 12月20日 相对 11月30日 未过 → 今年
      cap_draft(cap_parse("12月20日提醒我续费。")).next_wake_at
        .should eq("2026-12-20T01:00:00Z")
      # 3月5日 已过 → 明年
      cap_draft(cap_parse("3月5日提醒我年报。")).next_wake_at
        .should eq("2027-03-05T01:00:00Z")
      cap_draft(cap_parse("下周五提醒我还书。")).next_wake_at
        .should eq("2026-12-11T01:00:00Z") # 下周五（非本周 12-04）
      cap_draft(cap_parse("明天提醒我喝水。")).next_wake_at
        .should eq("2026-12-01T01:00:00Z")
    end

    it "会前准备带事件日期 → due_at + prepare_window + 兜底唤醒（事件 − N）" do
      r = cap_parse("12月20日的会议前两周帮我检查材料。")
      r.status.should eq(CAP_OK)
      d = cap_draft(r)
      d.state.should eq("dormant")
      d.due_at.should eq("2026-12-20T01:00:00Z")
      d.prepare_window.should eq("1209600") # 14 天，秒串（评估器同款文法）
      d.next_wake_at.should eq("2026-12-06T01:00:00Z")
    end

    it "立即可行动 → ready（T04）；等回复缺天数走缺省轮询间隔" do
      r = cap_parse("现在提醒我喝水。")
      cap_draft(r).state.should eq("ready")
      cap_draft(r).next_wake_at.should eq(CAP_NOW.to_rfc3339)
      r2 = cap_parse("等对方回复后提醒我。")
      cap_draft(r2).next_wake_at.should eq("2026-12-03T12:00:00Z")
    end

    it "T07 补全：关注时间在未来 → dormant，走 update 不新建" do
      store = cap_tmp_store
      applier = CAP_APPLIER.new(store)
      r = cap_parse("会议前两周帮我检查材料。")
      applier.capture(cap_draft(r), "cmt:u1", CAP_NOW)
      row = store.commitment("cmt:u1")
      updated = applier.complete_clarification(row,
        CAP_BASIS.new(attention_at: ::Time.utc(2026, 12, 15, 9), condition: nil,
          due_at: "2026-12-20T01:00:00Z", prepare_window: "1209600"), CAP_NOW + 1.days)
      updated.state.should eq("dormant")
      updated.next_wake_at.should eq("2026-12-15T09:00:00Z")
      updated.due_at.should eq("2026-12-20T01:00:00Z")
      updated.prepare_window.should eq("1209600")
      updated.missing_fields.should be_nil
      updated.clarify_by.should be_nil
      # 不新建：仍是一行
      store.commitments_by_owner("user").size.should eq(1)
    end

    it "T07 补全：条件给出 → waiting_condition 优先；关注时间已到 → ready" do
      store = cap_tmp_store
      applier = CAP_APPLIER.new(store)
      row = cap_commitment("cmt:u2", missing: ["followup_basis"].to_json,
        clarify_by: "2026-12-07T12:00:00Z")
      store.insert_commitment(row)
      updated = applier.complete_clarification(store.commitment("cmt:u2"),
        CAP_BASIS.new(attention_at: nil, condition: "会议日程已发出"), CAP_NOW + 1.days)
      updated.state.should eq("waiting_condition")
      # 另一张澄清卡，关注时间已到（≤ now）= 立即可行动 → ready（T04）
      row2 = cap_commitment("cmt:u2b", missing: ["followup_basis"].to_json,
        clarify_by: "2026-12-07T12:00:00Z")
      store.insert_commitment(row2)
      now_ready = applier.complete_clarification(store.commitment("cmt:u2b"),
        CAP_BASIS.new(attention_at: ::Time.utc(2026, 12, 1, 9), condition: nil), CAP_NOW + 1.days)
      now_ready.state.should eq("ready")
    end

    it "T07 拒绝：clarify_by 已过（T09 不豁免）/ 关注时间晚于硬截止 / 非澄清态" do
      store = cap_tmp_store
      applier = CAP_APPLIER.new(store)
      r = cap_parse("会议前两周帮我检查材料。")
      applier.capture(cap_draft(r), "cmt:u3", CAP_NOW)
      row = store.commitment("cmt:u3")
      # clarify_by = 捕获 + 7 天，补全晚于它 → 拒（走 T09）
      expect_raises(ArgumentError, "T09") do
        applier.complete_clarification(row,
          CAP_BASIS.new(attention_at: ::Time.utc(2026, 12, 20, 9), condition: nil), CAP_NOW + 8.days)
      end
      # 关注时间晚于硬截止 → 拒（兜底一致性）
      overdue_row = cap_commitment("cmt:u4", missing: ["followup_basis"].to_json,
        clarify_by: "2026-12-07T12:00:00Z", due_at: "2026-12-10T01:00:00Z")
      store.insert_commitment(overdue_row)
      expect_raises(ArgumentError, "晚于硬截止") do
        applier.complete_clarification(store.commitment("cmt:u4"),
          CAP_BASIS.new(attention_at: ::Time.utc(2026, 12, 11, 9), condition: nil), CAP_NOW)
      end
      # 非澄清态 → 拒
      ready_row = cap_commitment("cmt:u5", state: "ready")
      store.insert_commitment(ready_row)
      expect_raises(ArgumentError, "仅澄清态") do
        applier.complete_clarification(store.commitment("cmt:u5"),
          CAP_BASIS.new(attention_at: nil, condition: nil, immediate: true), CAP_NOW)
      end
      # 拒绝后原行未动
      store.commitment("cmt:u3").state.should eq("needs_clarification")
    end

    it "T07 重判不越转移矩阵（fail-closed）" do
      c = cap_commitment("cmt:u6", missing: ["followup_basis"].to_json,
        clarify_by: "2026-12-07T12:00:00Z")
      d = CAPTURE.clarify_target(c, CAP_BASIS.new(attention_at: ::Time.utc(2026, 12, 15, 9), condition: nil), CAP_NOW)
      d.ok.should be_true
      d.state.should eq("dormant")
      # clarify_by 缺失的澄清态行：无期限可拒，仍按依据重判（首版不猜期限）
      no_cb = cap_commitment("cmt:u7", missing: ["followup_basis"].to_json, clarify_by: nil)
      d2 = CAPTURE.clarify_target(no_cb, CAP_BASIS.new(attention_at: nil, condition: nil, immediate: true), CAP_NOW)
      d2.ok.should be_true
      d2.state.should eq("ready")
    end

    it "条件优先前先做硬截止校验（review ②）" do
      c = cap_commitment("cmt:t2", missing: ["followup_basis"].to_json,
        clarify_by: "2026-12-07T12:00:00Z", due_at: "2026-12-10T01:00:00Z")
      d = CAPTURE.clarify_target(c,
        CAP_BASIS.new(attention_at: ::Time.utc(2026, 12, 11, 9), condition: "报价已收到"), CAP_NOW)
      d.ok.should be_false
      d.reason.should contain("晚于硬截止")
    end

    it "日期短语在行动子句内时以标记前提醒日期为准（review ⑦）" do
      d = cap_draft(cap_parse("明天提醒我预约明年三月的体检。"))
      d.state.should eq("dormant")
      d.outcome.should eq("预约明年三月的体检")
      d.next_wake_at.should eq("2026-12-01T01:00:00Z") # 明天，而非行动子句里的明年三月
    end

    it "下周X 以下一自然周为基准：周中捕获落次周同几（review ⑧）" do
      tue = ::Time.utc(2026, 12, 1, 3, 0, 0) # 上海周二 11:00
      cap_draft(cap_parse("下周五提醒我还书。", CAP_TZ, tue)).next_wake_at
        .should eq("2026-12-11T01:00:00Z") # 次周五 12-11，而非 12-12
    end

    it "DST 变迁日按当地日历推进次日（review ⑨）" do
      ny = ::Time::Location.load("America/New_York")
      before = ::Time.utc(2025, 3, 9, 4, 30) # 当地 3月8日 23:30 EST，凌晨切 EDT
      cap_draft(cap_parse("明天提醒我喝水。", ny, before)).next_wake_at
        .should eq("2025-03-09T13:00:00Z") # 3月9日 09:00 EDT，而非 3月10日
    end

    it "非法日历日期转澄清而非抛错（review ⑩）" do
      r = cap_parse("明年二月三十日提醒我体检。")
      r.status.should eq(CAP_CLARIFY)
      r.draft.should_not be_nil
    end

    it "weekly 澄清携带已解析周期与停止条件（review ⑪）" do
      r = cap_parse("每周五检查订阅是否取消，成功就停止。", tz: nil)
      r.status.should eq(CAP_CLARIFY)
      d = cap_draft(r)
      JSON.parse(d.followup_policy.to_s)["kind"].should eq("weekly")
      d.completion_condition.should eq("订阅取消已达成")
    end

    it "立即行动子句提取：无子句 Rejected、标记后子句为 outcome（review ⑫）" do
      cap_parse("现在提醒我。").status.should eq(CAP_REJECT)
      r = cap_parse("现在开始整理账单。")
      cap_draft(r).state.should eq("ready")
      cap_draft(r).outcome.should eq("整理账单")
    end

    it "event_at 行补全须截止+准备窗+关注时间三件齐（review ①）" do
      store = cap_tmp_store
      applier = CAP_APPLIER.new(store)
      r = cap_parse("会议前两周帮我检查材料。")
      applier.capture(cap_draft(r), "cmt:ev1", CAP_NOW)
      row = store.commitment("cmt:ev1")
      expect_raises(ArgumentError, "event_at") do
        applier.complete_clarification(row,
          CAP_BASIS.new(attention_at: ::Time.utc(2026, 12, 15, 9), condition: nil), CAP_NOW + 1.days)
      end
      done = applier.complete_clarification(store.commitment("cmt:ev1"),
        CAP_BASIS.new(attention_at: ::Time.utc(2026, 12, 6, 1), condition: nil,
          due_at: "2026-12-20T01:00:00Z", prepare_window: "1209600"), CAP_NOW + 1.days)
      done.state.should eq("dormant")
      done.due_at.should eq("2026-12-20T01:00:00Z")
      done.prepare_window.should eq("1209600")
      done.next_wake_at.should eq("2026-12-06T01:00:00Z")
      done.missing_fields.should be_nil
    end

    it "暂缓行条件补全直达 waiting_condition：条件入 followup_policy、轮询兜底、completion 不动（review ③⑤⑥）" do
      store = cap_tmp_store
      applier = CAP_APPLIER.new(store)
      paused_row = cap_commitment("cmt:t3", state: "dormant",
        missing: ["followup_basis"].to_json, clarify_by: "2026-12-07T12:00:00Z")
      store.insert_commitment(paused_row)
      done = applier.complete_clarification(store.commitment("cmt:t3"),
        CAP_BASIS.new(attention_at: nil, condition: "会议日程已发出"), CAP_NOW + 1.days)
      done.state.should eq("waiting_condition") # 矩阵 dormant→waiting_condition 已补（T07/T08）
      JSON.parse(done.followup_policy.to_s)["condition"].should eq("会议日程已发出")
      done.next_wake_at.should eq("2026-12-04T12:00:00Z") # 仅条件：+3 天轮询兜底
      done.completion_condition.should be_nil             # 等待条件不是完成条件
    end
  end
end
