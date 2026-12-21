require "spec"
require "../src/saci"
require "../src/saci/n_plus_one/spec"
require "./support/spec_tmp"

class NpAuthor < Saci::Record::Base
  column id : Int64, primary: true
  column name : String

  has_many :np_posts
end

class NpPost < Saci::Record::Base
  column id : Int64, primary: true
  column title : String
  column np_author_id : Int64

  belongs_to :np_author
  has_many :np_comments
end

class NpComment < Saci::Record::Base
  column id : Int64, primary: true
  column body : String
  column np_post_id : Int64

  belongs_to :np_post
end

class NpSpecController < Saci::Controller
  def index
    titles = NpPost.all.to_a.map { |p| "#{p.title} by #{p.np_author.try(&.name)}" }
    render html: "<html><body><p>#{titles.join(", ")}</p></body></html>"
  end
end

private def np_seed : Nil
  2.times do |a|
    author = NpAuthor.create!(name: "a#{a}")
    2.times do |p|
      post = NpPost.create!(title: "p#{a}#{p}", np_author_id: author.id)
      NpComment.create!(body: "c", np_post_id: post.id)
    end
  end
end

private def np_kinds(warnings) : Array(String)
  warnings.map { |w| "#{w.kind} #{w.model}##{w.association}" }
end

describe Saci::NPlusOne do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_n_plus_one_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE np_authors (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE np_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT, np_author_id INTEGER)")
    db.exec("CREATE TABLE np_comments (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT, np_post_id INTEGER)")
  end

  after_all do
    Saci::Record.connection.close
  end

  before_each do
    Saci::Record.clean_database!
    np_seed
    Saci::NPlusOne.enable!(log: false)
  end

  after_each do
    Saci::NPlusOne.disable!
    Saci::NPlusOne.reset_settings!
  end

  it "reports a belongs_to loaded per record, once, with the app call site" do
    warnings = Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }
    np_kinds(warnings).should eq(["NPlusOne NpPost#np_author"])
    warnings.first.call_site.first.should start_with("spec/n_plus_one_spec.cr:#{__LINE__ - 2}:")
    warnings.first.advice.should contain("includes(:np_author)")
  end

  it "reports a has_many loaded per record" do
    warnings = Saci::NPlusOne.track { NpAuthor.all.to_a.each { |a| a.np_posts.to_a } }
    np_kinds(warnings).should eq(["NPlusOne NpAuthor#np_posts"])
  end

  it "reports an N+1 made of first calls" do
    warnings = Saci::NPlusOne.track { NpAuthor.all.to_a.each { |a| a.np_posts.first } }
    np_kinds(warnings).should eq(["NPlusOne NpAuthor#np_posts"])
  end

  it "stays quiet with includes" do
    Saci::NPlusOne.track { NpPost.includes(:np_author).to_a.each(&.np_author) }.should be_empty
  end

  it "stays quiet for a record loaded alone" do
    id = NpPost.all.to_a.first.id
    Saci::NPlusOne.track { NpPost.find(id).np_author }.should be_empty
  end

  it "does not count the inverse of a loaded association" do
    Saci::NPlusOne.track { NpAuthor.includes(:np_posts).to_a.each { |a| a.np_posts.each(&.np_author) } }.should be_empty
  end

  it "reports children of a preload loading their own association" do
    warnings = Saci::NPlusOne.track do
      NpAuthor.includes(:np_posts).to_a.each { |a| a.np_posts.each { |p| p.np_comments.to_a } }
    end
    np_kinds(warnings).should eq(["NPlusOne NpPost#np_comments"])
  end

  it "reports eager loading nobody reads" do
    warnings = Saci::NPlusOne.track { NpAuthor.includes(:np_posts).to_a }
    np_kinds(warnings).should eq(["UnusedEagerLoading NpAuthor#np_posts"])
    warnings.first.advice.should contain("Remove `includes(:np_posts)`")
  end

  it "reports counts per record" do
    warnings = Saci::NPlusOne.track { NpAuthor.all.to_a.each { |a| a.np_posts.size } }
    np_kinds(warnings).should eq(["CounterCache NpAuthor#np_posts"])
  end

  it "joins nested tracks into the outer session" do
    outer = Saci::NPlusOne.track do
      Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }.should be_empty
    end
    outer.size.should eq(1)
  end

  it "follows Saci.spawn into new fibers" do
    warnings = Saci::NPlusOne.track do
      done = Channel(Nil).new
      Saci.spawn do
        NpPost.all.to_a.each(&.np_author)
        done.send(nil)
      end
      done.receive
    end
    np_kinds(warnings).should eq(["NPlusOne NpPost#np_author"])
  end

  it "ignores allowed cases" do
    Saci::NPlusOne.allow(:n_plus_one, "NpPost", "np_author")
    Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }.should be_empty
  end

  it "allows with wildcards" do
    Saci::NPlusOne.allow(:n_plus_one, model: "NpPost")
    Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }.should be_empty
    Saci::NPlusOne.reset_settings!
    Saci::NPlusOne.allow(association: "np_posts")
    Saci::NPlusOne.track { NpAuthor.all.to_a.each(&.np_posts.to_a) }.should be_empty
    Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }.size.should eq(1)
  end

  it "turns kinds of warnings off and on" do
    Saci::NPlusOne.disable_kind(:counter_cache)
    Saci::NPlusOne.disable_kind(:unused_eager_loading)
    Saci::NPlusOne.kind_enabled?(:counter_cache).should be_false
    Saci::NPlusOne.track { NpAuthor.all.to_a.each(&.np_posts.size) }.should be_empty
    Saci::NPlusOne.track { NpAuthor.includes(:np_posts).to_a }.should be_empty
    Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }.size.should eq(1)
    Saci::NPlusOne.enable_kind(:counter_cache)
    np_kinds(Saci::NPlusOne.track { NpAuthor.all.to_a.each(&.np_posts.size) }).should eq(["CounterCache NpAuthor#np_posts"])
  end

  it "filters call-site frames" do
    Saci::NPlusOne.stacktrace_excludes = ["n_plus_one_spec.cr"]
    warnings = Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }
    warnings.first.call_site.should be_empty
    Saci::NPlusOne.stacktrace_excludes = [] of String
    Saci::NPlusOne.stacktrace_includes = [/spec_helper_that_is_not_there/]
    warnings = Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }
    warnings.first.call_site.first.should start_with("spec/n_plus_one_spec.cr")
  end

  it "raises at the end of the unit when raise_errors is on" do
    Saci::NPlusOne.enable!(raise_errors: true, log: false)
    ex = expect_raises(Saci::NPlusOne::Detected) do
      Saci::NPlusOne.track { NpPost.all.to_a.each(&.np_author) }
    end
    ex.warnings.size.should eq(1)
    ex.message.not_nil!.should contain("NpPost#np_author")
  end

  it "tracks every request once enabled" do
    found = [] of Saci::NPlusOne::Warning
    Saci::NPlusOne.on_detection { |warnings| found.concat(warnings) }
    router = Saci::Router.new.draw { |r| r.get "/np", NpSpecController, :index }
    Saci::TestSession.serve(router) { |app| app.get("/np").status_code.should eq(200) }
    np_kinds(found).should eq(["NPlusOne NpPost#np_author"])
    found.first.unit.should eq("request NpSpecController#index")
    found.first.call_site.none? { |frame| frame.includes?("__saci_") || frame.ends_with?("in '->'") }.should be_true
  end

  it "does nothing once disabled" do
    Saci::NPlusOne.disable!
    found = [] of Saci::NPlusOne::Warning
    Saci::NPlusOne.on_detection { |warnings| found.concat(warnings) }
    Saci::Task.define("np:spec") { NpPost.all.to_a.each(&.np_author) }
    Saci::Task.run("np:spec")
    found.should be_empty
  ensure
    Saci::Task.reset!
  end

  it "fails a spec example through check_example" do
    ex = expect_raises(Spec::AssertionFailed) do
      Saci::NPlusOne.check_example("example", "spec/x_spec.cr", 3) { NpPost.all.to_a.each(&.np_author) }
    end
    ex.message.not_nil!.should contain("N+1 query")
    Saci::NPlusOne.check_example("clean", "spec/x_spec.cr", 4) { NpPost.includes(:np_author).to_a.each(&.np_author) }
  end
