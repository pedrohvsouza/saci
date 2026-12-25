require "spec"
require "weak_ref"
require "../src/saci"
require "../src/saci/audit"
require "../src/saci/testing"
require "./support/spec_tmp"

Saci.enable_multithreading!

class FiberStateMarker
end

class FiberStateCurrent < Saci::CurrentAttributes
  attribute token : String?
  attribute count : Int64?
  attribute marker : FiberStateMarker?
end

class FiberStateChildCurrent < FiberStateCurrent
  attribute extra : String?
end

class FiberForwardCurrent < Saci::CurrentAttributes
  attribute later : FiberForwardLater?
end

class FiberForwardLater
end

FIBER_STATE_DB_PATH        = "#{SPEC_TMP}/fiber_state_record_test.db"
FIBER_STATE_SECONDARY_PATH = "#{SPEC_TMP}/fiber_state_record_secondary.db"
FIBER_STATE_TERTIARY_PATH  = "#{SPEC_TMP}/fiber_state_record_tertiary.db"

def fs_run_fibers(count : Int32, &block : Int32 -> T) : Array(T | Exception) forall T
  done = Channel(Tuple(Int32, T | Exception)).new(count)
  count.times do |i|
    spawn do
      result = begin
        block.call(i)
      rescue ex
        ex
      end
      done.send({i, result})
    end
  end
  collected = Array(Tuple(Int32, T | Exception)).new(count) { done.receive }
  collected.sort_by(&.[0]).map(&.[1])
end

def fs_join(fiber : Fiber) : Nil
  while !fiber.dead?
    Fiber.yield
  end
end

def fs_current_marker_ref : WeakRef(FiberStateMarker)
  done = Channel(WeakRef(FiberStateMarker)).new
  spawn do
    marker = FiberStateMarker.new
    FiberStateCurrent.marker = marker
    done.send(WeakRef.new(marker))
  end
  weak = done.receive
  sleep 5.milliseconds
  weak
end

def fs_zone_ref : WeakRef(Saci::TimeZone)
  done = Channel(WeakRef(Saci::TimeZone)).new
  spawn do
    zone = Saci::TimeZone.find("Asia/Tokyo")
    Saci::TimeZone.current = zone
    done.send(WeakRef.new(zone))
  end
  weak = done.receive
  sleep 5.milliseconds
  weak
end

def fs_csrf_request_ref : WeakRef(HTTP::Request)
  done = Channel(WeakRef(HTTP::Request)).new
  spawn do
    request = HTTP::Request.new("GET", "/leak")
    Saci::CSRF.cookie_token(request)
    done.send(WeakRef.new(request))
  end
  weak = done.receive
  sleep 5.milliseconds
  weak
end

def fs_authorization_context_ref : WeakRef(Saci::Authorization::Context)
  done = Channel(WeakRef(Saci::Authorization::Context)).new
  spawn do
    context = Saci::Authorization.context
    done.send(WeakRef.new(context))
  end
  weak = done.receive
  sleep 5.milliseconds
  weak
end

def fs_audit_context_ref : WeakRef(Saci::Audit::Context)
  done = Channel(WeakRef(Saci::Audit::Context)).new
  spawn do
    context = Saci::Audit.context
    done.send(WeakRef.new(context))
  end
  weak = done.receive
  sleep 5.milliseconds
  weak
end

def fs_mailer_context_ref : WeakRef(Saci::Mailer::Context)
  done = Channel(WeakRef(Saci::Mailer::Context)).new
  spawn do
    context = Saci::Mailer::Context.new
    Saci::Mailer::Context.push(context)
    done.send(WeakRef.new(context))
  end
  weak = done.receive
  sleep 5.milliseconds
  weak
end

def fs_after_commit_marker_ref(db : DB::Database) : WeakRef(FiberStateMarker)
  done = Channel(WeakRef(FiberStateMarker)).new
  spawn do
    marker = FiberStateMarker.new
    Saci::Record.defer_after_commit(db) { marker; nil }
    done.send(WeakRef.new(marker))
  end
  weak = done.receive
  sleep 5.milliseconds
  weak
end

