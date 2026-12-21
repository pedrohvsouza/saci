require "spec"
require "file"
require "uuid"
require "../src/saci"
require "../src/saci/job"

{% if env("PG_URL") %}
  require "pg"
{% end %}

class TnMunicipality < Saci::Record::Base
  table "tn_municipalities"
  column code : String, primary: true
  column name : String
end

class TnNetwork < Saci::Record::Base
  table "tn_networks"
  column id : Int64, primary: true
  column name : String
  has_many :tn_schools, foreign_key: :tn_network_id
end

class TnSchool < Saci::Record::Base
  table "tn_schools"
  column id : Int64, primary: true
  column municipality_code : String
  column tn_network_id : Int64
  column name : String
  column seats : Int32, default: 0
  belongs_to :municipality, class_name: TnMunicipality, foreign_key: :municipality_code
  belongs_to :tn_network
  has_many :tn_rooms, foreign_key: :tn_school_id
  acts_as_tenant :municipality_code

  validates :name, uniqueness: true
end

class TnRoom < Saci::Record::Base
  table "tn_rooms"
  column id : Int64, primary: true
  column municipality_code : String
  column tn_school_id : Int64
  column label : String
  belongs_to :tn_school
  acts_as_tenant :municipality_code
end

class TnCounter < Saci::Record::Base
  table "tn_counters"
  column id : Int64, primary: true
  column account_id : Int64
  column hits : Int32, default: 0
  acts_as_tenant :account_id
end

class TnToken < Saci::Record::Base
  table "tn_tokens"
  column id : Int64, primary: true
  column org_id : UUID
  column value : String
  acts_as_tenant :org_id
end

class TnTenantJob < Saci::Job::Base
  @@seen = [] of String

  def self.seen : Array(String)
    @@seen
  end

  def perform(payload : JSON::Any) : Nil
    @@seen << "#{payload["n"]}:#{Saci::Tenant.current?.inspect}:#{TnSchool.count}"
  end
end

class TnController < Saci::Controller
  set_current_tenant_by { request.headers["X-City"]? }

  def index
    render plain: "#{current_tenant.inspect}|#{TnSchool.all.map(&.name).join(",")}"
  end

  def peek
    render plain: current_tenant.inspect
  end
end

class TnBareController < Saci::Controller
  def show
    set_current_tenant(params["city"]? || "none")
    render plain: TnSchool.count.to_s
  end

  def leak
    render plain: Saci::Tenant.current?.inspect
  end
end

TN_DB_PATH = "/tmp/saci_tenant_spec_#{Process.pid}.db"

def tn_db : DB::Database
  Saci::Record::Base.connection.as(DB::Database)
end

def tn_create_tables(db) : Nil
  [
    %(CREATE TABLE tn_municipalities (code VARCHAR(10) PRIMARY KEY, name VARCHAR(100))),
    %(CREATE TABLE tn_networks (id INTEGER PRIMARY KEY, name VARCHAR(100))),
    %(CREATE TABLE tn_schools (id INTEGER PRIMARY KEY, municipality_code VARCHAR(10), tn_network_id INTEGER, name VARCHAR(100), seats INTEGER DEFAULT 0)),
    %(CREATE TABLE tn_rooms (id INTEGER PRIMARY KEY, municipality_code VARCHAR(10), tn_school_id INTEGER, label VARCHAR(100))),
    %(CREATE TABLE tn_counters (id INTEGER PRIMARY KEY, account_id INTEGER, hits INTEGER DEFAULT 0)),
    %(CREATE TABLE tn_tokens (id INTEGER PRIMARY KEY, org_id VARCHAR(36), value VARCHAR(100))),
  ].each { |sql| Saci::Record.exec_compat(db, sql) }
end

