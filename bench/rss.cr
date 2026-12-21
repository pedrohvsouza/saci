ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "file_utils"
require "../src/saci"

QUICK = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"

class BenchRssLogBackend < ::Log::Backend
  def initialize
    super(::Log::DispatchMode::Direct)
  end

  def write(entry : ::Log::Entry) : Nil
  end
end

Saci.logger = ::Log.new("saci", BenchRssLogBackend.new, ::Log::Severity::Info)
Saci.log_requests = false

class RssUser < Saci::Record::Base
  table "rss_users"
  column id : Int64, primary: true
  column name : String
  column email : String
end

class RssArticle < Saci::Record::Base
  table "rss_articles"
  column id : Int64, primary: true
  column user_id : Int64
  column title : String
  column body : String
  column score : Int64

  belongs_to :user, class_name: RssUser, foreign_key: user_id
end

module RssBenchSetup
  def self.root : String
    @@root ||= File.join("/tmp/opencode", "saci-rss-bench-#{Process.pid}")
  end

  def self.locale_yaml(locale : String, prefix : String) : String
    String.build do |io|
      io << locale << ":\n"
      io << "  site:\n"
      io << "    title: \"" << prefix << " Bench\"\n"
      io << "    tagline: \"" << prefix << " framework\"\n"
      io << "    footer: \"Copyright %{year}\"\n"
      io << "  home:\n"
      io << "    greeting: \"Welcome, %{name}!\"\n"
      io << "  articles:\n"
      io << "    index: \"" << prefix << " articles\"\n"
      io << "    score:\n"
      io << "      zero: \"no score\"\n"
      io << "      one: \"score %{count}\"\n"
      io << "      other: \"score %{count}\"\n"
      io << "    words:\n"
      io << "      one: \"%{count} word\"\n"
      io << "      other: \"%{count} words\"\n"
      io << "  time:\n"
      io << "    formats:\n"
      io << "      short: \"%d %b %H:%M\"\n"
      io << "  keys:\n"
      200.times do |i|
        io << "    key_" << i << ": \"" << prefix << " key " << i << " for %{name}\"\n"
      end
      20.times do |g|
        io << "  section_" << g << ":\n"
        5.times do |k|
          io << "    label_" << k << ": \"" << prefix << " section " << g << " label " << k << "\"\n"
        end
      end
    end
  end

  def self.setup_i18n : Nil
    dir = File.join(root, "locales")
    Dir.mkdir_p(dir)
    en = File.join(dir, "en.yml")
    es = File.join(dir, "es.yml")
    File.write(en, locale_yaml("en", "English"))
    File.write(es, locale_yaml("es", "Spanish"))
    Saci::I18n.load_path.replace([File.join(dir, "*.yml")])
    Saci::I18n.default_locale = "en"
    Saci::I18n.locale = "en"
    Saci::I18n.reload!
  end

  def self.setup_db : Nil
    FileUtils.rm_rf(root)
    Dir.mkdir_p(root)
    setup_i18n
    path = File.join(root, "app.sqlite3")
    Saci::Record.connect("sqlite3://#{path}")
    Saci.log_queries = false
    conn = Saci::Record.connection.as(DB::Database)
    conn.exec("CREATE TABLE rss_users (id INTEGER PRIMARY KEY, name TEXT, email TEXT)")
    conn.exec("CREATE TABLE rss_articles (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT, body TEXT, score INTEGER)")
    conn.transaction do |tx|
      c = tx.connection
      50.times do |i|
        c.exec("INSERT INTO rss_users (id, name, email) VALUES (?, ?, ?)",
          i + 1, "User #{i}", "user#{i}@example.com")
      end
      500.times do |i|
        c.exec("INSERT INTO rss_articles (id, user_id, title, body, score) VALUES (?, ?, ?, ?, ?)",
          i + 1, (i % 50) + 1, "Article number #{i}",
          "Body text for article #{i} with a deterministic sentence repeated for realism.",
          i % 17)
      end
    end
  end
end

class RssBenchController < Saci::Controller
  assigns article : RssArticle? = nil, articles : Array(RssArticle) = [] of RssArticle,
    heading : String = "", user_name : String = "", page_title : String? = nil

  before_action :set_locale

  macro render_rss_page(view, layout = "bench/rss/views/layouts/application.ecr")
    @__content = __saci_buffered do |__rss_view_io|
      ::ECR.embed {{view}}, "__rss_view_io"
    end
    __rss_layout_html = __saci_buffered do |__rss_layout_io|
      ::ECR.embed {{layout}}, "__rss_layout_io"
    end
    render html: __rss_layout_html
  end

  def home
    @heading = "Latest articles"
    @user_name = "Ada"
    @page_title = Saci::I18n.t("site.title")
    @articles = RssArticle.order(id: :desc).limit(10).to_a
    render_rss_page "bench/rss/views/rss/home.ecr"
  end

  def index
    @page_title = Saci::I18n.t("articles.index")
    @articles = RssArticle.order(id: :desc).limit(20).to_a
    render_rss_page "bench/rss/views/rss/index.ecr"
  end

  def show
    id = params["id"]?.try(&.to_i64?) || 1_i64
    article = RssArticle.find_by(id: id) || RssArticle.find(1_i64)
    @article = article
    @page_title = article.title
    render_rss_page "bench/rss/views/rss/show.ecr"
  end

  def visits
    visits = session.int("visits") || 0_i64
    session["visits"] = visits + 1
    token = cookies.signed[:token]
    cookies.signed[:token] = "token-#{visits}"
    render text: "#{token}:visits=#{visits}"
  end

  def translation
    n = (params["n"]?.try(&.to_i?) || 0) % 200
    render text: Saci::I18n.t("keys.key_#{n}", name: "Ada")
  end

  def static
    render text: "static"
  end

  def about
    render html: "<p>#{Saci::I18n.t("site.tagline")}</p>"
  end

  def help
    render text: Saci::I18n.t("keys.key_10", name: "Grace")
  end

  private def set_locale : Nil
    Saci::I18n.locale = Saci::I18n.parse_locale(params["locale"]?)
  end