describe "Saci::CurrentAttributes fiber storage" do
  after_each do
    FiberStateCurrent.reset
    FiberStateChildCurrent.reset
    Saci::Current.reset
  end

  it "keeps the public API including nil and unset values" do
    FiberStateCurrent.token_set?.should be_false
    FiberStateCurrent.token?.should be_nil
    expect_raises(Saci::CurrentAttributes::MissingAttribute, "Current.token is not set") do
      FiberStateCurrent.token
    end

    FiberStateCurrent.token = nil
    FiberStateCurrent.token_set?.should be_true
    FiberStateCurrent.token?.should be_nil
    FiberStateCurrent.token.should be_nil

    FiberStateCurrent.token = "abc"
    FiberStateCurrent.count?.should be_nil
    FiberStateCurrent.count_set?.should be_false
    FiberStateCurrent.token.should eq("abc")

    FiberStateCurrent.reset_token
    FiberStateCurrent.token_set?.should be_false
    FiberStateCurrent.token?.should be_nil
  end

  it "restores previous values around set blocks including on raise" do
    FiberStateCurrent.token = "outer"
    FiberStateCurrent.set(token: "inner", count: 3_i64) do
      FiberStateCurrent.token.should eq("inner")
      FiberStateCurrent.count.should eq(3_i64)
      FiberStateCurrent.set(token: "nested") do
        FiberStateCurrent.token.should eq("nested")
        FiberStateCurrent.count.should eq(3_i64)
      end
      FiberStateCurrent.token.should eq("inner")
    end
    FiberStateCurrent.token.should eq("outer")
    FiberStateCurrent.count_set?.should be_false

    expect_raises(Exception, "boom") do
      FiberStateCurrent.set(token: "raising") do
        FiberStateCurrent.token.should eq("raising")
        raise "boom"
      end
    end
    FiberStateCurrent.token.should eq("outer")
  end

  it "resets one class or every class on the current fiber only" do
    FiberStateCurrent.token = "t"
    FiberStateChildCurrent.extra = "child-extra"
    Saci::Current.request_id = "req"

    FiberStateCurrent.reset
    FiberStateCurrent.token_set?.should be_false
    FiberStateChildCurrent.token_set?.should be_false
    FiberStateChildCurrent.extra?.should eq("child-extra")
    Saci::Current.request_id?.should eq("req")

    FiberStateChildCurrent.token = "inherited-slot"
    FiberStateChildCurrent.reset
    FiberStateChildCurrent.extra_set?.should be_false
    FiberStateChildCurrent.token?.should eq("inherited-slot")

    Saci::Current.request_id = "req-2"
    FiberStateCurrent.reset_all!
    FiberStateCurrent.token_set?.should be_false
    FiberStateChildCurrent.extra_set?.should be_false
    Saci::Current.request_id?.should be_nil
  end

  it "resolves attribute types declared later in the program" do
    later = FiberForwardLater.new
    FiberForwardCurrent.later = later
    FiberForwardCurrent.later?.should eq(later)
    FiberForwardCurrent.later.should eq(later)
    FiberForwardCurrent.reset
    FiberForwardCurrent.later_set?.should be_false
  end

  it "keeps attributes isolated across fibers under multithreading" do
    results = fs_run_fibers(24) do |i|
      FiberStateCurrent.token = "t-#{i}"
      FiberStateCurrent.count = i.to_i64
      Saci::Current.request_id = "r-#{i}"
      sleep 10.milliseconds
      {FiberStateCurrent.token?, FiberStateCurrent.count?, Saci::Current.request_id?}
    end
    results.map(&.as(Tuple(String?, Int64?, String?))).each_with_index do |result, i|
      result.should eq({"t-#{i}", i.to_i64, "r-#{i}"})
    end
  end

  it "captures and clears attributes for Saci.spawn" do
    FiberStateChildCurrent.token = "parent-token"
    FiberStateChildCurrent.extra = "parent-extra"
    Saci::Current.request_id = "parent-req"
    seen = Channel(Tuple(String?, String?, String?)).new
    fiber = Saci.spawn do
      seen.send({FiberStateChildCurrent.token?, FiberStateChildCurrent.extra?, Saci::Current.request_id?})
      FiberStateChildCurrent.token = "child-token"
      Saci::Current.request_id = "child-req"
    end
    seen.receive.should eq({"parent-token", "parent-extra", "parent-req"})
    fs_join(fiber)
    FiberStateChildCurrent.token?.should eq("parent-token")
    Saci::Current.request_id?.should eq("parent-req")
  end
end

