require "spec"
require "file"
require "../src/saci"
require "./support/spec_tmp"

{% if env("PG_URL") %}
  require "pg"
{% end %}
{% if env("MYSQL_URL") %}
  require "mysql"
{% end %}

class SqlcCacheAccount < Saci::Record::Base
  table "sqlc_cache_accounts"
  column id : Int64, primary: true
  column email : String
  column name : String
  column age : Int64
  column active : Bool
  column deleted_at : Time
  timestamps

  has_many :sqlc_cache_posts, class_name: "SqlcCachePost", foreign_key: "sqlc_cache_account_id"
end

class SqlcCachePost < Saci::Record::Base
  table "sqlc_cache_posts"
  column id : Int64, primary: true
  column sqlc_cache_account_id : Int64
  column title : String
  column published : Bool
  column views : Int32
  timestamps

  belongs_to :sqlc_cache_account, class_name: "SqlcCacheAccount", foreign_key: "sqlc_cache_account_id"
end

class SqlcCacheSoft < Saci::Record::Base
  table "sqlc_cache_softs"
  column id : Int64, primary: true
  column name : String
  column deleted : Bool

  default_scope { where(deleted: false) }
end

class SqlcCacheSoftNil < Saci::Record::Base
  table "sqlc_cache_accounts"
  column id : Int64, primary: true
  column email : String
  column name : String
  column age : Int64
  column active : Bool
  column deleted_at : Time

  default_scope { where(deleted_at: nil) }
end

class SqlcCacheSti < Saci::Record::Base
  table "sqlc_cache_stis"
  column id : Int64, primary: true
  column type : String
  column name : String
  column doors : Int32
end

class SqlcCacheCar < SqlcCacheSti
end

class SqlcCacheTruck < SqlcCacheSti
  column payload : Int32
end

class SqlcCacheTenant < Saci::Record::Base
  table "sqlc_cache_tenants"
  column id : Int64, primary: true
  column name : String
  column tenant_id : String

  acts_as_tenant :tenant_id
end

SQLC_SQLITE_PATH = "#{SPEC_TMP}/sqlc_cache_spec.db"

private def sqlc_diff_query(label : String, query : Saci::Record::Query(T), ad : Saci::Record::Adapter) : Nil forall T
  Saci::Record.sql_cache_enabled = false
  plain_sql = query.to_sql(ad)
  plain_count = query.__saci_count_sql(ad)
  plain_args = query.__saci_query_args
  Saci::Record.sql_cache_enabled = true
  query.__saci_clear_sql_cache
  cached_sql = query.to_sql(ad)
  cached_sql_again = query.to_sql(ad)
  cached_count = query.__saci_count_sql(ad)
  cached_count_again = query.__saci_count_sql(ad)
  cached_args = query.__saci_query_args
  plain_sql.should eq(cached_sql), label
  plain_sql.should eq(cached_sql_again), label
  plain_count.should eq(cached_count), label
  plain_count.should eq(cached_count_again), label
  plain_args.should eq(cached_args), label
ensure
  Saci::Record.sql_cache_enabled = true
end