def tn_seed : Nil
  Saci::Tenant.without_tenant do
    TnMunicipality.create!(code: "1234567", name: "Valley")
    TnMunicipality.create!(code: "3509502", name: "Hill")
    net = TnNetwork.create!(name: "municipal")
    a = TnSchool.create!(municipality_code: "1234567", tn_network_id: net.id, name: "A1")
    TnSchool.create!(municipality_code: "1234567", tn_network_id: net.id, name: "A2")
    b = TnSchool.create!(municipality_code: "3509502", tn_network_id: net.id, name: "B1")
    TnRoom.create!(municipality_code: "1234567", tn_school_id: a.id, label: "a-room")
    TnRoom.create!(municipality_code: "3509502", tn_school_id: b.id, label: "b-room")
  end
end

describe Saci::Tenant do
  it "keeps the current tenant on the running fiber" do
    Saci::Tenant.current?.should be_nil
    Saci::Tenant.with_tenant("a") do
      Saci::Tenant.current.should eq("a")
      Saci::Tenant.with_tenant(7_i64) { Saci::Tenant.current.should eq(7_i64) }
      Saci::Tenant.current.should eq("a")
      Saci::Tenant.without_tenant do
        Saci::Tenant.current?.should be_nil
        Saci::Tenant.unscoped?.should be_true
      end
      Saci::Tenant.unscoped?.should be_false
    end
    Saci::Tenant.current?.should be_nil
    expect_raises(Saci::Tenant::NoTenantSet) { Saci::Tenant.current }
  end

  it "restores the previous tenant when the block raises" do
    Saci::Tenant.with_tenant("a") do
      expect_raises(Exception, "boom") do
        Saci::Tenant.with_tenant("b") { raise "boom" }
      end
      Saci::Tenant.current.should eq("a")
    end
  end

  it "does not leak between concurrent fibers" do
    results = Channel(String).new
    %w(x y z).each do |name|
      spawn do
        Saci::Tenant.with_tenant(name) do
          3.times do
            Fiber.yield
            results.send("#{name}=#{Saci::Tenant.current}")
          end
        end
      end
    end
    seen = Array.new(9) { results.receive }
    seen.each do |entry|
      name, value = entry.split("=")
      value.should eq(name)
    end
    Saci::Tenant.with_tenant("parent") do
      child = Channel(String?).new
      spawn { child.send(Saci::Tenant.current?.try(&.to_s)) }
      child.receive.should be_nil
    end
  end

  it "builds SQL literals for each key type" do
    Saci::Tenant.literal("1234567", "String", :postgres).should eq("'1234567'")
    Saci::Tenant.literal("o'k", "String", :postgres).should eq("'o''k'")
    Saci::Tenant.literal("a\\b", "String", :mysql).should eq("'a\\\\b'")
    Saci::Tenant.literal("42", "Int64", :sqlite).should eq("42")
    Saci::Tenant.literal(42, "Int32", :sqlite).should eq("42")
    uuid = UUID.new("6f1d3c3e-8a6b-4bd2-9a59-3c3f4a0c2b11")
    Saci::Tenant.literal(uuid, "UUID", :postgres).should eq("'6f1d3c3e-8a6b-4bd2-9a59-3c3f4a0c2b11'")
    expect_raises(ArgumentError, /not an integer/) { Saci::Tenant.literal("abc", "Int64", :sqlite) }
  end

  it "wraps and unwraps job payloads" do
    Saci::Tenant.wrap_job_payload(%({"n":1})).should eq(%({"n":1}))
    uuid = UUID.random
    {"1234567", 12_i64, 5, uuid}.each do |id|
      wrapped = Saci::Tenant.with_tenant(id) { Saci::Tenant.wrap_job_payload(%([1,2])) }
      body, tenant = Saci::Tenant.unwrap_job_payload(wrapped)
      body.should eq("[1,2]")
      tenant.should eq(id)
    end
    plain = %({"_saci_tenant":"x"})
    Saci::Tenant.unwrap_job_payload(plain).should eq({plain, nil})
  end
end