describe "Saci::TimeZone fiber storage" do
  before_each { Saci::TimeZone.clear! }

  after_each do
    Saci::TimeZone.reset_default!
    Saci::TimeZone.clear!
  end

  it "keeps zones isolated across fibers under multithreading" do
    zones = ["Asia/Tokyo", "Europe/Paris", "America/New_York", "UTC"]
    results = fs_run_fibers(24) do |i|
      name = zones[i % zones.size]
      Saci::TimeZone.with_zone(name) do
        Saci::TimeZone.with_zone("Europe/London") do
          sleep 5.milliseconds
        end
        sleep 10.milliseconds
        Saci::TimeZone.current.name
      end
    end
    results.map(&.as(String)).each_with_index do |name, i|
      name.should eq(zones[i % zones.size])
    end
    Saci::TimeZone.fiber_zone?.should be_nil
  end

  it "restores the previous zone and clears on raise" do
    Saci::TimeZone.current = "Asia/Tokyo"
    Saci::TimeZone.with_zone("Europe/Paris") do
      Saci::TimeZone.current.name.should eq("Europe/Paris")
      expect_raises(Exception, "boom") do
        Saci::TimeZone.with_zone("UTC") do
          Saci::TimeZone.current.name.should eq("UTC")
          raise "boom"
        end
      end
      Saci::TimeZone.current.name.should eq("Europe/Paris")
    end
    Saci::TimeZone.current.name.should eq("Asia/Tokyo")
    Saci::TimeZone.clear!
    Saci::TimeZone.fiber_zone?.should be_nil
  end
end

describe "Saci::Authorization and Saci::Audit fiber contexts" do
  after_each do
    Saci::Authorization.clear_context!
    Saci::Audit.clear_context!
  end

  it "isolates authorization contexts across fibers" do
    results = fs_run_fibers(24) do |i|
      Saci::Authorization.with_context(roles: ["role-#{i}"]) do
        sleep 10.milliseconds
        {Saci::Authorization.current_roles.to_a, Saci::Authorization.current_user.nil?}
      end
    end
    results.map(&.as(Tuple(Array(String), Bool))).each_with_index do |result, i|
      result.should eq({["role-#{i}"], true})
    end
    Saci::Authorization.current_roles.should be_empty
  end

  it "restores authorization context and clears it" do
    Saci::Authorization.current_roles = ["admin"]
    Saci::Authorization.with_context(roles: ["editor"]) do
      Saci::Authorization.current_roles.to_a.should eq(["editor"])
      expect_raises(Exception, "boom") do
        Saci::Authorization.with_context(roles: [] of String) { raise "boom" }
      end
      Saci::Authorization.current_roles.to_a.should eq(["editor"])
    end
    Saci::Authorization.current_roles.to_a.should eq(["admin"])
    Saci::Authorization.clear_context!
    Saci::Authorization.current_roles.should be_empty
  end

  it "isolates audit contexts across fibers" do
    results = fs_run_fibers(24) do |i|
      Saci::Audit.with_context(
        user_id: i.to_i64,
        tenant_id: (i + 100).to_i64,
        metadata: {"i" => JSON::Any.new(i.to_i64)},
      ) do
        sleep 10.milliseconds
        {Saci::Audit.current_user_id, Saci::Audit.current_tenant_id, Saci::Audit.metadata["i"].as_i.to_i64}
      end
    end
    results.map(&.as(Tuple(Int64?, Int64?, Int64))).each_with_index do |result, i|
      result.should eq({i.to_i64, (i + 100).to_i64, i.to_i64})
    end
    Saci::Audit.current_user_id.should be_nil
    Saci::Audit.current_tenant_id.should be_nil
  end

  it "restores audit context and clears it" do
    Saci::Audit.with_context(user_id: 7_i64, tenant_id: 9_i64, metadata: {"a" => JSON::Any.new("x")}) do
      Saci::Audit.current_user_id.should eq(7_i64)
      expect_raises(Exception, "boom") do
        Saci::Audit.with_context(user_id: 1_i64) { raise "boom" }
      end
      Saci::Audit.current_user_id.should eq(7_i64)
      Saci::Audit.current_tenant_id.should eq(9_i64)
      Saci::Audit.metadata["a"].as_s.should eq("x")
    end
    Saci::Audit.current_user_id.should be_nil
    Saci::Audit.clear_context!
    Saci::Audit.metadata.should be_empty
  end
end