private def sqlc_run_query_cases(ad : Saci::Record::Adapter) : Nil
  sqlc_diff_query("all", SqlcCacheAccount.all, ad)
  sqlc_diff_query("where scalar", SqlcCacheAccount.where(active: true), ad)
  sqlc_diff_query("where string", SqlcCacheAccount.where(email: "a@x.io"), ad)
  sqlc_diff_query("where multiple", SqlcCacheAccount.where(active: true, name: "Alpha"), ad)
  sqlc_diff_query("where nil", SqlcCacheAccount.where(deleted_at: nil), ad)
  sqlc_diff_query("where array", SqlcCacheAccount.where(id: [1_i64, 2_i64]), ad)
  sqlc_diff_query("where empty array", SqlcCacheAccount.where(id: [] of Int64), ad)
  sqlc_diff_query("where array with nil", SqlcCacheAccount.where(name: ["Alpha", nil]), ad)
  sqlc_diff_query("where range", SqlcCacheAccount.where(age: 20..30), ad)
  sqlc_diff_query("where exclusive range", SqlcCacheAccount.where(age: 20...30), ad)
  sqlc_diff_query("where open range", SqlcCacheAccount.where(age: 30..), ad)
  sqlc_diff_query("where not scalar", SqlcCacheAccount.all.not(active: true), ad)
  sqlc_diff_query("where not nil", SqlcCacheAccount.all.not(deleted_at: nil), ad)
  sqlc_diff_query("where not array", SqlcCacheAccount.all.not(id: [1_i64]), ad)
  sqlc_diff_query("where raw args", SqlcCacheAccount.where("age > ?", 20), ad)
  sqlc_diff_query("where raw no args", SqlcCacheAccount.where("age > 20"), ad)
  sqlc_diff_query("where raw bind array", SqlcCacheAccount.where("id IN (?, ?)", [1_i64, 2_i64] of Saci::Record::Value), ad)
  sqlc_diff_query("where subquery", SqlcCacheAccount.where("id IN (SELECT sqlc_cache_account_id FROM sqlc_cache_posts)"), ad)
  sqlc_diff_query("where chained", SqlcCacheAccount.where(active: true).where("age > ?", 20).not(name: "Beta"), ad)
  sqlc_diff_query("order symbol", SqlcCacheAccount.order(:age), ad)
  sqlc_diff_query("order desc", SqlcCacheAccount.order(:age, :desc), ad)
  sqlc_diff_query("order hash", SqlcCacheAccount.order(age: :desc, name: :asc), ad)
  sqlc_diff_query("order raw", SqlcCacheAccount.all.order_raw("age + 1"), ad)
  sqlc_diff_query("limit offset", SqlcCacheAccount.limit(20).offset(5), ad)
  sqlc_diff_query("offset only", SqlcCacheAccount.offset(5), ad)
  sqlc_diff_query("limit zero", SqlcCacheAccount.limit(0), ad)
  sqlc_diff_query("select symbols", SqlcCacheAccount.select(:id, :name), ad)
  sqlc_diff_query("select expression", SqlcCacheAccount.select("name", "age + 1 AS age_plus"), ad)
  sqlc_diff_query("reselect", SqlcCacheAccount.select(:id).reselect(:name), ad)
  sqlc_diff_query("reselect none", SqlcCacheAccount.select(:id).reselect, ad)
  sqlc_diff_query("distinct", SqlcCacheAccount.distinct, ad)
  sqlc_diff_query("distinct select", SqlcCacheAccount.select(:active).distinct, ad)
  sqlc_diff_query("regroup", SqlcCacheAccount.regroup(:active), ad)
  sqlc_diff_query("having scalar", SqlcCacheAccount.having(age: 20), ad)
  sqlc_diff_query("having nil", SqlcCacheAccount.having(age: nil), ad)
  sqlc_diff_query("having array", SqlcCacheAccount.having(age: [20, 30]), ad)
  sqlc_diff_query("having raw", SqlcCacheAccount.having("COUNT(*) > ?", 1), ad)
  sqlc_diff_query("joins symbol", SqlcCacheAccount.joins(:sqlc_cache_posts), ad)
  sqlc_diff_query("joins raw", SqlcCacheAccount.joins("INNER JOIN sqlc_cache_posts ON sqlc_cache_posts.sqlc_cache_account_id = sqlc_cache_accounts.id"), ad)
  sqlc_diff_query("left joins", SqlcCacheAccount.left_joins(:sqlc_cache_posts), ad)
  sqlc_diff_query("left outer joins", SqlcCacheAccount.left_outer_joins(:sqlc_cache_posts), ad)
  sqlc_diff_query("eager load", SqlcCacheAccount.eager_load(:sqlc_cache_posts), ad)
  sqlc_diff_query("includes", SqlcCacheAccount.includes(:sqlc_cache_posts), ad)
  sqlc_diff_query("preload", SqlcCacheAccount.preload(:sqlc_cache_posts), ad)
  sqlc_diff_query("without", SqlcCacheAccount.includes(:sqlc_cache_posts).without(:sqlc_cache_posts), ad)
  sqlc_diff_query("associated", SqlcCacheAccount.associated(:sqlc_cache_posts), ad)
  sqlc_diff_query("missing", SqlcCacheAccount.missing(:deleted_at), ad)
  sqlc_diff_query("annotate", SqlcCacheAccount.annotate("load all"), ad)
  sqlc_diff_query("lock", SqlcCacheAccount.lock, ad)
  sqlc_diff_query("lock custom", SqlcCacheAccount.lock("FOR SHARE"), ad)
  sqlc_diff_query("from", SqlcCacheAccount.from("sqlc_cache_accounts PARTITION (p0)"), ad)
  sqlc_diff_query("optimizer hints", SqlcCacheAccount.all.optimizer_hints("INDEX(sqlc_cache_accounts idx)"), ad)
  sqlc_diff_query("references", SqlcCacheAccount.references(:sqlc_cache_posts), ad)
  sqlc_diff_query("readonly", SqlcCacheAccount.readonly, ad)
  sqlc_diff_query("or", SqlcCacheAccount.where(active: true).or(SqlcCacheAccount.where(name: "Alpha")), ad)
  sqlc_diff_query("and", SqlcCacheAccount.where(active: true).and(SqlcCacheAccount.where(name: "Alpha")), ad)
  sqlc_diff_query("merge", SqlcCacheAccount.where(active: true).merge(SqlcCacheAccount.where(name: "Alpha").order(:age)), ad)
  sqlc_diff_query("rewhere", SqlcCacheAccount.where(active: true).rewhere(name: "Alpha"), ad)
  sqlc_diff_query("unscope", SqlcCacheAccount.where(active: true).order(:age).limit(5).unscope(:where, :order, :limit), ad)
  sqlc_diff_query("invert_where", SqlcCacheAccount.where(active: true).invert_where, ad)
  sqlc_diff_query("none", SqlcCacheAccount.where(active: true).none, ad)
  excluded1 = SqlcCacheAccount.new
  excluded1.id = 1_i64
  excluded2 = SqlcCacheAccount.new
  excluded2.id = 2_i64
  sqlc_diff_query("excluding one", SqlcCacheAccount.excluding(excluded1), ad)
  sqlc_diff_query("excluding many", SqlcCacheAccount.excluding([excluded1, excluded2]), ad)
  sqlc_diff_query("in_order_of", SqlcCacheAccount.in_order_of(:age, [20, 30]), ad)
  sqlc_diff_query("find_by query", SqlcCacheAccount.where(email: "a@x.io").limit(1), ad)
  sqlc_diff_query("find query", SqlcCacheAccount.where(id: 1_i64).limit(1), ad)
  sqlc_diff_query("soft default", SqlcCacheSoft.all, ad)
  sqlc_diff_query("soft unscoped", SqlcCacheSoft.unscoped, ad)
  sqlc_diff_query("soft where", SqlcCacheSoft.where(name: "keep"), ad)
  sqlc_diff_query("soft unscope where", SqlcCacheSoft.all.unscope(:where), ad)
  sqlc_diff_query("soft rewhere", SqlcCacheSoft.all.rewhere(name: "keep"), ad)
  sqlc_diff_query("soft nil default", SqlcCacheSoftNil.all, ad)
  sqlc_diff_query("soft nil unscoped", SqlcCacheSoftNil.unscoped, ad)
  sqlc_diff_query("sti base", SqlcCacheSti.all, ad)
  sqlc_diff_query("sti child", SqlcCacheCar.all, ad)
  sqlc_diff_query("sti truck", SqlcCacheTruck.where(doors: 2), ad)
  sqlc_diff_query("sti unscoped", SqlcCacheCar.unscoped, ad)
  Saci::Tenant.with_tenant("tenant-a") do
    sqlc_diff_query("tenant all", SqlcCacheTenant.all, ad)
    sqlc_diff_query("tenant where", SqlcCacheTenant.where(name: "Tenant A"), ad)
    sqlc_diff_query("tenant unscoped", SqlcCacheTenant.unscoped, ad)
    sqlc_diff_query("tenant where array", SqlcCacheTenant.where(name: ["Tenant A", "Tenant B"]), ad)
  end
  Saci::Tenant.without_tenant do
    sqlc_diff_query("tenant bypass", SqlcCacheTenant.all, ad)
  end
