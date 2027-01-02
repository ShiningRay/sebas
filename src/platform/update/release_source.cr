require "json"
require "./codes"
require "./fetcher"

module Sebas
  module Platform
    module Update
      # 发布源（self-update.md §6）：默认 GitHub Release 最新非 prerelease 的
      # `sebas-update-manifest.json` 与 detached `.sig`；测试可注入静态 URL。
      # 只负责「给出清单与签名的 HTTPS URL」——取回由 Fetcher 负责，验签由
      # Manifest 负责；本模块不解析任何清单内容。
      module ReleaseSource
        extend self

        MANIFEST_NAME = "sebas-update-manifest.json"
        SIG_SUFFIX    = ".sig"
        API_LIMIT     = 64 * 1024

        record Location, manifest_url : String, sig_url : String

        # 默认源：GitHub REST `releases/latest` 本身就排除 prerelease 与 draft。
        def github_latest(owner : String, repo : String, fetcher : Fetcher) : Location
          api = "https://api.github.com/repos/#{owner}/#{repo}/releases/latest"
          body = fetcher.get(api, API_LIMIT).body
          tag = begin
            JSON.parse(String.new(body))["tag_name"]?.try(&.as_s?)
          rescue JSON::ParseException
            nil
          end
          if tag.nil? || tag.strip.empty?
            raise UpdateError.new(StageCode::HTTP_STATUS, "GitHub latest release has no tag_name")
          end
          static("https://github.com/#{owner}/#{repo}/releases/download/#{tag}")
        end

        # 注入源：`<base>/sebas-update-manifest.json` 与 `<base>/sebas-update-manifest.json.sig`。
        def static(base_url : String) : Location
          base = base_url.rstrip('/')
          Location.new("#{base}/#{MANIFEST_NAME}", "#{base}/#{MANIFEST_NAME}#{SIG_SUFFIX}")
        end
      end
    end
  end
end
