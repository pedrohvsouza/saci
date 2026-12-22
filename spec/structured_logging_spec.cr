require "spec"
require "json"
require "file_utils"
require "../src/saci"
require "./support/spec_tmp"

private def log_entry(source : String, message : String, data = Log::Metadata.empty,
                      severity = Log::Severity::Info, exception : Exception? = nil) : Log::Entry
  Log::Entry.new(source, severity, message, data, exception,
    timestamp: Time.local(2026, 11, 14, 3, 15, 2, nanosecond: 494_236_000))
end

private def with_env(values : Hash(String, String?), &) : Nil
  previous = values.keys.to_h { |key| {key, ENV[key]?} }
  values.each { |key, value| value ? (ENV[key] = value) : ENV.delete(key) }
  begin
    yield
  ensure
    previous.each { |key, value| value ? (ENV[key] = value) : ENV.delete(key) }
  end
end

private def formatted(formatter : Log::Formatter, entry : Log::Entry) : String
  String.build { |io| formatter.format(entry, io) }
end

class LoggedWidget < Saci::Record::Base
  table "lg_widgets"
end

describe Saci::TextLogFormatter do
  it "prints local time, severity, source and message without colors" do
    line = formatted(Saci::TextLogFormatter.new, log_entry("saci", "Completed 200"))
    line.should eq("2026/11/14 03:15:02.494236 INFO  saci: Completed 200")
  end

  it "renders queries with their model label and duration" do
    data = Log::Metadata.build({duration_ms: 1.5, adapter: "sqlite"})
    line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, %(SELECT * FROM "posts"), data))
    line.should eq(%(2026/11/14 03:15:02.494236 INFO  Post Load (1.5ms)  SELECT * FROM "posts"))
  end

  it "labels SELECT, INSERT, UPDATE and DELETE with model and operation" do
    data = Log::Metadata.build({duration_ms: 0.3})
    {
      %(SELECT * FROM "user_accesses" WHERE id = 1)         => "UserAccess Load",
      %(INSERT INTO "user_accesses" (name) VALUES ('Ada'))  => "UserAccess Create",
      %(UPDATE "user_accesses" SET name = 'Ada' WHERE id=1) => "UserAccess Update",
      %(DELETE FROM "user_accesses" WHERE id = 1)           => "UserAccess Destroy",
    }.each do |sql, label|
      line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, sql, data))
      line.should eq("2026/11/14 03:15:02.494236 INFO  #{label} (0.3ms)  #{sql}")
    end
  end

  it "labels schema-qualified, quoted and backticked tables" do
    data = Log::Metadata.build({duration_ms: 0.3})
    {
      %(SELECT * FROM curated.sectors)                => "Sector Load",
      %(SELECT * FROM "curated"."sectors" WHERE id=1) => "Sector Load",
      "SELECT * FROM `curated`.`sectors`"             => "Sector Load",
      %(/* app */ SELECT * FROM "user_accesses")      => "UserAccess Load",
    }.each do |sql, label|
      line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, sql, data))
      line.should start_with("2026/11/14 03:15:02.494236 INFO  #{label} (0.3ms)  ")
    end
  end

  it "labels CTE queries from their main SELECT table" do
    data = Log::Metadata.build({duration_ms: 0.3})
    sql = %(WITH recent AS (SELECT * FROM "other_records" WHERE id > 1) SELECT * FROM curated.sectors WHERE id = 1)
    line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, sql, data))
    line.should start_with("2026/11/14 03:15:02.494236 INFO  Sector Load (0.3ms)  ")

    cte = %(WITH recent AS (SELECT * FROM "user_accesses") SELECT * FROM recent)
    line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, cte, data))
    line.should start_with("2026/11/14 03:15:02.494236 INFO  UserAccess Load (0.3ms)  ")
  end

  it "uses registered model class names when available" do
    data = Log::Metadata.build({duration_ms: 0.2})
    line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, %(SELECT * FROM lg_widgets), data))
    line.should eq("2026/11/14 03:15:02.494236 INFO  LoggedWidget Load (0.2ms)  SELECT * FROM lg_widgets")
  end

  it "labels transaction statements" do
    data = Log::Metadata.build({duration_ms: 0.1})
    {"BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT sp1", "RELEASE SAVEPOINT sp1"}.each do |sql|
      line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, sql, data))
      line.should eq("2026/11/14 03:15:02.494236 INFO  TRANSACTION (0.1ms)  #{sql}")
    end
  end

  it "keeps SQL fallback for table-less, DDL and unparseable statements" do
    data = Log::Metadata.build({duration_ms: 0.1})
    {
      "SELECT 1",
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE widgets (id INTEGER)",
      "ALTER TABLE widgets ADD COLUMN name TEXT",
      "DROP TABLE widgets",
      "/* unclosed SELECT * FROM widgets",
      "UPDATE",
      "SELECT * FROM (SELECT 1) AS sub",
    }.each do |sql|
      line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, sql, data))
      line.should eq("2026/11/14 03:15:02.494236 INFO  SQL (0.1ms)  #{sql}")
    end
  end

  it "honors an explicit metadata name override" do
    data = Log::Metadata.build({duration_ms: 0.4, name: "Custom Query"})
    line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, %(SELECT * FROM "posts"), data))
    line.should eq(%(2026/11/14 03:15:02.494236 INFO  Custom Query (0.4ms)  SELECT * FROM "posts"))
  end

  it "colors queries by kind when color is on" do
    insert = formatted(Saci::TextLogFormatter.new(true), log_entry(Saci::SQL_LOG_SOURCE, "INSERT INTO t VALUES (1)"))
    insert.should contain("\e[1m\e[32mINSERT INTO t VALUES (1)\e[0m")
    query = formatted(Saci::TextLogFormatter.new(true), log_entry(Saci::SQL_LOG_SOURCE, "/* app */ SELECT 1"))
    query.should contain("\e[1m\e[34m/* app */ SELECT 1\e[0m")
  end

  it "collapses multi-line queries onto a single line by default" do
    multiline = <<-SQL
      SELECT s.code, s.mesh_version, s.situation, s.area_km2::double precision AS area_km2,
             s.municipality_code, m.name AS municipality_name, m.uf
        FROM curated.sectors s
        LEFT JOIN curated.municipalities m ON m.code = s.municipality_code
       WHERE s.code = '355620605000001'
         AND m.name = 'Valinhos   SP'
       ORDER BY s.mesh_version DESC
       LIMIT 1
      SQL
    data = Log::Metadata.build({duration_ms: 0.3, adapter: "postgres"})
    line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, multiline, data))
    line.should_not contain("\n")
    line.should eq(
      "2026/11/14 03:15:02.494236 INFO  Sector Load (0.3ms)  SELECT s.code, s.mesh_version, s.situation, s.area_km2::double precision AS area_km2, " \
      "s.municipality_code, m.name AS municipality_name, m.uf " \
      "FROM curated.sectors s LEFT JOIN curated.municipalities m ON m.code = s.municipality_code " \
      "WHERE s.code = '355620605000001' AND m.name = 'Valinhos   SP' ORDER BY s.mesh_version DESC LIMIT 1"
    )
  end

  it "keeps line comments safe and preserves multi-line output when log_sql_single_line is off" do
    Saci.squish_sql("-- lookup\nSELECT 'a\nb'   FROM t").should eq("/* lookup */ SELECT 'a\\nb' FROM t")
    single = "SELECT * FROM posts WHERE id = 1"
    Saci.squish_sql(single).same?(single).should be_true

    previous = Saci.log_sql_single_line
    begin
      Saci.log_sql_single_line = false
      line = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, "SELECT 1\n  FROM dual"))
      line.should contain("SELECT 1\n  FROM dual")
    ensure
      Saci.log_sql_single_line = previous
    end
  end

  it "skips whitespace and comments with a byte scan and omits colors when off" do
    formatter = Saci::TextLogFormatter.new(true)
    previous = Saci.log_sql_single_line
    begin
      Saci.log_sql_single_line = false
      {
        "  \n/* a */ /* b */\tupdate t set x = 1" => "\e[1m\e[33m",
        "delete from t"                           => "\e[1m\e[31m",
        "BEGIN"                                   => "\e[1m\e[36m",
        "/* unclosed SELECT 1"                    => "\e[1m\e[35m",
      }.each do |sql, code|
        line = formatted(formatter, log_entry(Saci::SQL_LOG_SOURCE, sql))
        line.should contain("#{code}#{sql}\e[0m")
      end
    ensure
      Saci.log_sql_single_line = previous
    end
    plain = formatted(Saci::TextLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, "/* x */ select 1"))
    plain.should_not contain("\e[")
  end

  it "appends the exception" do
    line = formatted(Saci::TextLogFormatter.new, log_entry("saci", "boom", severity: Log::Severity::Error, exception: ArgumentError.new("bad")))
    line.should start_with("2026/11/14 03:15:02.494236 ERROR saci: boom\n")
    line.should contain("bad (ArgumentError)")
  end