end

private def sqlc_live_setup(ad : Saci::Record::Adapter) : Nil
  conn = Saci::Record.connection
  %w(sqlc_cache_posts sqlc_cache_accounts sqlc_cache_softs sqlc_cache_stis sqlc_cache_tenants).each do |table|
    Saci::Record.exec_compat(conn, "DROP TABLE IF EXISTS #{Saci::Record.quote(table, ad)}")
  end
  id_type = case ad
            when :sqlite   then "INTEGER PRIMARY KEY AUTOINCREMENT"
            when :postgres then "BIGSERIAL PRIMARY KEY"
            else                "BIGINT AUTO_INCREMENT PRIMARY KEY"
            end
  str_type = ad == :mysql ? "VARCHAR(255)" : "TEXT"
  int_type = ad == :sqlite ? "INTEGER" : "BIGINT"
  i32_type = ad == :sqlite ? "INTEGER" : "INT"
  bool_type = ad == :sqlite ? "INTEGER" : "BOOLEAN"
  time_type = ad == :sqlite ? "TEXT" : (ad == :postgres ? "TIMESTAMP" : "DATETIME")

  Saci::Record.exec_compat(conn, "CREATE TABLE #{Saci::Record.quote("sqlc_cache_accounts", ad)} (" \
                                 "#{Saci::Record.quote("id", ad)} #{id_type}, #{Saci::Record.quote("email", ad)} #{str_type}, " \
                                 "#{Saci::Record.quote("name", ad)} #{str_type}, #{Saci::Record.quote("age", ad)} #{int_type}, " \
                                 "#{Saci::Record.quote("active", ad)} #{bool_type}, #{Saci::Record.quote("deleted_at", ad)} #{time_type}, " \
                                 "#{Saci::Record.quote("created_at", ad)} #{time_type}, #{Saci::Record.quote("updated_at", ad)} #{time_type})")
  Saci::Record.exec_compat(conn, "CREATE TABLE #{Saci::Record.quote("sqlc_cache_posts", ad)} (" \
                                 "#{Saci::Record.quote("id", ad)} #{id_type}, #{Saci::Record.quote("sqlc_cache_account_id", ad)} #{int_type}, " \
                                 "#{Saci::Record.quote("title", ad)} #{str_type}, #{Saci::Record.quote("published", ad)} #{bool_type}, " \
                                 "#{Saci::Record.quote("views", ad)} #{i32_type}, #{Saci::Record.quote("created_at", ad)} #{time_type}, " \
                                 "#{Saci::Record.quote("updated_at", ad)} #{time_type})")
  Saci::Record.exec_compat(conn, "CREATE TABLE #{Saci::Record.quote("sqlc_cache_softs", ad)} (" \
                                 "#{Saci::Record.quote("id", ad)} #{id_type}, #{Saci::Record.quote("name", ad)} #{str_type}, " \
                                 "#{Saci::Record.quote("deleted", ad)} #{bool_type})")
  Saci::Record.exec_compat(conn, "CREATE TABLE #{Saci::Record.quote("sqlc_cache_stis", ad)} (" \
                                 "#{Saci::Record.quote("id", ad)} #{id_type}, #{Saci::Record.quote("type", ad)} #{str_type}, " \
                                 "#{Saci::Record.quote("name", ad)} #{str_type}, #{Saci::Record.quote("doors", ad)} #{i32_type}, " \
                                 "#{Saci::Record.quote("payload", ad)} #{i32_type})")
  Saci::Record.exec_compat(conn, "CREATE TABLE #{Saci::Record.quote("sqlc_cache_tenants", ad)} (" \
                                 "#{Saci::Record.quote("id", ad)} #{id_type}, #{Saci::Record.quote("name", ad)} #{str_type}, " \
                                 "#{Saci::Record.quote("tenant_id", ad)} #{str_type})")

  now = Time.utc(2026, 1, 1, 12, 0, 0)
  seed = [
    {"a@x.io", "Alpha", 20_i64, true, nil},
    {"b@x.io", "Beta", 25_i64, false, now},
    {"c@x.io", nil, 30_i64, true, nil},
    {"d@x.io", "Delta", 35_i64, false, now},
    {"e@x.io", "Echo", 40_i64, true, nil},
  ]
  seed.each do |(email, name, age, active, deleted_at)|
    args = [email, name, age, active, deleted_at, now, now].map { |v| Saci::Record.to_db(v, ad).as(Saci::Record::Value) }
    Saci::Record.exec_compat(conn,
      "INSERT INTO #{Saci::Record.quote("sqlc_cache_accounts", ad)} " \
      "(#{Saci::Record.quote("email", ad)}, #{Saci::Record.quote("name", ad)}, #{Saci::Record.quote("age", ad)}, " \
      "#{Saci::Record.quote("active", ad)}, #{Saci::Record.quote("deleted_at", ad)}, " \
      "#{Saci::Record.quote("created_at", ad)}, #{Saci::Record.quote("updated_at", ad)}) VALUES (?, ?, ?, ?, ?, ?, ?)", args)
  end
  ids = SqlcCacheAccount.order(:id).pluck(:id).map { |v| Saci::Record.to_i64(v).not_nil! }
  posts = [
    {ids[0], "First", true, 10},
    {ids[0], "Second", false, 20},
    {ids[1], "Third", true, 30},
  ]
  posts.each do |(account_id, title, published, views)|
    args = [account_id, title, published, views.to_i32, now, now].map { |v| Saci::Record.to_db(v, ad).as(Saci::Record::Value) }
    Saci::Record.exec_compat(conn,
      "INSERT INTO #{Saci::Record.quote("sqlc_cache_posts", ad)} " \
      "(#{Saci::Record.quote("sqlc_cache_account_id", ad)}, #{Saci::Record.quote("title", ad)}, " \
      "#{Saci::Record.quote("published", ad)}, #{Saci::Record.quote("views", ad)}, " \
      "#{Saci::Record.quote("created_at", ad)}, #{Saci::Record.quote("updated_at", ad)}) VALUES (?, ?, ?, ?, ?, ?)", args)
  end
  [{"keep", false}, {"gone", true}].each do |(name, deleted)|
    args = [name, deleted].map { |v| Saci::Record.to_db(v, ad).as(Saci::Record::Value) }
    Saci::Record.exec_compat(conn,
      "INSERT INTO #{Saci::Record.quote("sqlc_cache_softs", ad)} " \
      "(#{Saci::Record.quote("name", ad)}, #{Saci::Record.quote("deleted", ad)}) VALUES (?, ?)", args)
  end
  [{"SqlcCacheCar", "Fusca", 4, nil}, {"SqlcCacheTruck", "FNM", 2, 3000_i64}].each do |(type, name, doors, payload)|
    args = [type, name, doors, payload].map { |v| Saci::Record.to_db(v, ad).as(Saci::Record::Value) }
    Saci::Record.exec_compat(conn,
      "INSERT INTO #{Saci::Record.quote("sqlc_cache_stis", ad)} " \
      "(#{Saci::Record.quote("type", ad)}, #{Saci::Record.quote("name", ad)}, " \
      "#{Saci::Record.quote("doors", ad)}, #{Saci::Record.quote("payload", ad)}) VALUES (?, ?, ?, ?)", args)
  end
  [{"Tenant A", "tenant-a"}, {"Tenant B", "tenant-b"}].each do |(name, tenant_id)|
    args = [name, tenant_id].map { |v| Saci::Record.to_db(v, ad).as(Saci::Record::Value) }
    Saci::Record.exec_compat(conn,
      "INSERT INTO #{Saci::Record.quote("sqlc_cache_tenants", ad)} " \
      "(#{Saci::Record.quote("name", ad)}, #{Saci::Record.quote("tenant_id", ad)}) VALUES (?, ?)", args)
  end
