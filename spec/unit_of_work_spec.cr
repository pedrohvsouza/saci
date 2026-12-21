require "spec"
require "../src/saci"
require "../src/saci/job"
require "../src/saci/cable_testing"

class UowSpecController < Saci::Controller
  def show
    render text: "ok"
  end
end

class UowSpecJob < Saci::Job::Base
  def perform(payload : JSON::Any) : Nil
  end
end

class UowSpecChannel < Saci::Cable::Channel
  def receive(data)
    transmit({echo: data["n"].as_i})
  end
end

class UowSpecCurrent < Saci::CurrentAttributes
  attribute tag : String?
end

private def uow_record(&) : Array(String)
  seen = [] of String
  hook = Saci.around_unit_of_work do |kind, name, work|
    seen << "#{kind} #{name}"
    work.call
  end
  begin
    yield
  ensure
    Saci::UnitOfWork.remove(hook)
  end
  seen
end

describe Saci::UnitOfWork do
  after_each { Saci::UnitOfWork.clear! }

  it "runs the work directly without hooks" do
    ran = false
    Saci::UnitOfWork.run(:task, "x") { ran = true }
    ran.should be_true
  end

  it "nests hooks outermost first" do
    order = [] of String
    Saci.around_unit_of_work do |_, _, work|
      order << "outer:before"
      work.call
      order << "outer:after"
    end
    Saci.around_unit_of_work do |kind, name, work|
      order << "inner #{kind} #{name}"
      work.call
    end
    Saci::UnitOfWork.run(:task, "seed") { order << "work" }
    order.should eq(["outer:before", "inner task seed", "work", "outer:after"])
  end

  it "wraps controller actions" do
    router = Saci::Router.new.draw { |r| r.get "/uow", UowSpecController, :show }
    seen = uow_record do
      Saci::TestSession.serve(router) { |app| app.get("/uow").body.should eq("ok") }
    end
    seen.should eq(["request UowSpecController#show"])
  end

  it "wraps job execution" do
    seen = uow_record do
      Saci::Job.with_adapter(:inline) { UowSpecJob.perform_later({} of String => Int32) }
    end
    seen.should eq(["job UowSpecJob"])
  end

  it "wraps Cable subscriptions and messages" do
    router = Saci::Router.new.draw { |r| r.cable "/cable", UowSpecChannel }
    seen = uow_record do
      Saci::TestSession.serve(router) do |app|
        client = app.cable_client
        begin
          identifier = client.subscribe("UowSpecChannel")
          client.send_message(identifier, {n: 3})
          reply = client.next_message
          until reply["message"]?
            reply = client.next_message
          end
          reply["message"]["echo"].as_i.should eq(3)
        ensure
          client.close
        end
      end
    end
    seen.should eq(["channel UowSpecChannel#subscribed", "channel UowSpecChannel#receive"])
  end

  it "wraps tasks" do
    Saci::Task.define("uow:spec", "spec task") { }
    seen = uow_record { Saci::Task.run("uow:spec") }
    seen.should eq(["task uow:spec"])
  ensure
    Saci::Task.reset!
  end
end

describe "Saci.spawn" do
  it "carries Current attributes into the fiber and clears them after" do
    UowSpecCurrent.tag = "request-1"
    seen = Channel(String?).new
    fiber = Saci.spawn do
      seen.send(UowSpecCurrent.tag?)
    end
    seen.receive.should eq("request-1")
    UowSpecCurrent.tag?.should eq("request-1")
    Fiber.yield
    fiber.dead?.should be_true
  ensure
    UowSpecCurrent.reset
  end

  it "carries the fiber's time zone and locale" do
    enforce = Saci::I18n.enforce_available_locales
    Saci::I18n.enforce_available_locales = false
    seen = Channel(Tuple(String, String)).new
    Saci::I18n.with_locale("pt-BR") do
      Saci::TimeZone.with_zone("America/Sao_Paulo") do
        Saci.spawn { seen.send({Saci::Time.zone.name, Saci::I18n.locale}) }
        seen.receive.should eq({"America/Sao_Paulo", "pt-BR"})
      end
    end
    Saci.spawn { seen.send({Saci::Time.zone.name, Saci::I18n.locale}) }
    seen.receive.should eq({Saci::TimeZone.default.name, Saci::I18n.default_locale})
  ensure
    Saci::I18n.enforce_available_locales = enforce.not_nil!
  end

  it "does not leak values the caller did not set" do
    seen = Channel(Bool).new
    Saci.spawn { seen.send(UowSpecCurrent.tag_set?) }
    seen.receive.should be_false
  end
end

describe Saci::BacktraceCleaner do
  after_each { Saci::BacktraceCleaner.remove_silencers! }

  it "keeps app frames and drops framework, shard and stdlib frames" do
    root = Dir.current
    frames = [
      "#{root}/src/saci/record/query.cr:10:5 in 'to_a'",
      "#{root}/lib/db/src/db/statement.cr:93:9 in 'exec'",
      "/usr/share/crystal/src/array.cr:1:1 in 'each'",
      "#{root}/spec/unit_of_work_spec.cr:12:3 in '->'",
      "spec/support/helper.cr:4:1 in 'helper'",
      "?? in '__crystal_main'",
    ]
    Saci::BacktraceCleaner.clean(frames).should eq([
      "spec/unit_of_work_spec.cr:12:3 in '->'",
      "spec/support/helper.cr:4:1 in 'helper'",
    ])
  end

  it "applies silencers" do
    root = Dir.current
    Saci::BacktraceCleaner.clean(
      ["#{root}/lib/kemal/src/route.cr:9:1 in 'call'", "spec/a_spec.cr:1:1 in 'y'", "spec/b_spec.cr:2:1 in 'z'"],
      includes: ["lib/kemal/"] of String | Regex, excludes: [/b_spec/] of String | Regex
    ).should eq(["lib/kemal/src/route.cr:9:1 in 'call'", "spec/a_spec.cr:1:1 in 'y'"])
    Saci::BacktraceCleaner.add_silencer(&.includes?("support/"))
    Saci::BacktraceCleaner.clean(["spec/support/helper.cr:4:1 in 'x'", "spec/a_spec.cr:1:1 in 'y'"]).should eq(["spec/a_spec.cr:1:1 in 'y'"])
  end

  it "drops generated dispatch frames and stops at them" do
    root = Dir.current
    frames = [
      "#{root}/app/controllers/posts_controller.cr:12:5 in 'index'",
      "#{root}/app/controllers/posts_controller.cr:1:1 in '__saci_dispatch_PostsController'",
      "#{root}/app/controllers/posts_controller.cr:1:1 in '->'",
      "#{root}/app/controllers/application_controller.cr:9:1 in 'call_action'",
    ]
    Saci::BacktraceCleaner.clean(frames).should eq([
      "app/controllers/posts_controller.cr:12:5 in 'index'",
    ])

    block_frames = [
      "#{root}/app/controllers/posts_controller.cr:20:7 in 'create'",
      "#{root}/app/controllers/posts_controller.cr:5:1 in '->'",
    ]
    Saci::BacktraceCleaner.clean(block_frames).should eq([
      "app/controllers/posts_controller.cr:20:7 in 'create'",
      "app/controllers/posts_controller.cr:5:1 in '->'",
    ])
  end

  it "finds this spec in a real backtrace" do
    Saci::BacktraceCleaner.clean(caller).any?(&.starts_with?("spec/unit_of_work_spec.cr")).should be_true
  end
end