end

describe Saci::JsonLogFormatter do
  it "writes microsecond timestamps and typed data fields" do
    data = Log::Metadata.build({duration_ms: 2.5, adapter: "pg", cached: true})
    json = JSON.parse(formatted(Saci::JsonLogFormatter.new, log_entry(Saci::SQL_LOG_SOURCE, "SELECT 1", data)))
    json["time"].as_s.should match(/\.494236/)
    json["level"].should eq("INFO")
    json["source"].should eq("saci.sql")
    json["message"].should eq("SELECT 1")
    json["duration_ms"].as_f.should eq(2.5)
    json["adapter"].should eq("pg")
    json["cached"].as_bool.should be_true
  end
end

describe "Saci.log_color?" do
  it "is off for non-terminals and with NO_COLOR, and can be forced" do
    io = IO::Memory.new
    with_env({"SACI_LOG_COLOR" => nil, "NO_COLOR" => nil}) { Saci.log_color?(io).should be_false }
    with_env({"SACI_LOG_COLOR" => "1", "NO_COLOR" => "1"}) { Saci.log_color?(io).should be_true }
    with_env({"SACI_LOG_COLOR" => "never", "NO_COLOR" => nil}) { Saci.log_color?(io).should be_false }
  end
end

describe "Saci.log_queries" do
  it "can be turned off" do
    previous = Saci.log_queries
    begin
      Saci.log_queries = false
      Saci.log_queries.should be_false
      Saci.log_query("SELECT 1", 1.0) # no-op, must not raise
    ensure
      Saci.log_queries = previous
    end
  end