end

private def sqlc_live_teardown(ad : Saci::Record::Adapter) : Nil
  conn = Saci::Record.connection
  %w(sqlc_cache_posts sqlc_cache_accounts sqlc_cache_softs sqlc_cache_stis sqlc_cache_tenants).each do |table|
    begin
      Saci::Record.exec_compat(conn, "DROP TABLE IF EXISTS #{Saci::Record.quote(table, ad)}")
    rescue
    end
  end
end

private def sqlc_capture(& : -> T) : Tuple(T, Array(Tuple(String, Int64))) forall T
  events = [] of Tuple(String, Int64)
  sub = Saci::Notifications.subscribe("sql.saci") do |event|
    events << {event["sql"].to_s, event["binds"].to_s.to_i64}
  end
  begin
    result = yield
  ensure
    Saci::Notifications.unsubscribe(sub)
  end
  {result, events}
end

private def sqlc_live_read(label : String, & : -> T) : Nil forall T
  Saci::Record.sql_cache_enabled = false
  plain_result, plain_sqls = sqlc_capture { yield }
  Saci::Record.sql_cache_enabled = true
  Saci::Record.models.each(&.clear_sql_cache)
  cached_result, cached_sqls = sqlc_capture { yield }
  cached_result.should eq(plain_result), label
  cached_sqls.should eq(plain_sqls), label
