require "./config"
require "./search_cache"
require "./cache"

module Sebas
  module Tools
    module Web
      # 跨 turn 复用的工具面持有者（M7.6-WP4 #484）。
      #
      # 存在理由：两个缓存都必须跨 turn 存活。网关每个 turn 都重新构建注册表
      # （这正是热更新能生效的原因），如果缓存也跟着每 turn 新建，「同一 URL /
      # 同一查询第二次就不再打远端」的语义会 silently 失效——用例里看不出来，
      # 线上只是白白多打请求。
      #
      # 判据是 `CacheConfig#fingerprint`：配置没变就复用同一对实例，改了
      # （TTL / 条目数 / 总字节 / 开关）就换新的，旧上限不会继续生效。
      #
      # **两个缓存共用同一个判据是有意的**：它们都由 `web.cache` 一块配置描述，
      # 分开判据只会制造「抓取缓存换了、搜索缓存没换」这种没人想要的状态。
      class Face
        getter search_cache : SearchCache
        getter fetch_cache : FetchCache

        def initialize(@config : Config)
          @key = @config.cache.fingerprint
          @search_cache = SearchCache.new(@config.cache)
          @fetch_cache = FetchCache.new(@config.cache)
        end

        # 按本 turn 的配置刷新：配置未变则复用，变了则整体重建。
        # 返回值就是本 turn 该用的两个缓存。
        def refresh(config : Config) : {SearchCache, FetchCache}
          key = config.cache.fingerprint
          if key != @key
            @search_cache = SearchCache.new(config.cache)
            @fetch_cache = FetchCache.new(config.cache)
            @key = key
          end
          {search_cache, fetch_cache}
        end
      end
    end
  end
end