end

# IOBackend dispatches asynchronously by default.
private def wait_for_output(io : IO::Memory, text : String) : Nil
  100.times do
    break if io.to_s.includes?(text)
    sleep 5.milliseconds
  end
end

private def wait_for_file(path : String, text : String) : Nil
  100.times do
    break if File.exists?(path) && File.read(path).includes?(text)
    sleep 5.milliseconds
  end
end

describe "Saci.setup_logging" do
  it "uses default_level when LOG_LEVEL is unset and Saci's text format" do
    io = IO::Memory.new
    begin
      with_env({"LOG_LEVEL" => nil, "SACI_LOG_FORMAT" => nil}) do
        Saci.setup_logging(io, default_level: :warn)
        Log.for("setup_probe").info { "hidden" }
        Log.for("setup_probe").warn { "shown" }
      end
      wait_for_output(io, "shown")
      io.to_s.should_not contain("hidden")
      io.to_s.should match(/\A\d{4}\/\d\d\/\d\d \d\d:\d\d:\d\d\.\d{6} WARN  setup_probe: shown\n\z/)

      io.clear
      with_env({"LOG_LEVEL" => "debug", "SACI_LOG_FORMAT" => nil}) do
        Saci.setup_logging(io, default_level: :none)
        Log.for("setup_probe").debug { "env wins" }
      end
      wait_for_output(io, "env wins")
      io.to_s.should contain("DEBUG setup_probe: env wins")
    ensure
      # What the suite runs with: Saci's backend, quiet unless LOG_LEVEL is set.
      Saci.setup_logging(default_level: :none)
    end
  end
