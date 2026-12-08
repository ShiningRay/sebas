require "./config"
require "./search_cache"

module Sebas
  module Tools
    module Web
      # 跨 turn 复用的工具面持有者（M7.6-WP4 #484）。
      #
      # 存在理由只有一个：搜索缓存必须跨 turn 存活。网关每个 turn 都重新构建
      # 注册表（这样热更新天然生效），如果缓存也跟着每 turn 新建，「同一查询
      # 第二次就不再打 provider」的语义会 silently 失效——测试里看不出来，
      # 线上只是白白多打请求。
      #
      # 判据是 `CacheConfig#fingerprint`：配置没变就复用同一个实例，改了
      # （TTL / 条目数 / 总字节 / 开关）就换新的，旧上限不会继续生效。
      class Face
        getter cache : SearchCache

        def initialize(@config : Config)
          @key = @config.cache.fingerprint
          @cache = SearchCache.new(@config.cache)
        end

        # 返回本 turn 应使用的缓存实例：配置未变则复用，变了则重建。
        def refresh(config : Config) : SearchCache
          key = config.cache.fingerprint
          if key != @key
            @cache = SearchCache.new(config.cache)
            @key = key
          end
          @cache
        end
      end
    end
  end
end
