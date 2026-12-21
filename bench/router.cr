ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "../src/saci"

class BenchRouterController < Saci::Controller
end

LEGACY = Saci::Router.new.draw do |r|
  r.get "/legacy", BenchRouterController, :index
  r.get "/legacy/items/:id", BenchRouterController, :show
end

ROUTER = Saci::Router.new.draw do |r|
  r.root BenchRouterController, :index
  r.get "/static", BenchRouterController, :health
  r.get "/up", BenchRouterController, :health

  %w[posts stories articles projects teams users comments tags categories events orders products].each do |name|
    r.resources name, BenchRouterController
  end

  r.resources "posts", BenchRouterController, as: :blog_posts, only: [:index, :show] do |s|
    s.member do |m|
      m.post :publish
      m.post :archive
    end
    s.collection do |c|
      c.get :search
      c.get :recent
    end
    s.resources "comments", BenchRouterController, only: [:index, :show, :create]
  end

  r.namespace :admin do |admin|
    %w[users accounts roles permissions reports invoices].each do |name|
      admin.resources name, BenchRouterController
    end
    admin.resources "settings", BenchRouterController, only: [:index, :show, :edit, :update]
  end

  r.namespace "/api/v1" do |api|
    %w[posts users comments sessions].each do |name|
      api.resources name, BenchRouterController, defaults: {"format" => "json"}
    end
  end

  r.namespace "/api/v2" do |api|
    api.resources "posts", BenchRouterController
    api.resources "users", BenchRouterController
  end

  r.get "/t/:tag", BenchRouterController, :tag, constraints: {"tag" => /[^,.\/]+/}
  r.constraints({"id" => /[0-9]+/}) do |c|
    c.get "/numbers/:id", BenchRouterController, :show
    c.get "/numbers/:id/edit", BenchRouterController, :edit
  end
  r.get "/items/:id(.:format)", BenchRouterController, :show
  r.get "/archive(/:year(/:month))", BenchRouterController, :archive
  r.get "/~:username", BenchRouterController, :profile
  r.get "/avatars/:username_size.png", BenchRouterController, :avatar

  (1..12).each do |i|
    r.get "/status/service-#{i}", BenchRouterController, :status
  end

  r.get "/reports/:year/summary", BenchRouterController, :summary
  r.get "/tenants/:tenant_id/workspaces/:workspace_id", BenchRouterController, :workspace
  r.get "/admin/system/maintenance", BenchRouterController, :maintenance
  r.get "/files/*path", BenchRouterController, :files
  r.mount LEGACY, at: "/legacy", as: :legacy
  r.fallback BenchRouterController, :not_found
end

CASES = [
  {"static hit early", "GET", "/static"},
  {"static hit late", "GET", "/admin/system/maintenance"},
  {"2-param hit late", "GET", "/tenants/42/workspaces/99"},
  {"404 miss", "GET", "/definitely/missing/path"},
  {"HEAD fallback to GET", "HEAD", "/static"},
]

def measure(name : String, method : String, path : String)
  checksum = 0
  run = -> {
    found = ROUTER.find(method, path)
    if found
      checksum &+= found[0].pattern.bytesize &+ found[1].size
    end
  }
  warmup = 500
  n = 5000
  warmup.times { run.call }

  GC.collect
  before = GC.stats.total_bytes
  n.times { run.call }
  bytes_per_op = (GC.stats.total_bytes - before).to_f / n

  best_ops = 0.0
  3.times do
    start = Time.instant
    n.times { run.call }
    elapsed = (Time.instant - start).total_seconds
    ops = n / elapsed
    best_ops = ops if ops > best_ops
  end

  puts "#{name}\tbytes/op=#{bytes_per_op}\tops/s=#{best_ops}"
  checksum
end

checksum = 0
CASES.each do |name, method, path|
  checksum &+= measure(name, method, path)
end
exit 1 if checksum == 42