ensure
  Saci::Record.sql_cache_enabled = true
end

private def sqlc_live_run(ad : Saci::Record::Adapter) : Nil
  sqlc_live_setup(ad)
  ids = SqlcCacheAccount.order(:id).pluck(:id).map { |v| Saci::Record.to_i64(v).not_nil! }
  id = ids[0]

  sqlc_live_read("find") { SqlcCacheAccount.find(id).email }
  sqlc_live_read("find missing") { SqlcCacheAccount.find?(id + 1000) }
  sqlc_live_read("find_by") { SqlcCacheAccount.find_by(email: "a@x.io").try(&.name) }
  sqlc_live_read("where order limit") { SqlcCacheAccount.where(active: true).order(:age).limit(2).to_a.map(&.email) }
  sqlc_live_read("count") { SqlcCacheAccount.where(active: true).count }
  sqlc_live_read("exists") { SqlcCacheAccount.exists?(email: "a@x.io") }
  sqlc_live_read("where in") { SqlcCacheAccount.where(id: [ids[0], ids[1]]).count }
  sqlc_live_read("where nil") { SqlcCacheAccount.where(deleted_at: nil).count }
  sqlc_live_read("where range") { SqlcCacheAccount.where(age: 20..30).count }
  sqlc_live_read("where raw") { SqlcCacheAccount.where("age > ?", 20).count }
  sqlc_live_read("where not") { SqlcCacheAccount.all.not(active: true).count }
  sqlc_live_read("select expression") { SqlcCacheAccount.select("name", "age + 1 AS age_plus").order(:id).first.not_nil!["age_plus"] }
  sqlc_live_read("pluck") { SqlcCacheAccount.order(:id).pluck(:email) }
  sqlc_live_read("pick") { SqlcCacheAccount.order(:id).pick(:name) }
  sqlc_live_read("sum") { SqlcCacheAccount.sum(:age) }
  sqlc_live_read("group") { SqlcCacheAccount.group(:active).count }
  sqlc_live_read("joins") { SqlcCacheAccount.joins(:sqlc_cache_posts).distinct.count }
  sqlc_live_read("includes") { SqlcCacheAccount.includes(:sqlc_cache_posts).order(:id).to_a.map { |a| a.sqlc_cache_posts.size } }
  sqlc_live_read("from") { SqlcCacheAccount.from("sqlc_cache_accounts").where(active: true).count }
  sqlc_live_read("annotate") { SqlcCacheAccount.annotate("live").where(active: true).count }
  sqlc_live_read("soft default") { SqlcCacheSoft.order(:id).to_a.map(&.name) }
  sqlc_live_read("soft unscoped") { SqlcCacheSoft.unscoped.count }
  sqlc_live_read("sti base") { SqlcCacheSti.order(:id).to_a.map(&.name) }
  sqlc_live_read("sti child") { SqlcCacheCar.order(:id).to_a.map(&.name) }
  sqlc_live_read("tenant") { Saci::Tenant.with_tenant("tenant-a") { SqlcCacheTenant.order(:id).to_a.map(&.name) } }
  sqlc_live_read("tenant bypass") { Saci::Tenant.without_tenant { SqlcCacheTenant.count } }

  # Write SQL cache equivalence (same SQL and bind count for create/update/destroy).
  Saci::Record.sql_cache_enabled = false
  plain_record = nil
  _, plain_create = sqlc_capture do
    plain_record = SqlcCacheAccount.create!(email: "new-off@x.io", name: "Off", age: 50_i64, active: true)
  end
  Saci::Record.sql_cache_enabled = true
  SqlcCacheAccount.clear_sql_cache
  cached_record = nil
  _, cached_create = sqlc_capture do
    cached_record = SqlcCacheAccount.create!(email: "new-on@x.io", name: "On", age: 51_i64, active: true)
  end
  cached_create.should eq(plain_create)
  plain_record.not_nil!.persisted?.should be_true
  cached_record.not_nil!.persisted?.should be_true

  Saci::Record.sql_cache_enabled = false
  _, plain_update = sqlc_capture { plain_record.not_nil!.update(name: "Off2") }
  Saci::Record.sql_cache_enabled = true
  SqlcCacheAccount.clear_sql_cache
  _, cached_update = sqlc_capture { cached_record.not_nil!.update(name: "On2") }
  cached_update.should eq(plain_update)

  Saci::Record.sql_cache_enabled = false
  _, plain_columns = sqlc_capture { plain_record.not_nil!.update_columns(age: 55_i64) }
  Saci::Record.sql_cache_enabled = true
  SqlcCacheAccount.clear_sql_cache
  _, cached_columns = sqlc_capture { cached_record.not_nil!.update_columns(age: 56_i64) }
  cached_columns.should eq(plain_columns)

  Saci::Record.sql_cache_enabled = false
  _, plain_destroy = sqlc_capture { plain_record.not_nil!.destroy }
  Saci::Record.sql_cache_enabled = true
  SqlcCacheAccount.clear_sql_cache
  _, cached_destroy = sqlc_capture { cached_record.not_nil!.destroy }
  cached_destroy.should eq(plain_destroy)