end

describe "Saci.setup_spec_logging" do
  it "appends test-environment logs to log/test.log" do
    root = File.join(SPEC_TMP, "saci-spec-log-#{Random.rand(1_000_000)}")
    old_env = ENV["APP_ENV"]?
    old_root = ENV["SACI_ROOT"]?
    old_level = ENV["LOG_LEVEL"]?
    begin
      ENV["APP_ENV"] = "test"
      ENV["SACI_ROOT"] = root
      ENV.delete("LOG_LEVEL")
      Saci.reset_spec_log!
      Saci.setup_spec_logging(default_level: :warn)
      Saci.logger.warn { "written to test.log" }

      path = File.join(root, "log", "test.log")
      wait_for_file(path, "written to test.log")
      File.read(path).should contain("written to test.log")
      File.read(path).should contain("WARN")
    ensure
      Saci.setup_logging(default_level: :none)
      Saci.reset_spec_log!
      old_env ? (ENV["APP_ENV"] = old_env) : ENV.delete("APP_ENV")
      old_root ? (ENV["SACI_ROOT"] = old_root) : ENV.delete("SACI_ROOT")
      old_level ? (ENV["LOG_LEVEL"] = old_level) : ENV.delete("LOG_LEVEL")
      FileUtils.rm_rf(root)
    end
  end
end

describe "Saci.log_query_binds?" do
  it "defaults to true in development and false in test/production, with env and setter overrides" do
    begin
      Saci.log_query_binds = nil
      with_env({"APP_ENV" => nil, "SACI_LOG_QUERY_BINDS" => nil}) do
        Saci.log_query_binds?.should be_true
      end
      with_env({"APP_ENV" => "development", "SACI_LOG_QUERY_BINDS" => nil}) do
        Saci.log_query_binds?.should be_true
      end
      with_env({"APP_ENV" => "test", "SACI_LOG_QUERY_BINDS" => nil}) do
        Saci.log_query_binds?.should be_false
      end
      with_env({"APP_ENV" => "production", "SACI_LOG_QUERY_BINDS" => nil}) do
        Saci.log_query_binds?.should be_false
      end
      with_env({"APP_ENV" => "production", "SACI_LOG_QUERY_BINDS" => "1"}) do
        Saci.log_query_binds?.should be_true
      end
      with_env({"APP_ENV" => "development", "SACI_LOG_QUERY_BINDS" => "0"}) do
        Saci.log_query_binds?.should be_false
      end
      with_env({"APP_ENV" => "production", "SACI_LOG_QUERY_BINDS" => nil}) do
        Saci.log_query_binds = true
        Saci.log_query_binds?.should be_true
        Saci.log_query_binds = false
        Saci.log_query_binds?.should be_false
      end
    ensure
      Saci.log_query_binds = nil
    end
  end
end