describe "EventReporter fiber context" do
  after_each { Fiber.current.__saci_event_context = nil }

  it "isolates contexts across fibers under multithreading" do
    results = fs_run_fibers(24) do |i|
      Saci.event.with_context({"trace" => "t-#{i}"}) do
        Saci.event.with_context({"step" => "s-#{i}"}) do
          sleep 5.milliseconds
        end
        sleep 10.milliseconds
        ctx = Saci.event.context
        {ctx["trace"]?, ctx["step"]?}
      end
    end
    results.map(&.as(Tuple(String?, String?))).each_with_index do |result, i|
      result.should eq({"t-#{i}", nil})
    end
    Saci.event.context.should be_empty
  end

  it "merges, returns a copy and restores on raise" do
    Saci.event.context = {"trace" => "abc"}
    copy = Saci.event.context
    copy["trace"] = "mutated"
    Saci.event.context["trace"].should eq("abc")

    Saci.event.with_context({"user" => "ada"}) do
      ctx = Saci.event.context
      ctx["trace"].should eq("abc")
      ctx["user"].should eq("ada")
      expect_raises(Exception, "boom") do
        Saci.event.with_context({"inner" => "1"}) { raise "boom" }
      end
      Saci.event.context["inner"]?.should be_nil
      Saci.event.context["user"].should eq("ada")
    end
    Saci.event.context["user"]?.should be_nil
  end
end

describe "Saci::Mailer::Context fiber stack" do
  after_each { Saci::Mailer::Context.pop(Saci::Mailer::Context.current.not_nil!) if Saci::Mailer::Context.current }

  it "isolates contexts across fibers under multithreading" do
    results = fs_run_fibers(24) do |i|
      context = Saci::Mailer::Context.new(action: "action-#{i}")
      Saci::Mailer::Context.with(context) do
        sleep 10.milliseconds
        current = Saci::Mailer::Context.current
        {Saci::Mailer::Context.current.try(&.action), current.try(&.same?(context))}
      end
    end
    results.map(&.as(Tuple(String?, Bool?))).each_with_index do |result, i|
      result.should eq({"action-#{i}", true})
    end
    Saci::Mailer::Context.current.should be_nil
  end

  it "supports nested push/pop and clears on block raise" do
    outer = Saci::Mailer::Context.new(action: "outer")
    inner = Saci::Mailer::Context.new(action: "inner")
    Saci::Mailer::Context.push(outer)
    Saci::Mailer::Context.push(inner)
    Saci::Mailer::Context.current.try(&.action).should eq("inner")
    Saci::Mailer::Context.pop(inner)
    Saci::Mailer::Context.current.try(&.action).should eq("outer")
    Saci::Mailer::Context.pop(outer)
    Saci::Mailer::Context.current.should be_nil

    expect_raises(Exception, "boom") do
      Saci::Mailer::Context.with(outer) { raise "boom" }
    end
    Saci::Mailer::Context.current.should be_nil
  end
end

