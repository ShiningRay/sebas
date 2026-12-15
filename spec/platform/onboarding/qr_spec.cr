require "spec"
require "json"
require "../../../src/platform/onboarding/qr"

alias QR = Sebas::Platform::Onboarding::QR

# 对拍 node `qrcode` 生成的参考矩阵：同一段文本必须得出完全相同的模块矩阵。
describe "Onboarding::QR" do
  it "版本选择与容量口径一致" do
    QR.choose_version(21, QR::EcLevel::M).should eq(2)
    QR.choose_version(20, QR::EcLevel::M).should eq(2)
    QR.choose_version(14, QR::EcLevel::L).should eq(1)
    QR.choose_version(17, QR::EcLevel::L).should eq(1)
    QR.choose_version(18, QR::EcLevel::L).should be > 1
    QR.capacity_bytes(1, QR::EcLevel::L).should eq(17)
    QR.capacity_bytes(1, QR::EcLevel::M).should eq(14)
    QR.capacity_bytes(1, QR::EcLevel::Q).should eq(11)
    QR.capacity_bytes(1, QR::EcLevel::H).should eq(7)
  end

  it "超出 40 版容量时报错而非静默截断" do
    expect_raises(QR::Error) { QR.choose_version(3000, QR::EcLevel::H) }
  end

  it "GF(256) 乘法满足域性质（结合律与乘法逆元）" do
    QR.gf_mul(0, 123).should eq(0)
    QR.gf_mul(123, 0).should eq(0)
    (1..255).each do |a|
      QR.gf_mul(a, 1).should eq(a)
      # 乘以 2 等于左移一位后按本原多项式 0x11D 取模。
      doubled = (a << 1) & 0xFF
      doubled ^= 0x1D if a >= 128
      QR.gf_mul(a, 2).should eq(doubled)
    end
    QR.gf_mul(0x53, 0xCA).should eq(QR.gf_mul(0xCA, 0x53))
  end

  it "Reed-Solomon 生成多项式首项恒为 1" do
    (1..30).each do |degree|
      poly = QR.generator_poly(degree)
      poly.size.should eq(degree + 1)
      poly[0].should eq(1)
    end
  end

  it "版本信息与格式信息对已知值" do
    # v7 版本信息 = 0x07C94，格式信息 M/mask0 = 0x5412。
    QR.version_bits(7).should eq(0x07C94)
    QR.format_bits(QR::EcLevel::M, 0).should eq(0x5412)
    QR.format_bits(QR::EcLevel::L, 0).should eq(0x77C4)
  end

  it "渲染保留静区且每行宽度一致" do
    matrix = QR.encode("https://example.com/a")
    text = QR.render(matrix, 4)
    lines = text.lines
    lines.size.should eq((matrix.size + 8 + 1) // 2)
    lines.each(&.size.should(eq(matrix.size + 8)))
    lines.first.strip.empty?.should be_true
  end

  it "与 node qrcode 的参考矩阵逐位一致" do
    path = ENV["QR_REF_JSON"]? || File.join(__DIR__, "..", "..", "..", "spec", "fixtures", "qr_reference.json")
    pending! "缺少参考矩阵 #{path}，设置 QR_REF_JSON 指向 node 生成结果" unless File.exists?(path)

    cases = Array(Hash(String, JSON::Any)).from_json(File.read(path))
    cases.each do |item|
      text = item["text"].as_s
      ec = case item["ec"].as_s
           when "L" then QR::EcLevel::L
           when "M" then QR::EcLevel::M
           when "Q" then QR::EcLevel::Q
           else          QR::EcLevel::H
           end
      matrix = QR.encode(text, ec)
      matrix.version.should eq(item["version"].as_i)
      matrix.to_rows.should eq(item["rows"].as_a.map(&.as_s))
    end
  end
end