ensure
  Saci::Record.sql_cache_enabled = true
  sqlc_live_teardown(ad)
end

private def sqlc_run_fibers(count : Int32, &block : Int32 -> T) : Array(T | Exception) forall T
  done = Channel(T | Exception).new(count)
  count.times do |i|
    spawn do
      begin
        done.send(block.call(i))
      rescue ex
        done.send(ex)
      end
    end
  end
  Array(T | Exception).new(count) { done.receive }
end

describe "Saci::Record::SqlCache concurrency" do
  it "keeps every entry stored under the cap from many fibers" do
    cache = Saci::Record::SqlCache.new
    results = sqlc_run_fibers(16) do |i|
      8.times do |j|
        cache.store("key-#{i}-#{j}", "sql-#{i}-#{j}")
      end
      true
    end
    results.each { |r| r.should eq(true) }
    cache.size.should eq(128)
    16.times do |i|
      8.times do |j|
        cache.fetch("key-#{i}-#{j}").should eq("sql-#{i}-#{j}")
      end
    end
  end

  it "never exceeds the cap and loses no stored entry under contention" do
    cache = Saci::Record::SqlCache.new
    results = sqlc_run_fibers(16) do |i|
      20.times do |j|
        key = "shape-#{i}-#{j}"
        value = "SELECT #{i}, #{j}"
        cache.store(key, value)
        if fetched = cache.fetch(key)
          raise "bad value for #{key}" unless fetched == value
        end
      end
      true
    end
    results.each { |r| r.should eq(true) }
    cache.size.should eq(Saci::Record::SqlCache::MAX_ENTRIES)
    cached = 0
    16.times do |i|
      20.times do |j|
        key = "shape-#{i}-#{j}"
        if value = cache.fetch(key)
          value.should eq("SELECT #{i}, #{j}")
          cached += 1
        end
      end
    end
    cached.should eq(Saci::Record::SqlCache::MAX_ENTRIES)
  end

  it "serves concurrent fetches while another fiber clears" do
    cache = Saci::Record::SqlCache.new
    cache.store("k", "v")
    results = sqlc_run_fibers(8) do |i|
      100.times do
        if i.even?
          cache.fetch("k")
        else
          cache.clear
          cache.store("k", "v")
        end
      end
      true
    end
    results.each { |r| r.should eq(true) }
    cache.size.should be <= 1
  end
end

