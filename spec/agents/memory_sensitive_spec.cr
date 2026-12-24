# spec-external-ok: 纯函数过滤断言，不访问任何外部服务
require "spec"
require "../../src/agents/memory/sensitive"

module Sebas
  describe "USER 敏感内容过滤函数（M11.3-WP1 #956，契约 §4.6 / E16）" do
    it "凭证形态：api_key= / token: / Bearer / 私钥块命中 credential" do
      [
        "api_key=sk-live-123456",
        "API_KEY = abcdef",
        "token: abcdef123456",
        "access_token: xyz",
        "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9",
      ].each do |line|
        result = ::Sebas::Agents::Memory::Sensitive.filter(line)
        result.removed.should eq(1)
        result.category_keys.should eq(["credential"])
        result.content.should eq("")
      end

      pem = <<-PEM
        # 标题
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEA
        -----END RSA PRIVATE KEY-----
        保留行
        PEM
      result = ::Sebas::Agents::Memory::Sensitive.filter(pem)
      result.removed.should eq(3)
      result.category_keys.should eq(["credential"])
      result.content.should eq("# 标题\n保留行")
      result.content.should_not contain("MIIEowIBAAKCAQEA")
    end

    it "证件与账号形态：身份证与银行卡命中 identity" do
      [
        "身份证 110101199001011234",
        "证件号 11010119900101123X",
        "银行卡 6222021234567890123",
        "卡号 6222 0212 3456 7890",
      ].each do |line|
        result = ::Sebas::Agents::Memory::Sensitive.filter(line)
        result.removed.should eq(1)
        result.category_keys.should eq(["identity"])
        result.content.should eq("")
      end
    end

    it "联系方式形态：手机号命中 contact" do
      [
        "手机 13800138000",
        "+86 13912345678",
        "电话 138-0013-8000",
      ].each do |line|
        result = ::Sebas::Agents::Memory::Sensitive.filter(line)
        result.removed.should eq(1)
        result.category_keys.should eq(["contact"])
        result.content.should eq("")
      end
    end

    it "混合正文：命中条目丢弃、安全条目保留，回执报类别与条数且不回显内容" do
      content = <<-MD
        # 用户偏好
        - 喜欢简洁的中文回复
        api_key=sk-secret-123
        - 身份证 110101199001011234
        - 手机号 13800138000
        - 偏好表格输出
        MD
      result = ::Sebas::Agents::Memory::Sensitive.filter(content)
      result.removed.should eq(3)
      result.category_keys.should eq(["credential", "identity", "contact"])
      result.content.should eq("# 用户偏好\n- 喜欢简洁的中文回复\n- 偏好表格输出")
      result.content.should_not contain("sk-secret-123")
      result.content.should_not contain("110101199001011234")
      result.content.should_not contain("13800138000")
      result.category_keys.join(" ").should_not contain("sk-secret-123")
    end

    it "安全正文原样返回，不误伤普通数字与文本" do
      content = "# 偏好\n- 回复不超过 3 条\n- 编号 12345\n- 时区 UTC+8\n"
      result = ::Sebas::Agents::Memory::Sensitive.filter(content)
      result.removed.should eq(0)
      result.clean?.should be_true
      result.categories.should be_empty
      result.content.should eq(content)
    end
  end
end
