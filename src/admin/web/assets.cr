# 静态资产（M9.1-WP2 #678）：编译期嵌入，release 包不新增运行时目录依赖，三平台一致。
# 零构建前端：原生 ES 模块 + fetch，不引 Node 构建链（提案 §5.1 的 Q1/Q2 裁决）。
module Sebas
  module Admin
    module Web
      module Assets
        record Entry, content_type : String, body : String

        # 路径 → 内容。只登记这三个入口，不存在运行时读盘，也不接受任意路径。
        FILES = {
          "/"               => Entry.new("text/html; charset=utf-8", {{ read_file("#{__DIR__}/static/index.html") }}),
          "/index.html"     => Entry.new("text/html; charset=utf-8", {{ read_file("#{__DIR__}/static/index.html") }}),
          "/assets/app.js"  => Entry.new("text/javascript; charset=utf-8", {{ read_file("#{__DIR__}/static/app.js") }}),
          "/assets/app.css" => Entry.new("text/css; charset=utf-8", {{ read_file("#{__DIR__}/static/app.css") }}),
        }

        def self.lookup(path : String) : Entry?
          FILES[path]?
        end

        # 资产体积实测值（release 记录用，见提案 §5.1 补记）。
        def self.total_bytes : Int32
          FILES.reject { |path, _| path == "/index.html" }.sum { |_, entry| entry.body.bytesize }
        end

        def self.sizes : Hash(String, Int32)
          FILES.to_h { |path, entry| {path, entry.body.bytesize} }
        end
      end
    end
  end
end