describe "acts_as_tenant" do
  previous_db = nil

  before_all do
    previous_db = (Saci::Record.connection.as?(DB::Database) rescue nil)
    File.delete(TN_DB_PATH) if File.exists?(TN_DB_PATH)
    Saci::Record.assign_primary(DB.open("sqlite3://#{TN_DB_PATH}"))
    tn_create_tables(tn_db)
  end

  after_all do
    tn_db.close
    previous_db.try { |db| Saci::Record.assign_primary(db) }
    File.delete(TN_DB_PATH) if File.exists?(TN_DB_PATH)
  end

  before_each do
    Saci::Tenant.without_tenant do
      {TnRoom, TnSchool, TnNetwork, TnMunicipality, TnCounter, TnToken}.each(&.unscoped.delete_all)
    end
    tn_seed
  end

  it "raises when a tenant model is queried without a tenant" do
    expect_raises(Saci::Tenant::NoTenantSet, /TnSchool/) { TnSchool.count }
    expect_raises(Saci::Tenant::NoTenantSet) { TnSchool.all.to_a }
    expect_raises(Saci::Tenant::NoTenantSet) { TnSchool.where(name: "A1").first }
    expect_raises(Saci::Tenant::NoTenantSet) { TnSchool.unscoped.count }
    expect_raises(Saci::Tenant::NoTenantSet) { TnSchool.unscoped { TnSchool.count } }
    expect_raises(Saci::Tenant::NoTenantSet) { TnSchool.all.unscope(:where).count }
    expect_raises(Saci::Tenant::NoTenantSet) { TnSchool.where(name: "x").delete_all }
    TnMunicipality.count.should eq(2)
    TnSchool.none.to_a.should be_empty
  end

  it "scopes reads to the current tenant" do
    Saci::Tenant.with_tenant("1234567") do
      TnSchool.count.should eq(2)
      TnSchool.all.map(&.name.to_s).sort.should eq(["A1", "A2"])
      TnSchool.find_by(name: "B1").should be_nil
      TnSchool.pluck(:name).map(&.to_s).sort.should eq(["A1", "A2"])
      TnSchool.exists?(name: "B1").should be_false
      TnSchool.sum(:seats).should eq(0.0)
      TnSchool.group(:municipality_code).count.keys.should eq(["1234567"] of Saci::Record::Value)
      TnSchool.all.to_sql.should contain(%("tn_schools"."municipality_code" = '1234567'))
    end
    b1 = Saci::Tenant.without_tenant { TnSchool.find_by!(name: "B1") }
    Saci::Tenant.with_tenant("1234567") do
      expect_raises(Saci::Record::RecordNotFound) { TnSchool.find(b1.id) }
    end
    Saci::Tenant.without_tenant { TnSchool.count.should eq(3) }
  end

  it "keeps the tenant condition through unscoped, unscope, or and invert_where" do
    Saci::Tenant.with_tenant("1234567") do
      TnSchool.unscoped.count.should eq(2)
      TnSchool.unscoped { TnSchool.count }.should eq(2)
      TnSchool.where(name: "A1").unscope(:where).count.should eq(2)
      TnSchool.where(name: "A1").invert_where.map(&.name).should eq(["A2"])
      TnSchool.where(name: "A1").or(TnSchool.where(name: "B1")).map(&.name).should eq(["A1"])
      TnSchool.where("1 = 1 OR 1 = 1").count.should eq(2)
    end
  end

  it "scopes update_all and delete_all" do
    Saci::Tenant.with_tenant("3509502") do
      TnSchool.all.update_all(seats: 30).should eq(1)
      TnSchool.where(name: "A1").delete_all.should eq(0)
    end
    Saci::Tenant.without_tenant do
      TnSchool.where(seats: 30).pluck(:name).should eq(["B1"] of Saci::Record::Value)
      TnSchool.count.should eq(3)
    end
  end

  it "sets the tenant on create and rejects another tenant" do
    net = TnNetwork.all.first!
    Saci::Tenant.with_tenant("1234567") do
      school = TnSchool.create!(tn_network_id: net.id, name: "A3")
      school.municipality_code.should eq("1234567")
      built = TnSchool.new
      built.name = "B9"
      built.tn_network_id = net.id
      built.municipality_code = "3509502"
      built.save.should be_false
      built.errors.full_messages.join.should contain("does not match the current tenant")
      net.tn_schools.create(name: "A4").municipality_code.should eq("1234567")
    end
    school = TnSchool.new
    school.name = "nowhere"
    school.tn_network_id = net.id
    expect_raises(Saci::Tenant::NoTenantSet) { school.save }
    Saci::Tenant.without_tenant do
      school.save.should be_false
      school.errors.full_messages.join.should contain("can't be blank")
    end
  end

  it "validates the tenant belongs_to" do
    net = TnNetwork.all.first!
    Saci::Tenant.with_tenant("9999999") do
      school = TnSchool.new
      school.name = "ghost"
      school.tn_network_id = net.id
      school.save.should be_false
      school.errors.full_messages.join.should contain("must exist")
    end
  end

  it "rejects changing the tenant of a saved record" do
    Saci::Tenant.with_tenant("1234567") do
      school = TnSchool.find_by!(name: "A1")
      school.municipality_code = "3509502"
      expect_raises(Saci::Tenant::TenantImmutable) { school.save }
      fresh = TnSchool.find_by!(name: "A1")
      expect_raises(Saci::Tenant::TenantImmutable) { fresh.update_columns(municipality_code: "3509502") }
      fresh.update_columns(seats: 3).should be_true
      expect_raises(Saci::Tenant::TenantImmutable) { TnSchool.all.update_all(municipality_code: "3509502") }
    end
    Saci::Tenant.without_tenant do
      TnSchool.where(name: "A2").update_all(municipality_code: "3509502").should eq(1)
    end
  end

  it "scopes uniqueness validations to the tenant" do
    net = TnNetwork.all.first!
    Saci::Tenant.with_tenant("3509502") do
      TnSchool.create(tn_network_id: net.id, name: "A1").persisted?.should be_true
      TnSchool.create(tn_network_id: net.id, name: "B1").persisted?.should be_false
    end
  end

  it "scopes symbol joins, left joins, includes and association readers" do
    net = TnNetwork.all.first!
    Saci::Tenant.with_tenant("1234567") do
      TnNetwork.joins(:tn_schools).count.should eq(2)
      TnNetwork.left_joins(:tn_schools).count.should eq(2)
      TnNetwork.joins(:tn_schools).to_sql.should contain(%(AND "tn_schools"."municipality_code" = '1234567'))
      TnRoom.joins(:tn_school).count.should eq(1)
      loaded = TnNetwork.includes(:tn_schools).to_a.first
      loaded.tn_schools.to_a.map(&.name.to_s).sort.should eq(["A1", "A2"])
      net.tn_schools.count.should eq(2)
      TnSchool.includes(:tn_rooms).to_a.flat_map(&.tn_rooms.to_a).map(&.label).should eq(["a-room"])
    end
    Saci::Tenant.without_tenant do
      TnNetwork.joins(:tn_schools).count.should eq(3)
      TnNetwork.joins(:tn_schools).to_sql.should_not contain("municipality_code")
    end
    expect_raises(Saci::Tenant::NoTenantSet) { TnNetwork.joins(:tn_schools).count }
    TnNetwork.joins("INNER JOIN tn_schools ON tn_schools.tn_network_id = tn_networks.id").count.should eq(3)
  end

  it "fills and checks bulk inserts" do
    net = TnNetwork.all.first!
    Saci::Tenant.with_tenant("3509502") do
      TnSchool.insert_all([{name: "B2", tn_network_id: net.id}, {name: "B3", tn_network_id: net.id}]).should eq(2)
      TnSchool.where(name: ["B2", "B3"]).pluck(:municipality_code).uniq.should eq(["3509502"] of Saci::Record::Value)
      expect_raises(Saci::Tenant::TenantMismatch) do
        TnSchool.insert_all([{name: "A9", tn_network_id: net.id, municipality_code: "1234567"}])
      end
    end
    expect_raises(Saci::Tenant::NoTenantSet) { TnSchool.insert_all([{name: "Z", tn_network_id: net.id}]) }
  end

  it "does not let an upsert overwrite another tenant's row" do
    a1 = Saci::Tenant.without_tenant { TnSchool.find_by!(name: "A1") }
    Saci::Tenant.with_tenant("3509502") do
      TnSchool.upsert_all([{id: a1.id, name: "hijacked", tn_network_id: a1.tn_network_id}])
    end
    Saci::Tenant.with_tenant("1234567") do
      TnSchool.find(a1.id).name.should eq("A1")
      TnSchool.upsert_all([{id: a1.id, name: "renamed", tn_network_id: a1.tn_network_id}])
      TnSchool.find(a1.id).name.should eq("renamed")
    end
    sql = TnSchool.__saci_bulk_sql(:upsert, %("tn_schools"), ["id", "municipality_code", "name"], 1, ["id"], false, :postgres)
    sql.should contain(%(WHERE "tn_schools"."municipality_code" = excluded."municipality_code"))
    sql.should_not contain(%("municipality_code" = excluded."municipality_code",))
    mysql = TnSchool.__saci_bulk_sql(:upsert, "`tn_schools`", ["id", "municipality_code", "name"], 1, ["id"], false, :mysql)
    mysql.should contain("`name` = IF(`municipality_code` = VALUES(`municipality_code`), VALUES(`name`), `name`)")
  end

  it "leaves raw SQL unscoped" do
    Saci::Tenant.with_tenant("1234567") do
      TnSchool.find_by_sql("SELECT * FROM tn_schools").size.should eq(3)
      Saci::Record.select_all("SELECT name FROM tn_schools").size.should eq(3)
    end
  end

  it "works with integer and UUID tenant keys" do
    Saci::Tenant.with_tenant(1_i64) do
      TnCounter.create!(hits: 1)
      TnCounter.create!(hits: 2)
    end
    Saci::Tenant.with_tenant(2) { TnCounter.create!(hits: 5) }
    Saci::Tenant.with_tenant(1) { TnCounter.sum(:hits).should eq(3.0) }
    Saci::Tenant.with_tenant("2") { TnCounter.pluck(:hits).should eq([5] of Saci::Record::Value) }
    Saci::Tenant.with_tenant(2_i64) { TnCounter.all.first!.account_id.should eq(2_i64) }

    org_a = UUID.random
    org_b = UUID.random
    Saci::Tenant.with_tenant(org_a) { TnToken.create!(value: "a") }
    Saci::Tenant.with_tenant(org_b) { TnToken.create!(value: "b") }
    Saci::Tenant.with_tenant(org_a) do
      TnToken.pluck(:value).should eq(["a"] of Saci::Record::Value)
      TnToken.all.first!.org_id.should eq(org_a)
    end
    Saci::Tenant.with_tenant(org_b.to_s) { TnToken.pluck(:value).should eq(["b"] of Saci::Record::Value) }
  end

  it "accepts a record as the tenant" do
    city = TnMunicipality.find("3509502")
    Saci::Tenant.with_tenant(city) do
      Saci::Tenant.current.should eq("3509502")
      TnSchool.pluck(:name).should eq(["B1"] of Saci::Record::Value)
    end
  end

  it "runs jobs in the tenant they were enqueued in" do
    TnTenantJob.seen.clear
    Saci::Job.with_adapter(:test) do
      Saci::Job.clear_enqueued!
      Saci::Tenant.with_tenant("1234567") { TnTenantJob.perform_later({n: 1}) }
      TnTenantJob.perform_later({n: 2})
      jobs = Saci::Job.enqueued_jobs
      jobs[0][:payload].should eq(%({"n":1}))
      jobs[0][:tenant].should eq("1234567")
      jobs[1][:tenant].should be_nil
      Saci::Job.clear_enqueued!
    end

    Saci::Job.with_adapter(:async) do
      Saci::Tenant.with_tenant("3509502") { TnTenantJob.perform_later({n: 3}) }
      50.times do
        break unless TnTenantJob.seen.empty?
        sleep 10.milliseconds
      end
    end
    TnTenantJob.seen.should eq([%(3:"3509502":1)])

    TnTenantJob.seen.clear
    wrapped = Saci::Tenant.with_tenant("1234567") { Saci::Tenant.wrap_job_payload(%({"n":4})) }
    Saci::Job.execute(TnTenantJob, wrapped)
    Saci::Job.perform_now(TnTenantJob, wrapped)
    TnTenantJob.seen.should eq([%(4:"1234567":2), %(4:"1234567":2)])
    Saci::Tenant.current?.should be_nil
  end

  it "sets the tenant per request and clears it afterwards" do
    router = Saci::Router.new.draw do |r|
      r.get "/schools", TnController, :index
      r.get "/peek", TnController, :peek
      r.get "/bare", TnBareController, :show
      r.get "/leak", TnBareController, :leak
    end
    Saci::TestSession.serve(router) do |session|
      resp = session.get("/schools", HTTP::Headers{"X-City" => "1234567"})
      resp.status_code.should eq(200)
      resp.body.should eq(%("1234567"|A1,A2))
      session.get("/peek").body.should eq("nil")
      session.get("/schools").status_code.should eq(500)
      session.get("/bare?city=3509502").body.should eq("1")
      session.get("/leak").body.should eq("nil")
    end
    Saci::Tenant.current?.should be_nil
  end