describe "Saci::Record per-fiber state" do
  before_all do
    Dir.mkdir_p(SPEC_TMP)
    [FIBER_STATE_DB_PATH, FIBER_STATE_SECONDARY_PATH, FIBER_STATE_TERTIARY_PATH].each do |path|
      File.delete(path) if File.exists?(path)
    end
    Saci::Record.connect("sqlite3://#{FIBER_STATE_DB_PATH}")
    Saci::Record.establish_connection("fiber_secondary", "sqlite3://#{FIBER_STATE_SECONDARY_PATH}")
    Saci::Record.establish_connection("fiber_tertiary", "sqlite3://#{FIBER_STATE_TERTIARY_PATH}")
  end

  after_all do
    Saci::Record.remove_connection("fiber_tertiary")
    Saci::Record.remove_connection("fiber_secondary")
  end

  it "nests no_touching and restores on raise" do
    Saci::Record.no_touching?.should be_false
    Saci::Record.no_touching do
      Saci::Record.no_touching?.should be_true
      Saci::Record.no_touching do
        Saci::Record.no_touching?.should be_true
      end
      Saci::Record.no_touching?.should be_true
    end
    Saci::Record.no_touching?.should be_false

    expect_raises(Exception, "boom") do
      Saci::Record.no_touching do
        Saci::Record.no_touching?.should be_true
        raise "boom"
      end
    end
    Saci::Record.no_touching?.should be_false
  end

  it "isolates no_touching and unscoped state across fibers" do
    results = fs_run_fibers(24) do |i|
      if i.even?
        Saci::Record.no_touching do
          Saci::Record.without_default_scope("FiberModel#{i}") do
            sleep 10.milliseconds
            {
              Saci::Record.no_touching?,
              Saci::Record.default_scope_skipped?("FiberModel#{i}"),
              Saci::Record.default_scope_skipped?("OtherModel#{i}"),
            }
          end
        end
      else
        sleep 5.milliseconds
        {
          Saci::Record.no_touching?,
          Saci::Record.default_scope_skipped?("FiberModel#{i}"),
          Saci::Record.default_scope_skipped?("OtherModel#{i}"),
        }
      end
    end
    results.map(&.as(Tuple(Bool, Bool, Bool))).each_with_index do |result, i|
      if i.even?
        result.should eq({true, true, false})
      else
        result.should eq({false, false, false})
      end
    end
    Saci::Record.no_touching?.should be_false
    Saci::Record.default_scope_skipped?("FiberModel0").should be_false
  end

  it "nests connected_to and restores on raise" do
    Saci::Record.current_database_name.should eq("primary")
    Saci::Record.connected_to("fiber_secondary") do
      Saci::Record.current_database_name.should eq("fiber_secondary")
      Saci::Record.connected_to("fiber_tertiary") do
        Saci::Record.current_database_name.should eq("fiber_tertiary")
      end
      Saci::Record.current_database_name.should eq("fiber_secondary")
    end
    Saci::Record.current_database_name.should eq("primary")

    expect_raises(Exception, "boom") do
      Saci::Record.connected_to("fiber_secondary") do
        Saci::Record.current_database_name.should eq("fiber_secondary")
        raise "boom"
      end
    end
    Saci::Record.current_database_name.should eq("primary")
  end

  it "isolates connected_to across fibers" do
    results = fs_run_fibers(24) do |i|
      if i.even?
        Saci::Record.connected_to("fiber_secondary") do
          sleep 10.milliseconds
          Saci::Record.current_database_name
        end
      else
        sleep 5.milliseconds
        Saci::Record.current_database_name
      end
    end
    results.map(&.as(String)).each_with_index do |result, i|
      result.should eq(i.even? ? "fiber_secondary" : "primary")
    end
    Saci::Record.current_database_name.should eq("primary")
  end

  it "isolates transaction stacks and after_commit hooks across fibers" do
    db = Saci::Record.connection.as(DB::Database)
    results = fs_run_fibers(8) do |i|
      inner = Saci::Record.transaction_on(db) do |conn|
        Saci::Record.tx_for_database(db).should eq(conn)
        Saci::Record.transaction_open?.should be_true
        ran = [] of Int32
        Saci::Record.defer_after_commit(db) { ran << i }
        sleep 10.milliseconds
        Saci::Record.__saci_testing_pending_after_commit?(db).should be_true
        Saci::Record.run_after_commit(db)
        {ran, Saci::Record.__saci_testing_pending_after_commit?(db), Saci::Record.transaction_open?}
      end
      {inner, {Saci::Record.transaction_open?, Saci::Record.tx_for_database(db)}}
    end
    results.each_with_index do |raw, i|
      result = raw.as(Tuple(Tuple(Array(Int32), Bool, Bool)?, Tuple(Bool, DB::Connection?)))
      result[0].not_nil!.should eq({[i], false, true})
      result[1].should eq({false, nil})
    end
  end
end

