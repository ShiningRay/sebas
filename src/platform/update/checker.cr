require "./codes"
require "./fetcher"
require "./release_source"
require "./manifest"
require "./version"
require "./state_store"

module Sebas
  module Platform
    module Update
      # 只读更新检查（self-update.md §9，M13-WP4 #1144）：拉取签名清单并验签（先于解析，
      # 复用 WP1 `Manifest.verify_and_parse`），与当前版本比较；不下载资产、不写
      # current/pending/versions（不落盘）。
      class Checker
        MANIFEST_LIMIT = 64 * 1024

        record Outcome, current_version : String, latest_version : String,
          channel : String, available : Bool

        def initialize(@fetcher : Fetcher = Fetcher.new,
                       @source : Proc(Fetcher, ReleaseSource::Location) = ->(f : Fetcher) { ReleaseSource.github_latest("ShiningRay", "sebas", f) },
                       @keyring : UpdateKeyring = UpdateKeyring.default)
        end

        def check(current_version : String, channel : String = "stable") : Outcome
          location = @source.call(@fetcher)
          raw = @fetcher.get(location.manifest_url, MANIFEST_LIMIT).body
          sig = @fetcher.get(location.sig_url, MANIFEST_LIMIT).body
          manifest = Manifest.verify_and_parse(String.new(raw), String.new(sig).strip, @keyring)
          latest = SemVer.parse(manifest.version)
          current = SemVer.parse(current_version)
          Outcome.new(current_version, manifest.version, manifest.channel,
            latest.cmp(current) > 0)
        end
      end
    end
  end
end