end

describe Saci::NPlusOne::Middleware do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_n_plus_one_mw_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE np_authors (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE np_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT, np_author_id INTEGER)")
    db.exec("CREATE TABLE np_comments (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT, np_post_id INTEGER)")
    np_seed
  end

  after_all do
    Saci::Record.connection.close
  end

  before_each { Saci::NPlusOne.enable!(log: false) }
  after_each { Saci::NPlusOne.disable! }

  it "adds a footer with the CSP nonce to HTML pages" do
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    response.saci_csp_nonce = "abc123"
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/np"), response)
    middleware = Saci::NPlusOne::Middleware.new
    middleware.next = ->(ctx : HTTP::Server::Context) do
      ctx.response.content_type = "text/html"
      NpPost.all.to_a.each(&.np_author)
      ctx.response.print "<html><body><p>hi</p></body></html>"
      nil
    end
    middleware.call(context)
    response.close
    body = io.to_s
    body.should contain(%(<style nonce="abc123">))
    body.should contain("NpPost#np_author")
    body.index("saci-n-plus-one").not_nil!.should be < body.index("</body>").not_nil!
  end

  it "puts the warnings of JSON responses in a header" do
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/json"), response)
    middleware = Saci::NPlusOne::Middleware.new
    middleware.next = ->(ctx : HTTP::Server::Context) do
      ctx.response.content_type = "application/json"
      NpPost.all.to_a.each(&.np_author)
      ctx.response.print %({"ok":true})
      nil
    end
    middleware.call(context)
    header = response.headers[Saci::NPlusOne::HEADER]
    lines = Array(String).from_json(header)
    lines.size.should eq(1)
    lines.first.should start_with("N+1 query: NpPost#np_author")
    lines.first.should contain("spec/n_plus_one_spec.cr")
    response.close
    io.to_s.should contain(%({"ok":true}))
    io.to_s.should_not contain("saci-n-plus-one")
  end

  it "puts the warnings of bodiless responses in a header" do
    response = HTTP::Server::Response.new(IO::Memory.new)
    context = HTTP::Server::Context.new(HTTP::Request.new("DELETE", "/x"), response)
    middleware = Saci::NPlusOne::Middleware.new
    middleware.next = ->(ctx : HTTP::Server::Context) do
      ctx.response.status = :no_content
      NpPost.all.to_a.each(&.np_author)
      nil
    end
    middleware.call(context)
    response.headers[Saci::NPlusOne::HEADER]?.should_not be_nil
  end

  it "leaves clean pages, other bodies and disabled outputs alone" do
    {"text/html", "text/plain"}.each do |type|
      io = IO::Memory.new
      response = HTTP::Server::Response.new(io)
      context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/x"), response)
      middleware = Saci::NPlusOne::Middleware.new
      middleware.next = ->(ctx : HTTP::Server::Context) do
        ctx.response.content_type = type
        NpPost.all.to_a.each(&.np_author) if type == "text/plain"
        ctx.response.print "<html><body>ok</body></html>"
        nil
      end
      middleware.call(context)
      response.headers[Saci::NPlusOne::HEADER]?.should be_nil
      response.close
      io.to_s.should_not contain("saci-n-plus-one")
      io.to_s.should contain("<body>ok</body>")
    end

    response = HTTP::Server::Response.new(IO::Memory.new)
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/json"), response)
    middleware = Saci::NPlusOne::Middleware.new(headers: false)
    middleware.next = ->(ctx : HTTP::Server::Context) do
      ctx.response.content_type = "application/json"
      NpPost.all.to_a.each(&.np_author)
      ctx.response.print "{}"
      nil
    end
    middleware.call(context)
    response.headers[Saci::NPlusOne::HEADER]?.should be_nil
  end