describe "Saci::Testing per-fiber state" do
  it "isolates query counters across fibers and restores nested counts" do
    Saci::Testing::Queries.counting?.should be_false
    value, count = Saci::Testing::Queries.measure do
      Saci::Testing::Queries.counting?.should be_true
      Saci::Testing::Queries.record("A")
      Saci::Testing::Queries.record("B")
      42
    end
    value.should eq(42)
    count.should eq(2)
    Saci::Testing::Queries.counting?.should be_false

    Saci::Testing::Queries.start.should eq(0)
    Saci::Testing::Queries.record("outer")
    _, inner_count = Saci::Testing::Queries.measure do
      Saci::Testing::Queries.record("inner-1")
      Saci::Testing::Queries.record("inner-2")
    end
    inner_count.should eq(2)
    Saci::Testing::Queries.record("outer-2")
    Saci::Testing::Queries.finish.should eq(2)
    Saci::Testing::Queries.counting?.should be_false

    results = fs_run_fibers(24) do |i|
      Saci::Testing::Queries.start
      i.times { Saci::Testing::Queries.record("q") }
      sleep 10.milliseconds
      counting = Saci::Testing::Queries.counting?
      {counting, Saci::Testing::Queries.finish, Saci::Testing::Queries.counting?}
    end
    results.map(&.as(Tuple(Bool, Int32, Bool))).each_with_index do |result, i|
      result.should eq({true, i, false})
    end
  end

  it "isolates time travel across fibers" do
    Saci::Testing.time_traveled?.should be_false
    Saci::Testing.travel_to(Time.utc(2020, 1, 1)) do
      Saci::Testing.time_traveled?.should be_true
      Saci::Testing.travel_to(Time.utc(2021, 1, 1)) do
        Saci::Testing.current_time.should eq(Time.utc(2021, 1, 1))
      end
      Saci::Testing.current_time.should eq(Time.utc(2020, 1, 1))
    end
    Saci::Testing.time_traveled?.should be_false

    results = fs_run_fibers(24) do |i|
      target = Time.utc(2020, 1, 1) + i.hours
      current = Saci::Testing.travel_to(target) do
        sleep 10.milliseconds
        {Saci::Testing.time_traveled?, Saci::Testing.current_time}
      end
      {current[0], current[1], Saci::Testing.time_traveled?}
    end
    results.map(&.as(Tuple(Bool, Time, Bool))).each_with_index do |result, i|
      target = Time.utc(2020, 1, 1) + i.hours
      result.should eq({true, target, false})
    end

    Saci::Testing.travel_to(Time.utc(2001, 1, 1))
    Saci::Testing.current_time.should eq(Time.utc(2001, 1, 1))
    Saci::Testing.travel_back
    Saci::Testing.time_traveled?.should be_false
  end
end

class FiberStateSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

describe "Saci::CSRF fiber state" do
  after_each { Saci::CSRF.reset! }

  it "caches issued tokens per fiber and resets" do
    request = HTTP::Request.new("GET", "/")
    other = HTTP::Request.new("GET", "/other")
    Saci::CSRF.cookie_token(request).should be_nil
    Saci::CSRF.set_cookie(HTTP::Server::Response.new(FiberStateSink.new), "tok-1")
    Saci::CSRF.cookie_token(request).should eq("tok-1")
    Saci::CSRF.cookie_token(other).should be_nil
    Saci::CSRF.reset!
    Saci::CSRF.cookie_token(request).should be_nil
  end

  it "isolates issued/pending tokens across fibers" do
    results = fs_run_fibers(24) do |i|
      request = HTTP::Request.new("GET", "/fiber-#{i}")
      response = HTTP::Server::Response.new(FiberStateSink.new)
      Saci::CSRF.cookie_token(request)
      Saci::CSRF.set_cookie(response, "tok-#{i}")
      sleep 10.milliseconds
      Saci::CSRF.cookie_token(request)
    end
    results.map(&.as(String?)).each_with_index do |result, i|
      result.should eq("tok-#{i}")
    end
  end
end

describe "finished fibers release all per-fiber state" do
  it "leaves no entry in any global store" do
    db = begin
      path = "#{SPEC_TMP}/fiber_state_leak_test.db"
      Dir.mkdir_p(SPEC_TMP)
      File.delete(path) if File.exists?(path)
      Saci::Record.establish_connection("fiber_leak_test", "sqlite3://#{path}")
      Saci::Record.database("fiber_leak_test")
    end

    weak_current = fs_current_marker_ref
    weak_zone = fs_zone_ref
    weak_request = fs_csrf_request_ref
    weak_authorization = fs_authorization_context_ref
    weak_audit = fs_audit_context_ref
    weak_mailer = fs_mailer_context_ref
    weak_hook = fs_after_commit_marker_ref(db)

    400.times { spawn { } }
    sleep 20.milliseconds
    5.times do
      GC.collect
      Fiber.yield
    end

    weak_current.value.should be_nil
    weak_zone.value.should be_nil
    weak_request.value.should be_nil
    weak_authorization.value.should be_nil
    weak_audit.value.should be_nil
    weak_mailer.value.should be_nil
    weak_hook.value.should be_nil

    seen = Channel(Tuple(Bool, Bool, Bool, Bool, Bool, Bool)).new
    fiber = spawn do
      seen.send({
        FiberStateCurrent.token_set?,
        !Saci::TimeZone.fiber_zone?.nil?,
        Saci::Testing::Queries.counting?,
        Saci::Testing.time_traveled?,
        !Saci::Mailer::Context.current.nil?,
        Saci::Authorization.current_roles.any?,
      })
    end
    seen.receive.should eq({false, false, false, false, false, false})
    fs_join(fiber)
    Saci::Record.remove_connection("fiber_leak_test")
  end
end
