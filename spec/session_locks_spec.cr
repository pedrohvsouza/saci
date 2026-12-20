require "spec"
require "../src/saci"

{% if env("PG_URL") %}
  require "pg"
{% end %}

LOCKS_DB_PATH = "/tmp/saci_session_locks_spec_#{Process.pid}.db"

class LocksTimeoutController < Saci::Controller
  statement_timeout 150.milliseconds, only: [:slow, :fast], database: LocksTimeoutController.database

  class_property database : String = "primary"

  rescue_from Saci::Record::StatementTimeout do
    render json: {error: "timeout"}, status: :service_unavailable
  end

  def slow
    db = Saci::Record.connection_for(LocksTimeoutController.database)
    Saci::Record.select_value(Saci::Record.adapter_of(db) == :postgres ? "SELECT pg_sleep(1)" : "SELECT 1", db: db)
    render json: {ok: true}
  end

  def fast
    db = Saci::Record.connection_for(LocksTimeoutController.database)
    render json: {value: Saci::Record.select_value("SELECT 1 + 1", db: db).to_s}
  end

  def unlimited
    render json: {ok: true}
  end
end

def locks_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/slow", LocksTimeoutController, :slow
    r.get "/fast", LocksTimeoutController, :fast
    r.get "/unlimited", LocksTimeoutController, :unlimited
  end
end

private def locks_sqlite : DB::Database
  Saci::Record.connection.as(DB::Database)
end

private def held_elsewhere(key : String, db, release : Channel(Nil), acquired : Channel(Nil)) : Nil
  spawn do
    Saci::Record.with_advisory_lock(key, db: db) do
      acquired.send(nil)
      release.receive
    end
    acquired.send(nil)
  end
  acquired.receive
end

