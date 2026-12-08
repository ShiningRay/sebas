# web 工具面装配（M7.6-WP4 #484）：per-turn 注册、缓存跨 turn 复用、白名单裁剪。
#
# 从 GatewayDispatch 拆出来只为体量纪律（dispatch 已逼近 400 行）；本 module
# 由 Gateway include，方法直接访问宿主的 @config。
require "../../tools/web/face"
require "../../tools/web/web_fetch_tool"

module Sebas
  module Platform
    module CLI
      module GatewayWebFace
        # 缓存实例跨 turn 复用（只在 `web.cache` 配置变化时重建），否则同一个
        # URL / 查询每 turn 都会重新打远端——见 `Tools::Web::Face`。
        @web_face : ::Sebas::Tools::Web::Face? = nil

        # 把 web 工具注册进本 turn 的工具面并按白名单裁剪。
        #
        # 读的是 `@config.web` 当前快照：`apply_config` 换掉 `@config` 之后，
        # 下一个 turn 调到这里就用新配置——这就是「热更新无需重启」的实现方式，
        # 不额外维护一份配置副本。
        private def register_web_face(registry : ::Sebas::Tools::Registry, allow : Array(String)) : Nil
          config = @config.web
          face = @web_face
          if face.nil?
            face = ::Sebas::Tools::Web::Face.new(config)
            @web_face = face
          end
          search_cache, fetch_cache = face.refresh(config)
          # 顺序在 apply_face 内部固定：先注册、再 restrict_to（见其注释）。
          ::Sebas::Tools::Web.apply_face(registry, config, search_cache, fetch_cache, allow)
        end
      end
    end
  end
end
