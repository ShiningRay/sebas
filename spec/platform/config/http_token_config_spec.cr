require "spec"
require "../../../src/platform/config/loader"

module Sebas
  describe "gateway.http.token config" do
    it "parses literal token, nil default and ${SEBAS_HTTP_TOKEN} expansion" do
      omitted = Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main: { model: fake/chat }
        gateway:
          http: { port: 0 }
        YAML
      omitted.gateway.http.try(&.token).should be_nil

      literal = Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main: { model: fake/chat }
        gateway:
          http: { port: 0, token: literal-cfg-token }
        YAML
      literal.gateway.http.try(&.token).should eq("literal-cfg-token")

      lookup = ->(key : String) { key == "SEBAS_HTTP_TOKEN" ? "expanded-from-env" : nil }
      expanded = Platform::Config::Loader.from_content(<<-YAML, env_lookup: lookup)
        agents:
          main: { model: fake/chat }
        gateway:
          http: { port: 0, token: "${SEBAS_HTTP_TOKEN}" }
        YAML
      expanded.gateway.http.try(&.token).should eq("expanded-from-env")
    end

    it "rejects empty or whitespace-only token" do
      ["\"\"", "\"   \""].each do |bad|
        yaml = "agents:\n  main: { model: fake/chat }\ngateway:\n  http: { port: 0, token: #{bad} }\n"
        ex = expect_raises(Platform::Config::ValidationError) do
          Platform::Config::Loader.from_content(yaml)
        end
        ex.errors.join("\n").should contain("gateway.http.token must not be empty or whitespace")
      end
    end

    it "parses numeric token as string and rejects padded or control-char tokens" do
      numeric = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          http: { port: 0, token: 123456 }
        YAML
      numeric.gateway.http.try(&.token).should eq("123456")

      ["\" tok\"", "\"tok \"", "\"\\u0007tok\"", "\"\\ttok\""].each do |bad|
        yaml = "gateway:\n  http: { port: 0, token: #{bad} }\n"
        ex = expect_raises(Platform::Config::ValidationError) do
          Platform::Config::Loader.from_content(yaml)
        end
        ex.errors.join("\n").should contain("leading/trailing whitespace or control characters")
      end
    end

    it "fails closed on unresolved ${SEBAS_HTTP_TOKEN} in gateway.http.token" do
      ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML, env_lookup: ->(_key : String) { nil })
          agents:
            main: { model: fake/chat }
          gateway:
            http: { port: 0, token: "${SEBAS_HTTP_TOKEN}" }
          YAML
      end
      ex.message.to_s.should contain("SEBAS_HTTP_TOKEN")
    end
  end
end
