require "spec"
require "../../src/tools/registry"

# 结构化工具错误契约（M10-WP1 #829，unattended-recovery.md §4）：
# ToolResult 增稳定 code、category 闭集与可选 retry_after；兼容工厂不变，
# 未分类错误不具自动恢复资格。
module Sebas
  describe "Tools::ToolResult 结构化错误契约（M10-WP1）" do
    describe "ErrorCategory 闭集" do
      it "四类成员的机器可读名（json_name）为小写 snake_case" do
        Tools::ErrorCategory::Transient.json_name.should eq("transient")
        Tools::ErrorCategory::Permanent.json_name.should eq("permanent")
        Tools::ErrorCategory::NeedsUser.json_name.should eq("needs_user")
        Tools::ErrorCategory::OutcomeUnknown.json_name.should eq("outcome_unknown")
      end

      it "from_json_name 正向解析与闭集边界（未知名返回 nil，不猜分类）" do
        Tools::ErrorCategory.from_json_name("transient").should eq(Tools::ErrorCategory::Transient)
        Tools::ErrorCategory.from_json_name("needs_user").should eq(Tools::ErrorCategory::NeedsUser)
        Tools::ErrorCategory.from_json_name("outcome_unknown").should eq(Tools::ErrorCategory::OutcomeUnknown)
        Tools::ErrorCategory.from_json_name("unknown_kind").should be_nil
        Tools::ErrorCategory.from_json_name("Transient").should be_nil # 大小写敏感，闭集外
      end
    end

    describe "结构化工厂 fail" do
      it "四类 category 正向：code/category 必带，error 文本保留，ok=false，output 空" do
        cases = {
          Tools::ErrorCategory::Transient      => "transient",
          Tools::ErrorCategory::Permanent      => "permanent",
          Tools::ErrorCategory::NeedsUser      => "needs_user",
          Tools::ErrorCategory::OutcomeUnknown => "outcome_unknown",
        }
        cases.each do |category, name|
          result = Tools::ToolResult.fail("boom #{name}", "code_#{name}", category)
          result.ok?.should be_false
          result.output.should be_empty
          result.error.should eq("boom #{name}")
          result.code.should eq("code_#{name}")
          result.category.should eq(category)
          result.category.try(&.json_name).should eq(name)
        end
      end

      it "retry_after 仅 transient 存储；其余 category 归一为 nil（边界）" do
        transient = Tools::ToolResult.fail("限流", "rate_limited", Tools::ErrorCategory::Transient, retry_after: 30)
        transient.retry_after.should eq(30)

        permanent = Tools::ToolResult.fail("拒绝", "denied", Tools::ErrorCategory::Permanent, retry_after: 30)
        permanent.retry_after.should be_nil

        needs_user = Tools::ToolResult.fail("缺信息", "missing_info", Tools::ErrorCategory::NeedsUser, retry_after: 30)
        needs_user.retry_after.should be_nil

        unknown = Tools::ToolResult.fail("结果未知", "unknown", Tools::ErrorCategory::OutcomeUnknown, retry_after: 30)
        unknown.retry_after.should be_nil
      end

      it "category 允许 nil：有稳定码但恢复面不可判定，同样无自动恢复资格" do
        result = Tools::ToolResult.fail("判定不了", "tool_crashed", nil)
        result.code.should eq("tool_crashed")
        result.category.should be_nil
        result.retry_after.should be_nil
      end

      it "retry_after 缺省 nil（transient 正向缺省）" do
        result = Tools::ToolResult.fail("临时不可用", "provider_unavailable", Tools::ErrorCategory::Transient)
        result.retry_after.should be_nil
      end
    end

    describe "兼容工厂" do
      it "error 工厂保持未分类：code/category/retry_after 均 nil（无自动恢复资格）" do
        result = Tools::ToolResult.error("旧式错误")
        result.ok?.should be_false
        result.error.should eq("旧式错误")
        result.code.should be_nil
        result.category.should be_nil
        result.retry_after.should be_nil
      end

      it "success 工厂结构化面保持 nil，四参位置构造不受影响" do
        result = Tools::ToolResult.success("ok output", digest: "d1")
        result.ok?.should be_true
        result.code.should be_nil
        result.category.should be_nil
        result.retry_after.should be_nil
        positional = Tools::ToolResult.new(false, "", "legacy construct")
        positional.error.should eq("legacy construct")
        positional.code.should be_nil
      end
    end

    describe "interrupted 映射 outcome_unknown（§4）" do
      it "code=interrupted + category=outcome_unknown，error 保留人类可读前缀" do
        result = Tools::ToolResult.interrupted("previous send in unknown state")
        result.ok?.should be_false
        result.code.should eq("interrupted")
        result.category.should eq(Tools::ErrorCategory::OutcomeUnknown)
        result.retry_after.should be_nil
        # 兼容：人类可读 error 仍带 "interrupted: " 前缀
        result.error.to_s.should start_with("interrupted: ")
        result.error.to_s.should contain("previous send in unknown state")
      end

      it "消费者不再解析字符串前缀：category 机器面即判定入口" do
        result = Tools::ToolResult.interrupted("anything")
        # 消费方按 category.json_name 判定，不读 error 文本
        result.category.try(&.json_name).should eq("outcome_unknown")
        # outcome_unknown 无自动重试资格（只可 reconcile 或等待用户）
        Tools::ErrorCategory::OutcomeUnknown.json_name.should_not eq("transient")
      end
    end
  end
end