describe "Saci::Record.apply_placeholders" do
  it "rewrites placeholders while preserving quoted literals and UTF-8" do
    sql = %(SELECT 'a''b?' || ?, 'olá?' AS "x", ? FROM "t" WHERE "q" = ?)
    Saci::Record.apply_placeholders(sql, :postgres).should eq(
      %(SELECT 'a''b?' || $1, 'olá?' AS "x", $2 FROM "t" WHERE "q" = $3))
  end

  it "returns SQL without placeholders unchanged" do
    sql = %(SELECT "id" FROM "t" WHERE "name" = 'a?b')
    Saci::Record.apply_placeholders(sql, :postgres).should eq(sql)
    Saci::Record.apply_placeholders(%(SELECT "id" FROM "t"), :postgres).should eq(%(SELECT "id" FROM "t"))
  end
end

describe "SQL text cache" do
  it "renders the same SQL and args with the cache on and off across adapters" do
    path = SQLC_SQLITE_PATH
    File.delete(path) if File.exists?(path)
    adapters = [{"sqlc_cache_sqlite", "sqlite3://#{path}", :sqlite}]
    if pg = ENV["PG_URL"]?
      adapters << {"sqlc_cache_pg", pg, :postgres}
    end
    if my = ENV["MYSQL_URL"]?
      adapters << {"sqlc_cache_mysql", my, :mysql}
    end
    begin
      adapters.each do |(name, url, expected_ad)|
        Saci::Record.establish_connection(name, url)
        begin
          Saci::Record.connected_to(name) do
            Saci::Record.adapter_of(Saci::Record.connection).should eq(expected_ad)
            Saci::Record.sql_cache_enabled = true
            Saci::Record.models.each(&.clear_sql_cache)
            sqlc_run_query_cases(expected_ad)
          end
        ensure
          Saci::Record.remove_connection(name)
        end
      end
    ensure
      Saci::Record.sql_cache_enabled = true
      File.delete(path) if File.exists?(path)
    end
  end

  it "executes live queries identically with the cache on and off on SQLite, PostgreSQL and MySQL" do
    path = SQLC_SQLITE_PATH
    File.delete(path) if File.exists?(path)
    adapters = [{"sqlc_cache_sqlite_live", "sqlite3://#{path}", :sqlite}]
    if pg = ENV["PG_URL"]?
      adapters << {"sqlc_cache_pg_live", pg, :postgres}
    end
    if my = ENV["MYSQL_URL"]?
      adapters << {"sqlc_cache_mysql_live", my, :mysql}
    end
    begin
      adapters.each do |(name, url, expected_ad)|
        Saci::Record.establish_connection(name, url)
        begin
          Saci::Record.connected_to(name) do
            Saci::Record.adapter_of(Saci::Record.connection).should eq(expected_ad)
            Saci::Record.sql_cache_enabled = true
            sqlc_live_run(expected_ad)
          end
        ensure
          Saci::Record.remove_connection(name)
        end
      end
    ensure
      Saci::Record.sql_cache_enabled = true
      File.delete(path) if File.exists?(path)
    end
  end

  it "bypasses the cache for value-dependent shapes and disabled mode" do
    path = SQLC_SQLITE_PATH
    File.delete(path) if File.exists?(path)
    Saci::Record.establish_connection("sqlc_cache_unit", "sqlite3://#{path}")
    begin
      Saci::Record.connected_to("sqlc_cache_unit") do
        ad = Saci::Record.adapter_of(Saci::Record.connection)
        old_find_sql = SqlcCacheAccount.where(%("id" = ?), [1_i64] of Saci::Record::Value).limit(1).to_sql(ad)
        new_find_sql = SqlcCacheAccount.all.__saci_where_eq("id", 1_i64).limit(1).to_sql(ad)
        new_find_sql.should eq(old_find_sql)
        SqlcCacheAccount.clear_sql_cache
        Saci::Record.sql_cache_enabled = true
        SqlcCacheAccount.where(active: true).to_sql(ad)
        SqlcCacheAccount.__saci_sql_cache.size.should eq(1)
        SqlcCacheAccount.where(active: false).to_sql(ad)
        SqlcCacheAccount.__saci_sql_cache.size.should eq(1)
        SqlcCacheAccount.where("age > 20").to_sql(ad)
        SqlcCacheAccount.where(id: [1_i64, 2_i64]).to_sql(ad)
        SqlcCacheAccount.where(deleted_at: nil).to_sql(ad)
        SqlcCacheAccount.where(age: 20..30).to_sql(ad)
        SqlcCacheAccount.where(active: true).lock.to_sql(ad)
        SqlcCacheAccount.where(active: true).from("sqlc_cache_accounts").to_sql(ad)
        SqlcCacheAccount.where(active: true).select("age + 1").to_sql(ad)
        SqlcCacheAccount.joins("INNER JOIN sqlc_cache_posts ON 1 = 1").to_sql(ad)
        Saci::Tenant.with_tenant("tenant-a") { SqlcCacheTenant.all.to_sql(ad) }
        SqlcCacheCar.all.to_sql(ad)
        SqlcCacheSoftNil.all.to_sql(ad)
        SqlcCacheAccount.__saci_sql_cache.size.should eq(1)

        SqlcCacheAccount.clear_sql_cache
        Saci::Record.sql_cache_enabled = false
        SqlcCacheAccount.where(active: true).to_sql(ad)
        SqlcCacheAccount.__saci_sql_cache.size.should eq(0)
      end
    ensure
      Saci::Record.sql_cache_enabled = true
      Saci::Record.remove_connection("sqlc_cache_unit")
      File.delete(path) if File.exists?(path)
    end
  end

  it "keys structural query and write shapes with shared caps" do
    cache = Saci::Record::SqlCache.new
    empty = [] of String
    key1 = Saci::Record::SqlCache::ShapeKey.new('s', 's', 0_u8, nil, nil, nil,
      ["\"id\" = ?"], empty, empty, empty, empty, empty, nil, nil, nil, nil, nil)
    key2 = Saci::Record::SqlCache::ShapeKey.new('s', 's', 0_u8, nil, nil, nil,
      ["\"id\" = ?"], empty, empty, empty, empty, empty, nil, nil, nil, nil, nil)
    key3 = Saci::Record::SqlCache::ShapeKey.new('s', 's', 0_u8, nil, nil, nil,
      ["\"email\" = ?"], empty, empty, empty, empty, empty, nil, nil, nil, nil, nil)
    cache.store_shape(key1, "SELECT 1")
    cache.fetch_shape(key2).should eq("SELECT 1")
    cache.store_shape(key3, "SELECT 2")
    write1 = Saci::Record::SqlCache::WriteKey.new('U', 's', 0b10_u64, 0_u64)
    write2 = Saci::Record::SqlCache::WriteKey.new('U', 's', 0b10_u64, 0_u64)
    write3 = Saci::Record::SqlCache::WriteKey.new('U', 's', 0b100_u64, 0_u64)
    cache.store_write(write1, "UPDATE 1")
    cache.fetch_write(write2).should eq("UPDATE 1")
    cache.store_write(write3, "UPDATE 2")
    cache.size.should eq(4)
    cache.clear
    cache.size.should eq(0)
    cache.fetch_shape(key1).should be_nil
    cache.fetch_write(write1).should be_nil
  end

  it "caps the number of cached shapes per model" do
    path = SQLC_SQLITE_PATH
    File.delete(path) if File.exists?(path)
    Saci::Record.establish_connection("sqlc_cache_cap", "sqlite3://#{path}")
    begin
      Saci::Record.connected_to("sqlc_cache_cap") do
        ad = Saci::Record.adapter_of(Saci::Record.connection)
        SqlcCacheAccount.clear_sql_cache
        Saci::Record.sql_cache_enabled = true
        SqlcCacheAccount.__saci_sql_cache.object_id.should_not eq(SqlcCachePost.__saci_sql_cache.object_id)
        (0...300).each do |i|
          SqlcCacheAccount.where(active: true).limit(i).to_sql(ad)
        end
        SqlcCacheAccount.__saci_sql_cache.size.should eq(Saci::Record::SqlCache::MAX_ENTRIES)
        Saci::Record.sql_cache_enabled = false
        expected = SqlcCacheAccount.where(active: true).limit(400).to_sql(ad)
        Saci::Record.sql_cache_enabled = true
        SqlcCacheAccount.where(active: true).limit(400).to_sql(ad).should eq(expected)
      end
    ensure
      Saci::Record.sql_cache_enabled = true
      Saci::Record.remove_connection("sqlc_cache_cap")
      File.delete(path) if File.exists?(path)
    end
  end

  it "serves concurrent queries safely" do
    path = SQLC_SQLITE_PATH
    File.delete(path) if File.exists?(path)
    Saci::Record.establish_connection("sqlc_cache_threads", "sqlite3://#{path}")
    begin
      Saci::Record.connected_to("sqlc_cache_threads") do
        ad = Saci::Record.adapter_of(Saci::Record.connection)
        SqlcCacheAccount.clear_sql_cache
        Saci::Record.sql_cache_enabled = true
        expected = SqlcCacheAccount.where(active: true).order(:age).limit(5).to_sql(ad)
        done = Channel(Bool).new
        8.times do
          spawn do
            ok = true
            begin
              Saci::Record.connected_to("sqlc_cache_threads") do
                200.times do
                  ok = false unless SqlcCacheAccount.where(active: true).order(:age).limit(5).to_sql(ad) == expected
                end
              end
            rescue
              ok = false
            ensure
              done.send(ok)
            end
          end
        end
        results = [] of Bool
        8.times { results << done.receive }
        results.all?.should be_true
      end
    ensure
      Saci::Record.sql_cache_enabled = true
      Saci::Record.remove_connection("sqlc_cache_threads")
      File.delete(path) if File.exists?(path)
    end
  end
end