private def advisory_lock_behaviour(db : DB::Database) : Nil
  key = "locks-spec-#{Random::Secure.hex(4)}"
  Saci::Record.with_advisory_lock(key, db: db) { 42 }.should eq(42)

  Saci::Record.with_advisory_lock(key, db: db) do
    Saci::Record.with_advisory_lock(key, db: db) { :nested }.should eq(:nested)
    Saci::Record.try_advisory_lock(key, db: db) { }.should be_true
  end

  release = Channel(Nil).new
  acquired = Channel(Nil).new
  held_elsewhere(key, db, release, acquired)
  ran = false
  Saci::Record.try_advisory_lock(key, db: db) { ran = true }.should be_false
  ran.should be_false
  expect_raises(Saci::Record::AdvisoryLockTimeout, /#{key}/) do
    Saci::Record.with_advisory_lock(key, timeout: 120.milliseconds, db: db) { }
  end
  Saci::Record.try_advisory_lock("#{key}-other", db: db) { ran = true }.should be_true
  ran.should be_true
  release.send(nil)
  acquired.receive
  Saci::Record.try_advisory_lock(key, db: db) { }.should be_true

  expect_raises(Exception, /inside/) do
    Saci::Record.with_advisory_lock(key, db: db) { raise "inside" }
  end
  Saci::Record.try_advisory_lock(key, db: db) { }.should be_true

  active = 0
  max_active = 0
  done = Channel(Nil).new
  4.times do
    spawn do
      Saci::Record.with_advisory_lock(key, db: db) do
        active += 1
        max_active = Math.max(max_active, active)
        sleep 20.milliseconds
        active -= 1
      end
      done.send(nil)
    end
  end
  4.times { done.receive }
  max_active.should eq(1)
end

describe "advisory locks and statement timeouts" do
  previous_primary = nil.as(DB::Database?)

  before_all do
    previous_primary = Saci::Record.database("primary") rescue nil
    File.delete(LOCKS_DB_PATH) if File.exists?(LOCKS_DB_PATH)
    Saci::Record.connection = DB.open("sqlite3://#{LOCKS_DB_PATH}")
  end

  after_all do
    previous_primary.try { |db| Saci::Record.assign_primary(db) }
    File.delete(LOCKS_DB_PATH) if File.exists?(LOCKS_DB_PATH)
  end

  it "hashes string keys to stable 64-bit ids" do
    Saci::Record.advisory_lock_id("etl:census").should eq(Saci::Record.advisory_lock_id("etl:census"))
    Saci::Record.advisory_lock_id("etl:census").should_not eq(Saci::Record.advisory_lock_id("etl:schools"))
    Saci::Record.advisory_lock_id(7).should eq(7_i64)
  end

  describe "on SQLite" do
    it "serializes, times out, re-enters and releases through the lock table" do
      advisory_lock_behaviour(locks_sqlite)
      Saci::Record.select_value("SELECT count(*) FROM saci_advisory_locks").should eq(0)
    end

    it "reclaims a lock left by a dead process and joins open transactions" do
      Saci::Record.with_advisory_lock("warmup") { }
      Saci::Record.exec_compat(locks_sqlite, "INSERT INTO saci_advisory_locks (lock_key, owner, locked_at) VALUES (?, ?, ?)",
        ["stale", "#{System.hostname}:#{Int32::MAX}", Time.utc.to_rfc3339] of Saci::Record::Value)
      Saci::Record.try_advisory_lock("stale") { }.should be_true
      Saci::Record.exec_compat(locks_sqlite, "INSERT INTO saci_advisory_locks (lock_key, owner, locked_at) VALUES (?, ?, ?)",
        ["remote", "other-host:1", Time.utc.to_rfc3339] of Saci::Record::Value)
      Saci::Record.try_advisory_lock("remote") { }.should be_false
      Saci::Record.exec_compat(locks_sqlite, "DELETE FROM saci_advisory_locks")

      Saci::Record.transaction do
        Saci::Record.with_advisory_lock("in-tx") do
          Saci::Record.select_value("SELECT count(*) FROM saci_advisory_locks").should eq(1)
        end
      end
      Saci::Record.select_value("SELECT count(*) FROM saci_advisory_locks").should eq(0)
    end

    it "rejects statement timeouts but lets the controller default pass" do
      Saci::Record.statement_timeout_supported?.should be_false
      expect_raises(ArgumentError, /not supported on sqlite/) do
        Saci::Record.with_statement_timeout(1.second) { 1 }
      end
      session = Saci::TestSession.new(locks_router)
      begin
        session.get("/slow").status_code.should eq(200)
        session.get("/fast").body.should contain(%("value":"2"))
      ensure
        session.close
      end
    end

    it "validates the timeout" do
      expect_raises(ArgumentError, /positive timeout/) do
        Saci::Record.with_statement_timeout(0.seconds) { 1 }
      end
    end
  end

  {% if env("PG_URL") %}
    describe "on PostgreSQL" do
      it "uses session advisory locks on a pinned connection" do
        db = Saci::Record.establish_connection("locks_pg", ENV["PG_URL"])
        begin
          advisory_lock_behaviour(db)
          Saci::Record.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory'", db: db).should eq(0)
          Saci::Record.with_advisory_lock(12345, db: db) do
            Saci::Record.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = 12345", db: db).should eq(1)
          end
          Saci::Record.transaction_on(db) do
            Saci::Record.with_advisory_lock("in-tx", db: db) { }
          end
          Saci::Record.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory'", db: db).should eq(0)
        ensure
          Saci::Record.remove_connection("locks_pg")
        end
      end

      it "uses unregistered DB.open handles and explicit adapter overrides" do
        url = ENV["PG_URL"]?
        next if url.nil?
        db : DB::Database? = nil
        begin
          db = DB.open(url)
        rescue
          next
        end
        db = db.as(DB::Database)
        begin
          Saci::Record.adapter_of(db).should eq(:postgres)
          key = Random.rand(1_000_000_000) + 1
          Saci::Record.try_advisory_lock(key, db: db) do
            Saci::Record.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = #{key}", db: db).should eq(1)
          end.should be_true
          Saci::Record.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = #{key}", db: db).should eq(0)
        ensure
          db.close
        end

        conn : DB::Connection? = nil
        begin
          conn = DB.connect(url)
        rescue
          next
        end
        conn = conn.as(DB::Connection)
        begin
          key1 = Random.rand(1_000_000_000) + 1
          Saci::Record.with_advisory_lock(key1, db: conn, adapter: :postgres) do
            Saci::Record.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = #{key1}", db: conn).should eq(1)
          end
          key2 = Random.rand(1_000_000_000) + 1
          Saci::Record.try_advisory_lock(key2, db: conn, adapter: :postgres) do
            Saci::Record.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = #{key2}", db: conn).should eq(1)
          end.should be_true
        ensure
          conn.close
        end
      end

      it "cancels slow statements, restores the setting and maps the error" do
        db = Saci::Record.establish_connection("locks_pg", ENV["PG_URL"])
        begin
          Saci::Record.statement_timeout_supported?(db).should be_true
          Saci::Record.connected_to("locks_pg") do
            Saci::Record.with_statement_timeout(2.seconds) { Saci::Record.select_value("SELECT current_setting('statement_timeout')") }.should eq("2s")
            ex = expect_raises(Saci::Record::StatementTimeout, /timeout/) do
              Saci::Record.with_statement_timeout(100.milliseconds) { Saci::Record.select_value("SELECT pg_sleep(2)") }
            end
            ex.cause.should_not be_nil
            Saci::Record.select_value("SELECT 1").should eq(1)
            Saci::Record.transaction do
              Saci::Record.exec_compat(Saci::Record.connection, "SET LOCAL statement_timeout = '5s'")
              Saci::Record.with_statement_timeout(300.milliseconds) { Saci::Record.select_value("SELECT current_setting('statement_timeout')") }.should eq("300ms")
              Saci::Record.select_value("SELECT current_setting('statement_timeout')").should eq("5s")
            end
          end

          LocksTimeoutController.database = "locks_pg"
          session = Saci::TestSession.new(locks_router)
          begin
            session.get("/slow").status_code.should eq(503)
            session.get("/fast").body.should contain(%("value":"2"))
            session.get("/unlimited").status_code.should eq(200)
          ensure
            session.close
            LocksTimeoutController.database = "primary"
          end
        ensure
          Saci::Record.remove_connection("locks_pg")
        end
      end
    end
  {% end %}
end
