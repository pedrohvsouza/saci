require "spec"
require "file_utils"
require "../src/saci"
require "./support/spec_tmp"

APP_CONN_DIR = "#{SPEC_TMP}/saci_app_connection"

def with_app_connection_sandbox(&)
  FileUtils.rm_rf(APP_CONN_DIR)
  previous = Saci::Record.database("primary") rescue nil
  previous_url = ENV["DATABASE_URL"]?
  ENV.delete("DATABASE_URL")
  begin
    yield
  ensure
    Saci::Record.app_connector = nil
    previous_url ? (ENV["DATABASE_URL"] = previous_url) : ENV.delete("DATABASE_URL")
    previous.try { |p| Saci::Record.assign_primary(p) }
    Saci::Record.remove_connection("app_conn_jobs")
    FileUtils.rm_rf(APP_CONN_DIR)
  end
end

describe "Saci::Record.connect_app" do
  it "opens the default database only on first use" do
    with_app_connection_sandbox do
      default = "#{APP_CONN_DIR}/db/app_development.db"
      Saci::Record.connect_app("development", "sqlite3://#{default}")
      File.exists?(default).should be_false

      Saci::Record.connection.scalar("SELECT 1").should eq(1)
      File.exists?(default).should be_true
      Saci::Record.database("primary").scalar("PRAGMA journal_mode").should eq("wal")
    end
  end

  it "never opens the default when the script connects primary itself" do
    with_app_connection_sandbox do
      default = "#{APP_CONN_DIR}/db/app_development.db"
      own = "#{APP_CONN_DIR}/own.db"
      Dir.mkdir_p(APP_CONN_DIR)
      Saci::Record.connect_app("development", "sqlite3://#{default}")
      Saci::Record.connect("sqlite3://#{own}")
      Saci::Record.connection.scalar("SELECT 1").should eq(1)
      Saci::Record.configuration_names.should contain("primary")
      File.exists?(own).should be_true
      File.exists?(default).should be_false
      Dir.exists?(File.dirname(default)).should be_false
    end
  end

  it "prefers DATABASE_URL over the default" do
    with_app_connection_sandbox do
      default = "#{APP_CONN_DIR}/db/app_development.db"
      env_db = "#{APP_CONN_DIR}/env/from_env.db"
      ENV["DATABASE_URL"] = "sqlite3://#{env_db}"
      Saci::Record.connect_app("development", "sqlite3://#{default}")
      Saci::Record.database("primary").scalar("SELECT 1").should eq(1)
      File.exists?(env_db).should be_true
      File.exists?(default).should be_false
    end
  end

  it "connects to in-memory SQLite URLs" do
    with_app_connection_sandbox do
      ["sqlite3::memory:", "sqlite3://:memory:"].each do |url|
        Saci::Record.adapter_for_url(url).should eq(:sqlite)
        db = Saci::Record.connect(url)
        begin
          db.scalar("SELECT 1").should eq(1)
          Saci::Record.connection.scalar("SELECT 2").should eq(2)
        ensure
          db.close
        end
      end
    end
  end

  it "shares one in-memory SQLite database across fibers" do
    with_app_connection_sandbox do
      db = Saci::Record.connect("sqlite3::memory:")
      begin
        db.exec("CREATE TABLE memory_probe (x INTEGER)")
        db.exec("INSERT INTO memory_probe VALUES (1)")
        counts = Channel(Int64).new
        3.times do
          spawn do
            db.transaction do |tx|
              sleep 20.milliseconds
              counts.send(tx.connection.scalar("SELECT count(*) FROM memory_probe").as(Int64))
            end
          end
        end
        3.times { counts.receive.should eq(1) }
      ensure
        db.close
      end
    end
  end

  it "connects through the registered connector, with the environment" do
    with_app_connection_sandbox do
      default = "#{APP_CONN_DIR}/db/app_development.db"
      app_db = "#{APP_CONN_DIR}/app_test.sqlite3"
      jobs_db = "#{APP_CONN_DIR}/jobs_test.sqlite3"
      envs = [] of String
      Saci::Record.connect_with do |env|
        envs << env
        Dir.mkdir_p(APP_CONN_DIR)
        Saci::Record.connect("sqlite3://#{app_db}")
        Saci::Record.establish_connection("app_conn_jobs", "sqlite3://#{jobs_db}")
      end
      Saci::Record.connect_app("test", "sqlite3://#{default}")
      envs.should eq(["test"])
      Saci::Record.database("app_conn_jobs").scalar("SELECT 1").should eq(1)
      Saci::Record.connection.scalar("SELECT 1").should eq(1)
      envs.should eq(["test"])
      File.exists?(app_db).should be_true
      File.exists?(default).should be_false
    end
  end

  it "uses a connector registered after connect_app on first use" do
    with_app_connection_sandbox do
      default = "#{APP_CONN_DIR}/db/app_development.db"
      app_db = "#{APP_CONN_DIR}/late.sqlite3"
      Saci::Record.connect_app("development", "sqlite3://#{default}")
      Saci::Record.connect_with do |_|
        Dir.mkdir_p(APP_CONN_DIR)
        Saci::Record.connect("sqlite3://#{app_db}")
        Saci::Record.database("primary").exec("CREATE TABLE IF NOT EXISTS late (id INTEGER)")
      end
      Saci::Record.connection.scalar("SELECT COUNT(*) FROM late").should eq(0)
      File.exists?(app_db).should be_true
      File.exists?(default).should be_false
    end
  end
end
