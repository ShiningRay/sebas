# web 缓存持有者（M7.6-WP4 #484；#714 起装配统一走 `Tools::Face#build`）。
#
# 本 module 只剩一个字段：`Web::Face`（search/fetch 缓存）跨 turn 复用，
# 只在 `web.cache` 配置变化时重建——同一个 URL / 查询不必每 turn 重打远端。
# 装配顺序与 allow 裁剪在 Face 里，这里不再有第二套口径。
require "../../tools/web/face"

module Sebas
  module Platform
    module CLI
      module GatewayWebFace
        @web_face : ::Sebas::Tools::Web::Face? = nil
      end
    end
  end
end
