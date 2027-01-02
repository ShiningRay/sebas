#!/usr/bin/env ruby
# frozen_string_literal: true

# Release 更新清单生成器（M13-WP5 #1145，契约 self-update.md §10）：
# 从 tag / src/version.cr / dist 资产与构建产物 schema 读取生成
# sebas-update-manifest.json 闭集（字段与 WP1 Manifest 对齐）。不签名：
# 签名由 release.yml 用 CI secret 私钥经 openssl pkeyutl 完成；本脚本不接触私钥。
require "json"
require "digest"
require "optparse"

ASSET_PLATFORMS = {
  "sebas-linux-x86_64.tar.gz" => "linux_x86_64",
  "sebas-windows-x86_64.zip" => "windows_x86_64",
}.freeze

def fail!(message)
  warn "release_manifest: #{message}"
  exit 1
end

opts = {
  tag: nil,
  version_file: "src/version.cr",
  assets_dir: "dist",
  repo: ENV["GITHUB_REPOSITORY"],
  key_id: "ed25519:release",
  target_schema: nil,
  rollback_ok_to: "",
  trust_ring_file: nil,
  out: nil,
}
OptionParser.new do |o|
  o.on("--tag TAG") { |v| opts[:tag] = v }
  o.on("--version-file PATH") { |v| opts[:version_file] = v }
  o.on("--assets-dir DIR") { |v| opts[:assets_dir] = v }
  o.on("--repo OWNER/NAME") { |v| opts[:repo] = v }
  o.on("--key-id ID") { |v| opts[:key_id] = v }
  o.on("--target-schema N", Integer) { |v| opts[:target_schema] = v }
  o.on("--rollback-ok-to LIST") { |v| opts[:rollback_ok_to] = v }
  o.on("--trust-ring-file PATH") { |v| opts[:trust_ring_file] = v }
  o.on("--out PATH") { |v| opts[:out] = v }
end.parse!(ARGV)

fail!("--tag is required") if opts[:tag].nil? || opts[:tag].strip.empty?
tag = opts[:tag].strip
version = tag.sub(/\Av/, "")
fail!("tag #{tag.inspect} is not vX.Y.Z[-prerelease]") unless version =~ /\A\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\z/
src_version = File.read(opts[:version_file])[/VERSION\s*=\s*"([^"]+)"/, 1]
fail!("cannot read VERSION from #{opts[:version_file]}") if src_version.nil?
fail!("version mismatch: tag #{version} != #{opts[:version_file]} #{src_version}") unless version == src_version
fail!("--target-schema is required (read from built artifact)") if opts[:target_schema].nil?
fail!("--repo OWNER/NAME is required") if opts[:repo].nil? || opts[:repo].empty?
fail!("--out PATH is required") if opts[:out].nil?

# 客户端信任环预检（fail-closed）：清单 key_id 必须已内嵌在 UpdateKeyring::PRODUCTION，
# 否则签出的清单不会被任何已发布客户端接受（unknown_key_id），拒绝继续。
if (ring_file = opts[:trust_ring_file])
  source = File.read(ring_file)
  block = source[/PRODUCTION\s*=\s*\{(.*?)\}/m, 1]
  fail!("cannot locate UpdateKeyring::PRODUCTION in #{ring_file}") if block.nil?
  entry = block[/["']#{Regexp.escape(opts[:key_id])}["']\s*=>\s*["']([^"']+)["']/, 1]
  if entry.nil? || entry.strip.empty?
    fail!("key_id #{opts[:key_id].inspect} is not embedded in UpdateKeyring::PRODUCTION (#{ring_file}); embed the public key before signing")
  end
end

channel = version.include?("-") ? "prerelease" : "stable"
rollback = opts[:rollback_ok_to].split(/[,\s]+/).reject(&:empty?).map do |entry|
  fail!("rollback_ok_to entry #{entry.inspect} is not an integer") unless entry =~ /\A\d+\z/
  entry.to_i
end

assets = []
Dir.children(opts[:assets_dir]).sort.each do |name|
  platform = ASSET_PLATFORMS[name]
  next if platform.nil?
  path = File.join(opts[:assets_dir], name)
  assets << {
    "platform" => platform,
    "name" => name,
    "url" => "https://github.com/#{opts[:repo]}/releases/download/#{tag}/#{name}",
    "size" => File.size(path),
    "sha256" => Digest::SHA256.file(path).hexdigest,
  }
end
fail!("no recognized release assets in #{opts[:assets_dir]}") if assets.empty?

manifest = {
  "schema_version" => 1,
  "protocol" => 1,
  "version" => version,
  "channel" => channel,
  "key_id" => opts[:key_id],
  "alg" => "ed25519",
  "db" => { "target_schema" => opts[:target_schema], "rollback_ok_to" => rollback },
  "assets" => assets,
}
File.write(opts[:out], JSON.pretty_generate(manifest) + "\n")
puts "wrote #{opts[:out]} (version=#{version} channel=#{channel} assets=#{assets.size} target_schema=#{opts[:target_schema]})"
