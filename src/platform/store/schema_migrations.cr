require "db"
require "sqlite3"

module Sebas
  module Platform
    module Store
      # 单个 schema 版本：version 严格升序且唯一；statements 为单语句数组
      # （crystal-sqlite3 prepared statement 一次只接受一条语句，逐条 exec）。
      record Migration, version : Int32, statements : Array(String)

      # Schema 迁移器（M5.1-WP1；契约 time-semantics-storage.md §6）：
      # 版本承载 SQLite `PRAGMA user_version`（0=未初始化）。启动时读当前版本，
      # 依序应用 (当前版本, 列表尾版本] 的迁移。每个版本严格单事务执行：
      # BEGIN → 逐条语句 → 写新 user_version → COMMIT；任一步失败整体 ROLLBACK——
      # 结构变更与版本号要么一起提交、要么一起回滚，半途崩溃不留脏态、
      # 重启不重放已提交语句。新库（0）按序跑全部迁移直达最新；存量库零手工动作。
      # 幂等：版本已最新时为 no-op。版本列表只追加，禁改已发布版本的语句（§6.6）。
      module SchemaMigrator
        # 应用全部待执行迁移，返回实际应用的版本号（供日志与 spec 断言）。
        # migrations 参数供 spec 注入失败点与构造自定义版本列；生产调用
        # `SchemaMigrator.migrate(db)` 走仓库常量 `MIGRATIONS`（声明于 store.cr）。
        def self.migrate(db : ::DB::Database, migrations : Array(Migration) = MIGRATIONS) : Array(Int32)
          validate!(migrations)
          current = current_version(db)
          applied = [] of Int32
          migrations.each do |migration|
            next unless migration.version > current
            db.transaction do |tx|
              connection = tx.connection
              migration.statements.each do |sql|
                connection.exec(sql)
              rescue ex : ::SQLite3::Exception
                # 存量列补齐 ALTER 对已含该列的库（新库基线已建 / 旧库已补）撞
                # duplicate column 属预期幂等跳过（与旧 initialize 内联迁移同口径）；
                # 其余错误照常抛出，触发本版本整体回滚。
                raise ex unless ex.message.to_s.includes?("duplicate column")
              end
              # PRAGMA 赋值不支持绑定参数；version 是代码内 Int32，内插无注入面
              connection.exec("PRAGMA user_version = #{migration.version}")
            end
            applied << migration.version
          end
          applied
        end

        # 当前 schema 版本（0 = 未初始化）
        def self.current_version(db : ::DB::Database) : Int32
          db.scalar("PRAGMA user_version").as(Int64).to_i32
        end

        # fail-closed：版本必须为正整数、严格升序且唯一——重复或乱序是计划错误，
        # 不静默兜底。校验先于任何写入，坏列表不产生半迁移状态。
        private def self.validate!(migrations : Array(Migration)) : Nil
          raise StoreError.new("迁移列表为空") if migrations.empty?
          migrations.each_with_index do |migration, index|
            raise StoreError.new("迁移版本必须为正整数：#{migration.version}") unless migration.version.positive?
            next if index.zero?
            previous = migrations[index - 1]
            unless migration.version > previous.version
              raise StoreError.new("迁移版本必须严格升序且唯一：#{previous.version} → #{migration.version}")
            end
          end
        end
      end
    end
  end
end