end

describe Saci::BacktraceCleaner do
  after_each { Saci::BacktraceCleaner.remove_silencers! }

  it "stops at __saci_dispatch_ frames and drops the trailing router wrapper" do
    frames = [
      "spec/n_plus_one_spec.cr:10:5 in 'index'",
      "spec/controllers/np_spec_controller.cr:1:1 in '__saci_dispatch_NpSpecController'",
      "spec/controllers/np_spec_controller.cr:1:1 in '->'",
      "spec/n_plus_one_spec.cr:20:1 in 'after_dispatch'",
    ]
    Saci::BacktraceCleaner.clean(frames).should eq([
      "spec/n_plus_one_spec.cr:10:5 in 'index'",
    ])
  end

  it "drops other __saci_ helper frames but keeps normal frames after them" do
    frames = [
      "spec/n_plus_one_spec.cr:10:5 in 'index'",
      "spec/n_plus_one_spec.cr:11:3 in '__saci_apply_params_wrapper'",
      "spec/n_plus_one_spec.cr:12:3 in '__saci_chain_for_NpSpecController'",
      "spec/n_plus_one_spec.cr:13:3 in 'render'",
      "spec/n_plus_one_spec.cr:14:3 in '__saci_dispatch_NpSpecController'",
      "spec/n_plus_one_spec.cr:15:3 in '->'",
      "spec/n_plus_one_spec.cr:16:3 in 'serve'",
    ]
    Saci::BacktraceCleaner.clean(frames).should eq([
      "spec/n_plus_one_spec.cr:10:5 in 'index'",
      "spec/n_plus_one_spec.cr:13:3 in 'render'",
    ])
  end

  it "only matches method names in backtrace syntax" do
    frames = [
      "spec/__saci_dispatch_fake.cr:1:1 in 'real_action'",
      "spec/n_plus_one_spec.cr:2:1 in 'not__saci_helper'",
      "spec/n_plus_one_spec.cr:3:1 in '__saci_dispatch_FakeController'",
      "spec/n_plus_one_spec.cr:4:1 in 'after'",
    ]
    Saci::BacktraceCleaner.clean(frames).should eq([
      "spec/__saci_dispatch_fake.cr:1:1 in 'real_action'",
      "spec/n_plus_one_spec.cr:2:1 in 'not__saci_helper'",
    ])
  end

  it "does not let a dispatch frame back in through includes" do
    frames = [
      "spec/n_plus_one_spec.cr:1:1 in '__saci_dispatch_X'",
      "spec/n_plus_one_spec.cr:2:1 in 'app'",
    ]
    Saci::BacktraceCleaner.clean(frames, includes: ["spec/"] of String | Regex).should be_empty
  end
end