describe "Saci::Record.interpolate_sql_binds" do
  it "replaces ? and $N placeholders with readable SQL literals" do
    args = [1882_i64, "C", "O'Reilly", true, nil, Bytes[0xde, 0xad]] of Saci::Record::Value
    sql = "SELECT * FROM user_accesses WHERE user_id = ? AND role = ? AND name = ? AND active = ? AND deleted_at IS ? AND raw = ?"
    Saci::Record.interpolate_sql_binds(sql, args).should eq(
      "SELECT * FROM user_accesses WHERE user_id = 1882 AND role = 'C' AND name = 'O''Reilly' AND active = TRUE AND deleted_at IS NULL AND raw = '\\xdead'"
    )

    pg_sql = "SELECT * FROM sectors WHERE code = $1 OR parent_code = $1 AND version = $2"
    Saci::Record.interpolate_sql_binds(pg_sql, ["3556206", 2_i32] of Saci::Record::Value).should eq(
      "SELECT * FROM sectors WHERE code = '3556206' OR parent_code = '3556206' AND version = 2"
    )
  end

  it "leaves placeholders inside strings, comments, dollar quotes and JSONB operators untouched" do
    sql = "SELECT '?' AS q, \"$1\" AS col, $$?$$ AS dq /* ? */ -- ?\nFROM t WHERE data ?| ARRAY['a'] AND code = ?"
    Saci::Record.interpolate_sql_binds(sql, ["abc"] of Saci::Record::Value).should eq(
      "SELECT '?' AS q, \"$1\" AS col, $$?$$ AS dq /* ? */ -- ?\nFROM t WHERE data ?| ARRAY['a'] AND code = 'abc'"
    )
  end

  it "truncates very large UTF-8 string binds safely" do
    big = "á" * 600 # 1200 bytes > 1024
    out = Saci::Record.interpolate_sql_binds("SELECT ?", [big] of Saci::Record::Value)
    out.should contain("... (1200 bytes)'")
    out.valid_encoding?.should be_true
  end

  it "logs inlined single-line query values in development and hides them in production" do
    io = IO::Memory.new
    db = DB.open("sqlite3::memory:")
    previous_queries = Saci.log_queries
    begin
      db.exec("CREATE TABLE sectors (code TEXT, mesh_version INTEGER)")
      db.exec("INSERT INTO sectors (code, mesh_version) VALUES ('355620605000001', 2022)")
      Saci.log_queries = true
      Saci.log_query_binds = nil

      with_env({"APP_ENV" => "development", "SACI_LOG_FORMAT" => nil, "SACI_LOG_QUERY_BINDS" => nil}) do
        Saci.setup_logging(io, default_level: :info)
        query = <<-SQL
          SELECT s.code, s.mesh_version
            FROM sectors s
           WHERE s.code = ?
           ORDER BY s.mesh_version DESC
           LIMIT 1
          SQL
        seen_raw_sql = nil
        sub = Saci::Notifications.subscribe("sql.saci") { |ev| seen_raw_sql = ev["sql"]?.try(&.to_s) }
        begin
          Saci::Record.query_compat(db, query, ["355620605000001"] of Saci::Record::Value) { |rs| rs.move_next }
        ensure
          Saci::Notifications.unsubscribe(sub)
        end
        seen_raw_sql.not_nil!.should contain("WHERE s.code = ?")
        wait_for_output(io, "355620605000001")
        logged = io.to_s
        logged.should contain("SELECT s.code, s.mesh_version FROM sectors s WHERE s.code = '355620605000001' ORDER BY s.mesh_version DESC LIMIT 1")
        logged.should_not contain("WHERE s.code = ?")
      end

      io.clear
      with_env({"APP_ENV" => "production", "SACI_LOG_FORMAT" => nil, "SACI_LOG_QUERY_BINDS" => nil}) do
        Saci.setup_logging(io, default_level: :info)
        Saci::Record.query_compat(db, "SELECT code FROM sectors WHERE code = ?", ["355620605000001"] of Saci::Record::Value) { |rs| rs.move_next }
        wait_for_output(io, "WHERE code = ?")
        logged = io.to_s
        logged.should contain("WHERE code = ?")
        logged.should_not contain("355620605000001")
      end
    ensure
      Saci.log_queries = previous_queries
      Saci.log_query_binds = nil
      Saci.setup_logging(default_level: :none)
      db.close
    end
  end
end

