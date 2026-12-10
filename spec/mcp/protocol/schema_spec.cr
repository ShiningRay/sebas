require "spec"
require "json"
require "../../../src/mcp/protocol/schema"

private def schema_any(json : String) : JSON::Any
  JSON.parse(json)
end

private def schema_error(schema : String, instance : String) : Sebas::Mcp::Protocol::Error
  Sebas::Mcp::Protocol::Schema.validate(schema_any(schema), schema_any(instance))
  raise "应当失败"
rescue ex : Sebas::Mcp::Protocol::Error
  ex
end

describe "MCP 受限 JSON Schema（M8.3-WP2）" do
  schema = %({"type":"object","properties":{"text":{"type":"string","minLength":1,"maxLength":10}},) +
           %("required":["text"],"additionalProperties":false})

  it "接受符合子集的实例" do
    Sebas::Mcp::Protocol::Schema.validate(schema_any(schema), schema_any(%({"text":"hi"})))
  end

  it "拒绝缺必填、类型不符与未声明字段" do
    schema_error(schema, %({})).message.to_s.should contain("必填")
    schema_error(schema, %({"text":1})).message.to_s.should contain("类型")
    schema_error(schema, %({"text":"hi","extra":1})).message.to_s.should contain("未声明字段")
  end

  it "enum / minimum / maximum / pattern / items" do
    enum_schema = %({"type":"string","enum":["a","b"]})
    Sebas::Mcp::Protocol::Schema.validate(schema_any(enum_schema), schema_any(%("a")))
    schema_error(enum_schema, %("c")).message.to_s.should contain("enum")

    number = %({"type":"number","minimum":1,"maximum":3})
    Sebas::Mcp::Protocol::Schema.validate(schema_any(number), schema_any("2"))
    Sebas::Mcp::Protocol::Schema.validate(schema_any(number), schema_any("1"))
    schema_error(number, %(4)).message.to_s.should contain("maximum")

    pattern_schema = %({"type":"string","pattern":"^[a-z]+$"})
    schema_error(pattern_schema, %("ABC")).message.to_s.should contain("pattern")

    items_schema = %({"type":"array","items":{"type":"integer"}})
    Sebas::Mcp::Protocol::Schema.validate(schema_any(items_schema), schema_any("[1,2]"))
    schema_error(items_schema, %([1,"x"])).message.to_s.should contain("类型")
  end

  it "未知关键字 fail-closed，不静默忽略" do
    %w[$ref oneOf allOf not if].each do |keyword|
      error = expect_raises(Sebas::Mcp::Protocol::Error) do
        Sebas::Mcp::Protocol::Schema.check_schema(
          schema_any(%({"type":"object","#{keyword}":{}})))
      end
      error.message.to_s.should contain("不支持")
    end
  end

  it "schema 自身的未知类型被拒绝" do
    error = expect_raises(Sebas::Mcp::Protocol::Error) do
      Sebas::Mcp::Protocol::Schema.check_schema(schema_any(%({"type":"text"})))
    end
    error.message.to_s.should contain("未知类型")
  end
end