end

{% if env("PG_URL") %}
  class TnPgDoc < Saci::Record::Base
    table "tn_pg_docs"
    column id : Int64, primary: true
    column org_id : UUID
    column title : String
    acts_as_tenant :org_id
  end

  describe "acts_as_tenant on PostgreSQL" do
    it "scopes by a native uuid column, including joins and upserts" do
      db = Saci::Record.establish_connection("tenant_pg", ENV["PG_URL"])
      begin
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS tn_pg_docs")
        Saci::Record.exec_compat(db, "CREATE TABLE tn_pg_docs (id BIGSERIAL PRIMARY KEY, org_id uuid NOT NULL, title text)")
        Saci::Record.connected_to("tenant_pg") do
          org_a = UUID.random
          org_b = UUID.random
          Saci::Tenant.with_tenant(org_a) { TnPgDoc.create!(title: "a1"); TnPgDoc.create!(title: "a2") }
          Saci::Tenant.with_tenant(org_b) { TnPgDoc.insert_all([{title: "b1"}]) }
          Saci::Tenant.with_tenant(org_a) do
            TnPgDoc.count.should eq(2)
            TnPgDoc.where(title: "a1").invert_where.pluck(:title).should eq(["a2"] of Saci::Record::Value)
          end
          b1 = Saci::Tenant.with_tenant(org_b) { TnPgDoc.all.first! }
          Saci::Tenant.with_tenant(org_a) do
            TnPgDoc.upsert_all([{id: b1.id, title: "stolen"}])
            expect_raises(Saci::Record::RecordNotFound) { TnPgDoc.find(b1.id) }
          end
          Saci::Tenant.with_tenant(org_b.to_s) { TnPgDoc.find(b1.id).title.should eq("b1") }
          expect_raises(Saci::Tenant::NoTenantSet) { TnPgDoc.count }
          Saci::Tenant.without_tenant { TnPgDoc.count.should eq(3) }
        end
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS tn_pg_docs")
      end
    end
  end
{% else %}
  pending "acts_as_tenant on PostgreSQL (set PG_URL at compile time)" do
    raise "needs PG_URL"
  end
{% end %}