describe "per-request SQL summary" do
  it "formats SQL timing and counts while preserving zero-SQL lines" do
    zero = Saci.request_log_line("GET", "/posts", 200, 1.24, {} of String => String, "abc123")
    zero.should eq("[abc123] Completed 200 in 1.2ms | GET /posts | params={}")

    one = Saci.request_log_line("GET", "/posts", 200, 4.24, {"a" => "1"}, "abc123", nil, 1, 1.84)
    one.should eq(%([abc123] Completed 200 in 4.2ms (SQL: 1.8ms, 1 query) | GET /posts | params={"a" => "1"}))

    three = Saci.request_log_line("GET", "/posts", 200, 4.24, {"a" => "1"}, "abc123", nil, 3, 1.84)
    three.should eq(%([abc123] Completed 200 in 4.2ms (SQL: 1.8ms, 3 queries) | GET /posts | params={"a" => "1"}))
  end

  it "includes SQL fields in JSON log lines only when queries ran" do
    with_env({"SACI_LOG_FORMAT" => "json"}) do
      zero = JSON.parse(Saci.request_log_line("GET", "/posts", 200, 1.2, {} of String => String, "abc"))
      zero["sql_count"]?.should be_nil
      zero["sql_ms"]?.should be_nil

      with_sql = JSON.parse(Saci.request_log_line("GET", "/posts", 200, 4.2, {} of String => String, "abc", nil, 3, 1.84))
      with_sql["sql_count"].as_i.should eq(3)
      with_sql["sql_ms"].as_f.should eq(1.84)
    end
  end

  it "counts SQL events in the subscriber only while tracking a request" do
    db = DB.open("sqlite3::memory:")
    fiber = Fiber.current
    previous_tracking = fiber.__saci_tracking_request_sql?
    previous_count = fiber.__saci_request_sql_count
    previous_ms = fiber.__saci_request_sql_ms
    begin
      fiber.__saci_tracking_request_sql = true
      fiber.__saci_request_sql_count = 0
      fiber.__saci_request_sql_ms = 0.0
      Saci::Record.query_compat(db, "SELECT 1") { |_rs| }
      fiber.__saci_request_sql_count.should eq(1)
      fiber.__saci_request_sql_ms.should be >= 0.0

      fiber.__saci_tracking_request_sql = false
      Saci::Record.query_compat(db, "SELECT 1") { |_rs| }
      fiber.__saci_request_sql_count.should eq(1)
    ensure
      fiber.__saci_tracking_request_sql = previous_tracking
      fiber.__saci_request_sql_count = previous_count
      fiber.__saci_request_sql_ms = previous_ms
      db.close
    end
  end

  it "tracks queries during a request and restores fiber state afterwards" do
    db = DB.open("sqlite3::memory:")
    previous_logger = Saci.logger
    previous_log_requests = Saci.log_requests
    backend = ::Log::MemoryBackend.new
    observed_count = -1
    observed_ms = -1.0
    router = Saci::Router.new.draw do |r|
      r.get "/query" do |ctx, _params|
        Saci::Record.query_compat(db, "SELECT 1") { |_rs| }
        Saci::Record.query_compat(db, "SELECT 1") { |_rs| }
        current = Fiber.current
        observed_count = current.__saci_request_sql_count
        observed_ms = current.__saci_request_sql_ms
        current.__saci_tracking_request_sql?.should be_true
        ctx.response.print "ok"
      end
    end
    begin
      Saci.logger = ::Log.new("saci", backend, ::Log::Severity::Info)
      Saci.log_requests = true
      io = IO::Memory.new
      request = HTTP::Request.new("GET", "/query")
      context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(io))
      router.call(context)

      observed_count.should eq(2)
      observed_ms.should be >= 0.0
      fiber = Fiber.current
      fiber.__saci_request_sql_count.should eq(0)
      fiber.__saci_request_sql_ms.should eq(0.0)
      fiber.__saci_tracking_request_sql?.should be_false
      line = backend.entries.map(&.message).find!(&.includes?("Completed 200"))
      line.should contain("(SQL: ")
      line.should contain(", 2 queries)")
    ensure
      Saci.log_requests = previous_log_requests
      Saci.logger = previous_logger
      db.close
    end
  end

  it "cleans up tracking state when a request raises" do
    router = Saci::Router.new.draw do |r|
      r.get "/boom" { |_ctx, _params| raise "boom" }
    end
    io = IO::Memory.new
    request = HTTP::Request.new("GET", "/boom")
    context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(io))
    router.call(context)
    context.response.status_code.should eq(500)
    fiber = Fiber.current
    fiber.__saci_request_sql_count.should eq(0)
    fiber.__saci_request_sql_ms.should eq(0.0)
    fiber.__saci_tracking_request_sql?.should be_false
  end
end