end

class RssApiController < Saci::Controller
  before_action :set_locale

  def index
    limit = (params["limit"]?.try(&.to_i?) || 20).clamp(1, 100)
    articles = RssArticle.order(id: :desc).limit(limit).to_a
    render json: articles.map { |a| {id: a.id, title: a.title, score: a.score} }
  end

  def show
    id = params["id"]?.try(&.to_i64?) || 1_i64
    article = RssArticle.find_by(id: id) || RssArticle.find(1_i64)
    render json: {id: article.id, title: article.title, body: article.body, score: article.score}
  end

  def user
    id = params["id"]?.try(&.to_i64?) || 1_i64
    user = RssUser.find_by(id: id) || RssUser.find(1_i64)
    render json: {id: user.id, name: user.name, email: user.email}
  end

  private def set_locale : Nil
    Saci::I18n.locale = Saci::I18n.parse_locale(params["locale"]?)
  end
end

RssBenchSetup.setup_db

ROUTER = Saci::Router.new.draw do |r|
  r.root RssBenchController, :home
  r.get "/articles", RssBenchController, :index
  r.get "/articles/:id", RssBenchController, :show
  r.get "/visits", RssBenchController, :visits
  r.get "/i18n/:n", RssBenchController, :translation
  r.get "/about", RssBenchController, :about
  r.get "/help", RssBenchController, :help
  r.get "/api/articles", RssApiController, :index
  r.get "/api/articles/:id", RssApiController, :show
  r.get "/api/users/:id", RssApiController, :user
  40.times do |i|
    r.get "/static/#{i}", RssBenchController, :static
  end
  r.fallback RssBenchController, :static
end

CONFIG = Saci::Configuration.new
CONFIG.public_file_server.enabled = false
CONFIG.assets.enabled = false

APP     = Saci::Application.new(ROUTER, CONFIG)
APP.boot
HANDLER = APP.handler

SESSION_COOKIE = Saci::Secrets.sign(%({"visits":1}))
SIGNED_COOKIE  = Saci::Cookies.sign(Saci::Cookies.serialize("previous", :json))

class BenchRssSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

def rss_status_kb : {Int64, Int64}
  rss = 0_i64
  hwm = 0_i64
  File.each_line("/proc/self/status") do |line|
    if line.starts_with?("VmRSS:")
      rss = line.split[1].to_i64
    elsif line.starts_with?("VmHWM:")
      hwm = line.split[1].to_i64
    end
  end
  {rss, hwm}
end

def report_rss(label : String) : Nil
  GC.collect
  rss, hwm = rss_status_kb
  heap_kb = GC.stats.heap_size // 1024
  puts "#{label}\trss_kb=#{rss}\theap_kb=#{heap_kb}"
  puts "#{label}_hwm\trss_kb=#{hwm}\theap_kb=#{heap_kb}"
end

def rss_context(response : HTTP::Server::Response, method : String, path : String,
                headers : HTTP::Headers? = nil, body : String? = nil) : HTTP::Server::Context
  response.reset
  request = HTTP::Request.new(method, path, headers || HTTP::Headers.new, body)
  HTTP::Server::Context.new(request, response)
end

STATIC_PATHS  = Array.new(40) { |i| "/static/#{i}" }
VISIT_HEADERS = HTTP::Headers{"Cookie" => "_saci_session=#{SESSION_COOKIE}; token=#{SIGNED_COOKIE}"}
ES_HEADERS    = HTTP::Headers.new

def run_mixed(response : HTTP::Server::Response, start : Int32, count : Int32) : Nil
  finish = start + count
  i = start
  while i < finish
    ctx = case i % 16
          when 0
            rss_context(response, "GET", "/")
          when 1, 2
            rss_context(response, "GET", "/articles/#{(i % 500) + 1}")
          when 3
            rss_context(response, "GET", "/articles?locale=es")
          when 4
            rss_context(response, "GET", "/api/articles?limit=20")
          when 5
            rss_context(response, "GET", "/api/articles/#{(i % 500) + 1}")
          when 6
            rss_context(response, "GET", "/api/users/#{(i % 50) + 1}")
          when 7
            rss_context(response, "GET", "/visits", VISIT_HEADERS)
          when 8, 9
            key = ((i // 16) * 2 + (i % 2)) % 200
            rss_context(response, "GET", "/i18n/#{key}")
          when 10, 11, 12, 13, 14
            rss_context(response, "GET", STATIC_PATHS[i % STATIC_PATHS.size])
          when 15
            rss_context(response, "GET", "/missing/path/#{i % 7}")
          else
            rss_context(response, "GET", "/about")
          end
    HANDLER.call(ctx)
    ctx.response.close
    i += 1
  end
end

response = HTTP::Server::Response.new(BenchRssSink.new)

report_rss("boot")

first = QUICK ? 200 : 1000
second = QUICK ? 2_000 : 10_000
run_mixed(response, 0, first)
report_rss("after_1000")
run_mixed(response, first, second - first)
report_rss("after_10000")
