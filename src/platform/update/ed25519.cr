require "openssl"
# EVP_PKEY_free 复用 openssl_ext 的既有绑定（LibCrypto 已被该 shard 以 EvpPKey*
# 签名打开；再声明 Void* 版本会同符号冲突）。显式 require 保证单文件 spec 构建与
# 全量构建一致；openssl_ext 经 crystal_llm 已在依赖闭包内，版本由 shard.lock 统一解析。
require "openssl_ext"
require "./codes"

module Sebas
  module Platform
    module Update
      # Ed25519 签名原语（WP1 可行性验证已落 spec：self-update.md §5.4 首选
      # Ed25519/OpenSSL EVP；本机 openssl@4 与 CI OpenSSL 3.x 实测通过，API
      # 自 OpenSSL 1.1.1 起稳定）。Crystal stdlib 与 openssl_ext 的 LibCrypto
      # 绑定只有 EVP_MD_CTX / EVP_PKEY_free（无 raw key 进出与 one-shot
      # DigestSign/Verify），这里补最小 extern；EVP_PKEY_free 复用已绑定的
      # LibCrypto.evp_pkey_free，避免同符号双签名冲突。md=NULL 是 Ed25519 的
      # 协议规定用法，不是自实现密码学。私钥只在 WP5 CI secret，spec 只用
      # 夹具密钥。
      module Ed25519
        extend self

        NID_ED25519 = 1087
        KEY_BYTES   =   32
        SIG_BYTES   =   64

        lib LibEd25519EVP
          alias EvpPKey = Void*
          alias EvpPKeyCtx = Void*
          fun new_raw_private = EVP_PKEY_new_raw_private_key(type : Int32, e : Void*, key : UInt8*, keylen : LibC::SizeT) : EvpPKey
          fun new_raw_public = EVP_PKEY_new_raw_public_key(type : Int32, e : Void*, key : UInt8*, keylen : LibC::SizeT) : EvpPKey
          fun get_raw_public = EVP_PKEY_get_raw_public_key(pkey : EvpPKey, buf : UInt8*, len : LibC::SizeT*) : Int32
          fun sign_init = EVP_DigestSignInit(ctx : Void*, pctx : EvpPKeyCtx*, md : Void*, e : Void*, pkey : EvpPKey) : Int32
          fun sign = EVP_DigestSign(ctx : Void*, sig : UInt8*, siglen : LibC::SizeT*, tbs : UInt8*, tbslen : LibC::SizeT) : Int32
          fun verify_init = EVP_DigestVerifyInit(ctx : Void*, pctx : EvpPKeyCtx*, md : Void*, e : Void*, pkey : EvpPKey) : Int32
          fun verify = EVP_DigestVerify(ctx : Void*, sig : UInt8*, siglen : LibC::SizeT, tbs : UInt8*, tbslen : LibC::SizeT) : Int32
        end

        class KeyError < UpdateError
          def initialize(operation : String)
            super(RejectionCode::UNSUPPORTED_INSTALL, "ed25519 #{operation} failed: OpenSSL returned NULL key")
          end
        end

        private def free_pkey(pkey : LibEd25519EVP::EvpPKey) : Nil
          LibCrypto.evp_pkey_free(pkey.as(Pointer(LibCrypto::EvpPKey)))
        end

        # 任意 32 字节种子都是合法 Ed25519 私钥；返回派生的 32 字节 raw 公钥。
        # 仅测试/夹具与 WP5 工具链使用；生产私钥不经过本函数。
        def keypair(seed : Bytes) : {Bytes, Bytes}
          raise KeyError.new("keypair(seed size #{seed.size})") unless seed.size == KEY_BYTES
          pkey = LibEd25519EVP.new_raw_private(NID_ED25519, nil, seed, seed.size)
          raise KeyError.new("keypair") if pkey.null?
          pub = Bytes.new(KEY_BYTES)
          len = LibC::SizeT.new(KEY_BYTES)
          rc = LibEd25519EVP.get_raw_public(pkey, pub, pointerof(len))
          free_pkey(pkey)
          raise KeyError.new("get_raw_public rc=#{rc}") unless rc == 1 && len == KEY_BYTES
          {seed, pub}
        end

        # one-shot 签名：返回 64 字节签名（RFC 8032 / OpenSSL EVP 纯 Ed25519）。
        def sign(private_key : Bytes, data : Bytes) : Bytes
          raise KeyError.new("sign(key size #{private_key.size})") unless private_key.size == KEY_BYTES
          pkey = LibEd25519EVP.new_raw_private(NID_ED25519, nil, private_key, private_key.size)
          raise KeyError.new("sign") if pkey.null?
          ctx = LibCrypto.evp_md_ctx_new
          rc = LibEd25519EVP.sign_init(ctx.as(Void*), nil, Pointer(Void).null, nil, pkey)
          unless rc == 1
            LibCrypto.evp_md_ctx_free(ctx)
            free_pkey(pkey)
            raise KeyError.new("sign_init rc=#{rc}")
          end
          siglen = LibC::SizeT.new(0)
          rc = LibEd25519EVP.sign(ctx.as(Void*), nil, pointerof(siglen), data, data.size)
          unless rc == 1 && siglen == SIG_BYTES
            LibCrypto.evp_md_ctx_free(ctx)
            free_pkey(pkey)
            raise KeyError.new("sign size rc=#{rc} len=#{siglen}")
          end
          out_sig = Bytes.new(siglen)
          rc = LibEd25519EVP.sign(ctx.as(Void*), out_sig, pointerof(siglen), data, data.size)
          LibCrypto.evp_md_ctx_free(ctx)
          free_pkey(pkey)
          raise KeyError.new("sign rc=#{rc}") unless rc == 1
          out_sig
        end

        # one-shot 验签：true = 有效；false = 无效签名或消息被篡改；失败上抛。
        def verify(public_key : Bytes, data : Bytes, signature : Bytes) : Bool
          unless public_key.size == KEY_BYTES && signature.size == SIG_BYTES
            return false
          end
          pkey = LibEd25519EVP.new_raw_public(NID_ED25519, nil, public_key, public_key.size)
          raise KeyError.new("verify") if pkey.null?
          ctx = LibCrypto.evp_md_ctx_new
          rc = LibEd25519EVP.verify_init(ctx.as(Void*), nil, Pointer(Void).null, nil, pkey)
          unless rc == 1
            LibCrypto.evp_md_ctx_free(ctx)
            free_pkey(pkey)
            raise KeyError.new("verify_init rc=#{rc}")
          end
          rc = LibEd25519EVP.verify(ctx.as(Void*), signature, signature.size, data, data.size)
          LibCrypto.evp_md_ctx_free(ctx)
          free_pkey(pkey)
          case rc
          when 1 then true
          when 0 then false
          else        raise KeyError.new("verify rc=#{rc}")
          end
        end
      end
    end
  end
end
