require "json"
require "base64"
require "./codes"
require "./version"
require "./ed25519"

module Sebas
  module Platform
    module Update
      # 信任公钥环（§5.4）：内嵌于客户端构建的常量表，key_id 精确命中才验签。
      # 生产公钥由 WP5 生成后注入本表；空环 = 一切验签拒绝（fail-closed，宁可
      # 拒绝更新也不接受未验清单）。spec 一律使用运行时生成的夹具密钥，禁用
      # 生产密钥测试。轮换流程（先加新钥发布，再切签名密钥，旧钥保留）见契约
      # §10 与 spec/10-security.md。
      class UpdateKeyring
        # key_id => base64(raw 32 字节公钥)。key_id 形如 `ed25519:<指纹>`。
        PRODUCTION = {} of String => String

        getter entries : Hash(String, String)

        def initialize(@entries)
        end

        def self.default : UpdateKeyring
          new(PRODUCTION)
        end

        def raw_public_key(key_id : String) : Bytes?
          encoded = @entries[key_id]?
          return unless encoded
          begin
            Base64.decode(encoded)
          rescue Base64::Error
            nil
          end
        end
      end

      # 更新清单（§5.4）：字段闭集。验签成功后才进入本类型解析；unknown keys /
      # missing fields 由预检给出精确拒绝码（E2：未知字段拒绝）。
      class Manifest
        include JSON::Serializable
        include JSON::Serializable::Strict

        SCHEMA_VERSION = 1
        PROTOCOL       = 1
        ALG            = "ed25519"

        TOP_KEYS    = ["schema_version", "protocol", "version", "channel", "key_id", "alg", "db", "assets"]
        DB_KEYS     = ["target_schema", "rollback_ok_to"]
        ASSET_KEYS  = ["platform", "name", "url", "size", "sha256"]
        VALUE_KEYS  = ["schema_version", "protocol", "version", "channel", "key_id", "alg"]
        REQUIRED_DB = ["target_schema", "rollback_ok_to"]

        getter schema_version : Int32
        getter protocol : Int32
        getter version : String
        getter channel : String
        getter key_id : String
        getter alg : String
        getter db : ManifestDB
        getter assets : Array(ManifestAsset)

        def initialize(@schema_version, @protocol, @version, @channel, @key_id, @alg, @db, @assets)
        end

        class ManifestDB
          include JSON::Serializable
          include JSON::Serializable::Strict

          getter target_schema : Int32
          getter rollback_ok_to : Array(Int32)

          def initialize(@target_schema, @rollback_ok_to)
          end
        end

        class ManifestAsset
          include JSON::Serializable
          include JSON::Serializable::Strict

          getter platform : String
          getter name : String
          getter url : String
          getter size : Int64
          getter sha256 : String

          def initialize(@platform, @name, @url, @size, @sha256)
          end
        end

        def parsed_version : SemVer
          SemVer.parse(@version)
        end

        def asset_for(platform : String) : ManifestAsset?
          @assets.find { |asset| asset.platform == platform }
        end

        # ---- 验签 → 解析（E2：验签先于解析与资产下载）----

        # raw 为清单原始字节文本，sig_base64 为 detached 签名（base64 单行，签
        # 对象是清单原始字节，不重新序列化）。
        # 两阶段：① 不可信预解析只提取 key_id/alg 用于选钥（不信任任何内容、
        # 不下载、不使用）；② 对原始字节验签成功后才做闭集结构解析。
        def self.verify_and_parse(raw : String, sig_base64 : String?,
                                  keyring : UpdateKeyring) : Manifest
          hash = parse_untrusted(raw)
          verify_signature(hash, raw, sig_base64, keyring)
          check_structure(hash)
          manifest = from_json_trusted(raw)
          validate_values(manifest)
          manifest
        end

        # 不可信预解析：只要一个 JSON 对象（内容全部不可信）。
        private def self.parse_untrusted(raw : String) : Hash(String, JSON::Any)
          doc = JSON.parse(raw)
          hash = doc.as_h?
          raise UpdateError.new(ManifestCode::TAMPERED, "manifest is not a JSON object") unless hash
          hash
        rescue JSON::ParseException
          raise UpdateError.new(ManifestCode::TAMPERED,
            "manifest bytes are not valid JSON; refusing")
        end

        # 选钥验签（E2）：签名缺失/编码坏/长度错 → unsigned/bad_signature；
        # key_id 不在环 → unknown_key_id；验签不过 → tampered。
        private def self.verify_signature(hash : Hash(String, JSON::Any), raw : String,
                                          sig_base64 : String?, keyring : UpdateKeyring) : Nil
          sig_text = sig_base64.is_a?(String) ? sig_base64.strip : nil
          raise UpdateError.new(ManifestCode::UNSIGNED, "manifest signature missing") if sig_text.nil? || sig_text.empty?
          signature = begin
            Base64.decode(sig_text)
          rescue Base64::Error
            raise UpdateError.new(ManifestCode::BAD_SIGNATURE, "manifest signature is not valid base64")
          end
          unless signature.size == Ed25519::SIG_BYTES
            raise UpdateError.new(ManifestCode::BAD_SIGNATURE,
              "manifest signature size #{signature.size} != #{Ed25519::SIG_BYTES}")
          end
          key_id = hash.dig?("key_id").try(&.as_s?)
          raise UpdateError.new(ManifestCode::MISSING_FIELD, "manifest key_id missing") unless key_id
          alg = hash.dig?("alg").try(&.as_s?)
          unless alg == ALG
            raise UpdateError.new(ManifestCode::BAD_SIGNATURE,
              "manifest alg #{alg.inspect} is not the supported #{ALG}")
          end
          public_key = keyring.raw_public_key(key_id)
          raise UpdateError.new(ManifestCode::UNKNOWN_KEY_ID, "manifest key_id not in trust keyring") unless public_key
          unless Ed25519.verify(public_key, raw.to_slice, signature)
            raise UpdateError.new(ManifestCode::TAMPERED, "manifest signature verification failed")
          end
        end

        # 闭集结构预检：给出 unknown_field / missing_field 精确码。
        private def self.check_structure(hash : Hash(String, JSON::Any)) : Nil
          check_closed_keys(hash, TOP_KEYS, TOP_KEYS)
          db = hash["db"]?
          check_closed_keys(db.as_h, DB_KEYS, REQUIRED_DB) if db && db.as_h?
          hash["assets"].try(&.as_a?).try &.each do |asset|
            check_closed_keys(asset.as_h, ASSET_KEYS, ASSET_KEYS) if asset.as_h?
          end
        end

        private def self.from_json_trusted(raw : String) : Manifest
          Manifest.from_json(raw)
        rescue ex : JSON::ParseException | JSON::SerializableError
          # 闭集预检已拦截 unknown/missing；到这里仍失败说明类型不符
          # （如 version 是数字）。按 unknown_field 拒绝。
          raise UpdateError.new(ManifestCode::UNKNOWN_FIELD,
            "manifest field types do not match the closed schema: #{ex.message}")
        end

        private def self.check_closed_keys(hash : Hash(String, JSON::Any), allowed : Array(String),
                                           required : Array(String)?) : Nil
          hash.each_key do |key|
            unless allowed.includes?(key)
              raise UpdateError.new(ManifestCode::UNKNOWN_FIELD, "manifest unknown key #{key.inspect}")
            end
          end
          return unless required
          required.each do |key|
            unless hash.has_key?(key)
              raise UpdateError.new(ManifestCode::MISSING_FIELD, "manifest missing key #{key.inspect}")
            end
          end
        end

        # 值闭集：schema_version/protocol/alg/channel 之外的取值一律拒绝。
        private def self.validate_values(manifest : Manifest) : Nil
          unless manifest.schema_version == SCHEMA_VERSION && manifest.protocol == PROTOCOL
            raise UpdateError.new(ManifestCode::UNKNOWN_PROTOCOL,
              "manifest schema_version/protocol #{manifest.schema_version}/#{manifest.protocol} not supported")
          end
          raise UpdateError.new(ManifestCode::UNKNOWN_PROTOCOL,
            "manifest alg #{manifest.alg.inspect} not supported") unless manifest.alg == ALG
          SemVer.parse(manifest.version)
          manifest.assets.each do |asset|
            raise UpdateError.new(ManifestCode::UNSUPPORTED_PLATFORM,
              "manifest asset platform #{asset.platform.inspect} is outside the platform matrix") unless Update.supported_platform?(asset.platform)
          end
        end
      end

      # 更新判定（§5.5，E3）：渠道、平台资产、降级 / no-op / prerelease / major。
      # 全部在不联网的前提下可判定；返回 apply 时附命中平台资产。
      struct UpdateDecision
        enum Action
          Apply
          NoOp
        end

        getter action : Action
        getter asset : Manifest::ManifestAsset?
        getter manifest : Manifest

        def initialize(@action, @manifest, @asset = nil)
        end

        def self.evaluate(manifest : Manifest, current_version : SemVer, platform : String,
                          channel : String, allow_major : Bool = false,
                          allow_prerelease : Bool = false) : UpdateDecision
          unless manifest.channel == channel
            raise UpdateError.new(ManifestCode::UNSUPPORTED_CHANNEL,
              "manifest channel #{manifest.channel.inspect} != requested #{channel.inspect}")
          end
          unless Update.supported_platform?(platform)
            raise UpdateError.new(ManifestCode::UNSUPPORTED_PLATFORM,
              "platform #{platform} is outside the platform matrix")
          end
          asset = manifest.asset_for(platform)
          unless asset
            raise UpdateError.new(ManifestCode::UNSUPPORTED_PLATFORM,
              "manifest has no asset for platform #{platform}")
          end
          target = manifest.parsed_version
          return UpdateDecision.new(Action::NoOp, manifest) if target.same_as?(current_version)
          if target.downgrade_of?(current_version)
            raise UpdateError.new(ManifestCode::DOWNGRADE_NOT_ALLOWED,
              "target #{target_version(manifest)} < current #{current_version}: downgrade not allowed")
          end
          if target.prerelease? && !allow_prerelease
            raise UpdateError.new(ManifestCode::PRERELEASE_NOT_ALLOWED,
              "target #{target_version(manifest)} is a prerelease; enable allow_prerelease to proceed")
          end
          if target.major_upgrade_of?(current_version) && !allow_major
            raise UpdateError.new(ManifestCode::MAJOR_NOT_CONFIRMED,
              "target #{target_version(manifest)} is a major upgrade; enable allow_major to proceed")
          end
          UpdateDecision.new(Action::Apply, manifest, asset)
        end

        private def self.target_version(manifest : Manifest) : String
          manifest.version
        end
      end
    end
  end
end
