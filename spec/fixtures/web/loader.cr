# web 工具面 fixture 装载（M7.6-WP2 #482）。
#
# 放在独立文件里由各 spec `require`：`spec/**/*_spec.cr` 会被整体编译，
# 两个 spec 各自定义同名常量会撞 `already initialized constant`。
# 落在 `spec/fixtures/web/`（而非 `spec/**` 根）是为了让 Lint/SpecFilename
# 的 `spec/fixtures/**` 豁免生效，同时不越出本卡 scope。
WEB_FIXTURE_DIR = ::Path[__DIR__].expand

def web_fixture(name : String) : String
  path = WEB_FIXTURE_DIR / name
  raise "缺少 web fixture：#{path}" unless ::File.exists?(path)

  ::File.read(path, encoding: "UTF-8")
end
