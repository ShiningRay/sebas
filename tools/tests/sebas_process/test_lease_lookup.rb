# frozen_string_literal: true

# 租约评论认定测试（#390）：marker 与 ```json sebas-lease 围栏须同时在
# 场才算租约评论——inline 引用 marker 字样的 triage/人工评论不劫持 lookup；
# 带围栏但凭据缺失/畸形仍 fail-closed。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"
require_relative "../../agents/lib/sebas_agents/lease"

LEASE = SebasAgents::Lease

LEASE_CREDENTIAL = {
  lease_id: "l-1", issue: 1, branch: "feat/x", base_sha: "abc",
  coordinator_id: "c1", host: "h1", state: "active", claimed_at: "2026-12-01T00:00:00Z"
}

def lease_comment
  credential = JSON.pretty_generate(LEASE_CREDENTIAL)
  {id: 1, user: {"login" => "c1"},
   "body" => "#{SebasAgents::Lease::MARKER}\n```json sebas-lease\n#{credential}\n```"}
end

class LeaseLookupTest < Minitest::Test
  # #390 主回归：inline 引用 marker 字样的评论（triage 研判）不算租约评论，
  # 不劫持 lookup，也不触发 fail-closed。
  def test_inline_marker_reference_is_not_lease_comment
    triage = {id: 2, user: {"login" => "triager"},
      "body" => "租约回读显示已有 implementer 占卡（`<!-- sebas-lease -->`，branch `feat/388`），不重复分派。"}
    assert_nil SebasAgents::Lease.parse_comment(triage)
  end

  def test_real_lease_comment_still_parses
    parsed = SebasAgents::Lease.parse_comment(lease_comment)
    refute_nil parsed
    assert_equal "l-1", parsed[:credential]["lease_id"]
  end

  # fail-closed 保持：带围栏但凭据缺失/畸形仍上抛。
  def test_fenced_but_malformed_still_raises
    broken = {id: 3, user: {"login" => "c1"},
      "body" => "#{SebasAgents::Lease::MARKER}\n```json sebas-lease\n{}\n```"}
    assert_raises(SebasAgents::InvalidPlan) { SebasAgents::Lease.parse_comment(broken) }

    tampered = {id: 4, user: {"login" => "c1"},
      "body" => "#{SebasAgents::Lease::MARKER}\n```json sebas-lease\n{\"lease_id\": \"x\"}\n```"}
    assert_raises(SebasAgents::InvalidPlan) { SebasAgents::Lease.parse_comment(tampered) }
  end

  # 围栏被改写（```json → ```json）但凭据仍在 = 真实租约被篡改 → fail-closed
  def test_tampered_fence_with_credential_raises
    credential = JSON.pretty_generate(LEASE_CREDENTIAL)
    tampered = {id: 6, user: {"login" => "c1"},
      "body" => "#{SebasAgents::Lease::MARKER}\n```json\n#{credential}\n```"}
    assert_raises(SebasAgents::InvalidPlan) { SebasAgents::Lease.parse_comment(tampered) }
  end

  # marker 在而围栏缺失 = 非租约评论（inline 引用字样的 triage/人工评论），
  # marker 在而围栏缺失 = 非租约评论（inline 引用字样的 triage/人工评论），
  # 按新语义返回 nil 跳过，不劫持 lookup；fail-closed 只针对带围栏的畸形凭据。
  def test_marker_without_fence_is_skipped
    reference = {id: 5, user: {"login" => "c1"}, "body" => SebasAgents::Lease::MARKER.to_s}
    assert_nil SebasAgents::Lease.parse_comment(reference)
  end
end
