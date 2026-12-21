require "spec"
require "uri"
require "../src/saci"

class RouterSpecController < Saci::Controller
  def index
    render text: "ok"
  end

  def show
    render text: "ok"
  end

  def edit
    render text: "ok"
  end

  def create
    render text: "ok"
  end

  def update
    render text: "ok"
  end

  def destroy
    render text: "ok"
  end
end

class Saci::Router
  class_property find_path_lookups : Int32 = 0

  def find_path(path : String) : {Route, Hash(String, String)}?
    Saci::Router.find_path_lookups += 1
    previous_def
  end
end

# ---- Route sets mirrored from the existing router specs + the benchmark ----

private def diff_spec_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.root RouterSpecController, :index
    r.get "/go-home", RouterSpecController, :index
    r.resources "posts", RouterSpecController
    r.get "/users/:id", RouterSpecController, :show
    r.namespace("/api") do |api|
      api.get "/hello", RouterSpecController, :index
    end
    r.namespace("/admin") do |admin|
      admin.get "/dashboard", RouterSpecController, :index
    end
    r.get("/ping") { |ctx, _params| ctx.response.print("pong") }
  end
end

private def diff_router_only_router : Saci::Router
  router = Saci::Router.new
  router.draw do |r|
    r.resources "posts", RouterSpecController, only: [:index, :show]
  end
  router
end

private def diff_upgrade_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.resources "stories", RouterSpecController do |s|
      s.member do |m|
        m.post :upvote
        m.post :flag
      end
      s.collection do |c|
        c.get :search
        c.post :preview
      end
      s.resources "suggestions", RouterSpecController, only: [:new, :create]
    end
    r.get "/t/:tag", RouterSpecController, :show, constraints: {"tag" => /[^,.\/]+/}
    r.constraints({"id" => /[0-9]+/}) do |c|
      c.get "/nums/:id", RouterSpecController, :show
    end
    r.redirect("/old", to: "/new")
    r.redirect("/u/:username", to: "/~%{username}", status: 301)
    r.get "/top(/:length(/page/:page))", RouterSpecController, :show
    r.get "/items/:id(.:format)", RouterSpecController, :show
    r.get "/rss", RouterSpecController, :show, defaults: {"format" => "rss"}
    r.namespace(:mod, mod: "SpecMod") do |m|
      m.get "/stats", RouterSpecController, :index
    end
    r.get "/rescue-explode", RouterSpecController, :show
    r.get "/rescue-arg", RouterSpecController, :show
    r.get "/rescue-fine", RouterSpecController, :show
    r.get "/rescue-unhandled", RouterSpecController, :show
    r.get "/rescue-not-found", RouterSpecController, :show
    r.get "/child-explode", RouterSpecController, :show
    r.get "/after", RouterSpecController, :index
    r.get "/after-stopped", RouterSpecController, :show
    r.get "/skip", RouterSpecController, :index
    r.get "/skip-stopped", RouterSpecController, :show
    r.get "/halt-filters", RouterSpecController, :index
    r.get "/fmt", RouterSpecController, :show
    r.get "/flex", RouterSpecController, :show
    r.get "/strict", RouterSpecController, :show
    r.get "/xml", RouterSpecController, :show
    r.get "/oops", RouterSpecController, :show
  end
end

private def diff_tilde_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/~:username", RouterSpecController, :show
    r.get "/~:username/stories", RouterSpecController, :show
    r.redirect("/@:username", to: "/~%{username}", status: 301)
    r.get "/avatars/:username_size.png", RouterSpecController, :show
  end
end

private def diff_head_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/hello", RouterSpecController, :show
    r.get "/page", RouterSpecController, :show
    r.post "/only-post", RouterSpecController, :create
  end
end

private def diff_route_helpers_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.root RouterSpecController, :index
    r.resources "posts", RouterSpecController do |s|
      s.member do |m|
        m.post :upvote
        m.post :flag, action: :edit, as: :mark
      end
      s.collection do |c|
        c.get :search
      end
      s.resources "comments", RouterSpecController, shallow: true
    end
    r.resources "posts", RouterSpecController, as: :articles, only: [:index, :show]
    r.resource "profile", RouterSpecController
    r.namespace :admin do |a|
      a.resources "posts", RouterSpecController
    end
    r.get "/links/:id", RouterSpecController, :show
    r.get "/absolute/:id", RouterSpecController, :show
    r.direct(:status) { |_params| "/statusz" }
    r.direct(:tag, required: ["name"]) { |p| "/tags/#{p["name"]}" }
    r.resolve("Post", as: :post)
  end
end

private def diff_mapper_depth_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.scope(path: "admin", module: "Admin", as: :admin) do |s|
      s.get "/stats", RouterSpecController, :index, as: :stats
    end
    r.resources "posts", RouterSpecController, path: "articles", only: [:index] do |s|
      s.shallow do |sh|
        sh.resources "comments", RouterSpecController
      end
    end
    r.resources "accounts", RouterSpecController, only: [:show] do |s|
      s.resource "profile", RouterSpecController
    end
  end
end

private def diff_mount_router : Saci::Router
  blog = Saci::Router.new.draw do |r|
    r.resources "articles", RouterSpecController
  end
  Saci::Router.new.draw do |r|
    r.mount blog, at: "/blog", as: :blog
  end
end

private def diff_concern_router : Saci::Router
  router = Saci::Router.new
  router.concern(:commentable) do |s|
    s.member { |m| m.post :comment }
    s.collection { |c| c.get :latest }
  end
  router.draw do |r|
    r.constraints({"id" => /[0-9]+/}) do |c|
      c.resources "posts", RouterSpecController do |s|
        s.concerns :commentable
      end
    end
  end
  router
end

private def diff_defaults_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.defaults({"format" => "json"}) do |d|
      d.get "/data", RouterSpecController, :index, as: :data
    end
  end
end

private def diff_scope_root_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.root RouterSpecController, :index
    r.scope(":locale", constraints: {"locale" => /pt|en/}, as: :localized) do |s|
      s.get "/", RouterSpecController, :index, as: :home
      s.resources "posts", RouterSpecController, only: [:index, :show]
    end
    r.namespace :admin do |a|
      a.root RouterSpecController, :index
      a.get "", RouterSpecController, :index, as: :dashboard
    end
    r.scope("/blank") do |s|
      s.get "/trailing/", RouterSpecController, :index, as: :trailing
    end
  end
end

private def diff_localized_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/health", RouterSpecController, :show
    r.locales(:pt, :en, default: :pt, hreflang: {"pt" => "pt-BR"}) do |l|
      l.get "/", RouterSpecController, :show, as: :localized_home
      l.get "/password-generator", RouterSpecController, :show, as: :localized_tool
      l.only_locales(:pt) do |pt|
        pt.get "/cpf-generator", RouterSpecController, :show
      end
    end
  end
end

private def diff_benchmark_router : Saci::Router
  legacy = Saci::Router.new.draw do |r|
    r.get "/legacy", RouterSpecController, :index
    r.get "/legacy/items/:id", RouterSpecController, :show
  end
  Saci::Router.new.draw do |r|
    r.root RouterSpecController, :index
    r.get "/static", RouterSpecController, :index
    r.get "/up", RouterSpecController, :index

    %w[posts stories articles projects teams users comments tags categories events orders products].each do |name|
      r.resources name, RouterSpecController
    end

    r.resources "posts", RouterSpecController, as: :blog_posts, only: [:index, :show] do |s|
      s.member do |m|
        m.post :publish
        m.post :archive
      end
      s.collection do |c|
        c.get :search
        c.get :recent
      end
      s.resources "comments", RouterSpecController, only: [:index, :show, :create]
    end

    r.namespace :admin do |admin|
      %w[users accounts roles permissions reports invoices].each do |name|
        admin.resources name, RouterSpecController
      end
      admin.resources "settings", RouterSpecController, only: [:index, :show, :edit, :update]
    end

    r.namespace "/api/v1" do |api|
      %w[posts users comments sessions].each do |name|
        api.resources name, RouterSpecController, defaults: {"format" => "json"}
      end
    end

    r.namespace "/api/v2" do |api|
      api.resources "posts", RouterSpecController
      api.resources "users", RouterSpecController
    end

    r.get "/t/:tag", RouterSpecController, :show, constraints: {"tag" => /[^,.\/]+/}
    r.constraints({"id" => /[0-9]+/}) do |c|
      c.get "/numbers/:id", RouterSpecController, :show
      c.get "/numbers/:id/edit", RouterSpecController, :edit
    end
    r.get "/items/:id(.:format)", RouterSpecController, :show
    r.get "/archive(/:year(/:month))", RouterSpecController, :show
    r.get "/~:username", RouterSpecController, :show
    r.get "/avatars/:username_size.png", RouterSpecController, :show

    (1..12).each do |i|
      r.get "/status/service-#{i}", RouterSpecController, :index
    end

    r.get "/reports/:year/summary", RouterSpecController, :show
    r.get "/tenants/:tenant_id/workspaces/:workspace_id", RouterSpecController, :show
    r.get "/admin/system/maintenance", RouterSpecController, :index
    r.get "/files/*path", RouterSpecController, :files
    r.mount legacy, at: "/legacy", as: :legacy
    r.fallback RouterSpecController, :not_found
  end
end

# ---- Old linear matcher reference ----

private def diff_old_extract(route : Saci::Router::Route, match : Regex::MatchData) : Hash(String, String)
  path_params = route.defaults.dup
  route.param_names.each do |name|
    path_params[name] = URI.decode(match[name]? || "")
  end
  path_params
end

private def diff_old_find_verb(router : Saci::Router, verb : String, path : String) : {Saci::Router::Route, Hash(String, String)}?
  router.routes.each do |route|
    next unless route.http_method == verb
    next unless path.starts_with?(Saci::Router.literal_prefix(route))
    if m = route.regex.match(path)
      return {route, diff_old_extract(route, m)}
    end
  end
  nil
end

private def diff_old_upcase(method : String) : String
  method.each_byte do |byte|
    return method.upcase if 97_u8 <= byte <= 122_u8 || byte >= 0x80
  end
  method
end

private def diff_old_find(router : Saci::Router, method : String, path : String) : {Saci::Router::Route, Hash(String, String)}?
  verb = diff_old_upcase(method)
  found = diff_old_find_verb(router, verb, path)
  found = diff_old_find_verb(router, "GET", path) if found.nil? && verb == "HEAD"
  found
end

private def diff_old_find_path(router : Saci::Router, path : String) : {Saci::Router::Route, Hash(String, String)}?
  router.routes.each do |route|
    if m = route.regex.match(path)
      return {route, diff_old_extract(route, m)}
    end
  end
  nil
end

# ---- Path generation ----

private def diff_name_byte?(byte : UInt8) : Bool
  (65_u8 <= byte <= 90_u8) || (97_u8 <= byte <= 122_u8) || (48_u8 <= byte <= 57_u8) || byte == 95_u8
end

private def diff_name_start?(byte : UInt8) : Bool
  (65_u8 <= byte <= 90_u8) || (97_u8 <= byte <= 122_u8) || byte == 95_u8
end

private def diff_substitute(pattern : String, values : Array(String), splat : String, formats : Array(String)) : String
  String.build do |io|
    bytes = pattern.bytesize
    unsafe = pattern.to_unsafe
    i = 0
    value_index = 0
    while i < bytes
      byte = unsafe[i]
      if byte == 58_u8 && i + 1 < bytes && diff_name_start?(unsafe[i + 1])
        j = i + 1
        while j < bytes && diff_name_byte?(unsafe[j])
          j += 1
        end
        name = String.new(unsafe + i + 1, j - i - 1)
        if name == "format"
          io << formats[value_index % formats.size]
        else
          io << values[value_index % values.size]
        end
        value_index += 1
        i = j
      elsif byte == 42_u8
        io << splat
        j = i + 1
        while j < bytes && diff_name_byte?(unsafe[j])
          j += 1
        end
        i = j
      else
        io.write_byte(byte)
        i += 1
      end
    end
  end
end

private def diff_generated_paths : Array(String)
  paths = [] of String
  rng = Random.new(9491)
  pool = [
    "posts", "users", "admin", "api", "v1", "v2", "items", "new", "edit", "search",
    "recent", "comments", "numbers", "t", "files", "archive", "top", "reports",
    "tenants", "workspaces", "legacy", "static", "health", "stories", "articles",
    "projects", "teams", "tags", "categories", "events", "orders", "products",
    "roles", "permissions", "invoices", "settings", "sessions", "system", "maintenance",
    "up", "numbers", "service-1", "service-7", "password-generator", "cpf-generator",
    "42", "0", "abc", "a-b", "a%20b", "a%2Fb", "x.json", "%E2%9C%93", "~bob",
    "@carol", "bob_32.png", "ruby", "a,b", "..", "missing", "word", "",
  ]

  2600.times do
    depth = rng.rand(0..6)
    segments = Array.new(depth) { pool[rng.rand(pool.size)] }
    path = "/" + segments.join("/")
    path += "/" if rng.rand(3) == 0
    if rng.rand(7) == 0 && path.bytesize > 1
      pos = rng.rand(1..path.bytesize)
      path = path[0, pos] + "/" + path[pos..]
    end
    paths << path
  end

  curated = [
    "/", "//", "///", "/posts", "/posts/", "/posts//1", "/posts/1/", "/posts/new",
    "/posts/new/", "/posts/1/edit", "/posts/1/edit/", "/posts/1/upvote", "/posts/1/flag",
    "/posts/search", "/stories/search", "/stories/7/upvote", "/stories/7/suggestions",
    "/stories/7/suggestions/new", "/t/ruby", "/t/a,b", "/t/a.json", "/nums/42",
    "/nums/abc", "/numbers/42", "/numbers/42/edit", "/numbers/abc", "/numbers/42/foo",
    "/top", "/top/", "/top/week", "/top/week/page/2", "/top/week/page", "/top/week/page/2/",
    "/items/5", "/items/5.json", "/items/5.xml", "/items/5.rss", "/items/5.", "/items/.json",
    "/rss", "/users/42", "/users/42.json", "/u/bob", "/old", "/mod/stats", "/ping",
    "/~bob", "/~bob/", "/~bob/stories", "/@carol", "/avatars/bob_32.png", "/avatars/alice.png",
    "/avatars/bob_32.jpg", "/avatars/.png", "/files", "/files/", "/files/a", "/files/a/b/c.txt",
    "/files/x%20y", "/files/.hidden", "/files/deep/path.json", "/files/a%2Fb",
    "/legacy", "/legacy/items/7", "/legacy/items/7/", "/legacy/items/a%20b",
    "/pt", "/en", "/pt/", "/pt/posts/3", "/en/posts/3", "/de", "/pt/posts",
    "/pt/password-generator", "/pt/cpf-generator", "/en/cpf-generator", "/health",
    "/admin", "/admin/", "/admin/posts", "/admin/posts/new", "/admin/posts/3",
    "/admin/posts/3/edit", "/admin/dashboard", "/api/hello", "/blank/trailing/",
    "/blog/articles", "/blog/articles/3", "/blog/articles/new", "/blog/articles/3/edit",
    "/accounts/42/profile", "/accounts/42/profile/edit", "/comments/9", "/comments/9/edit",
    "/data", "/articles", "/articles/3", "/users/a%20b", "/users/a%2Fb", "/users/%E2%9C%93",
    "/static", "/up", "/admin/system/maintenance", "/tenants/42/workspaces/99",
    "/bad%ZZ", "/posts/%2F", "/~a%20b/stories", "/.json", "/posts.json",
  ]
  paths.concat(curated)
  paths
end

ROUTER_SPEC_GENERATED_PATHS = diff_generated_paths
ROUTER_SPEC_METHODS         = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "get"]

private def diff_cases_for(router : Saci::Router) : Array({String, String})
  cases = [] of {String, String}
  ROUTER_SPEC_GENERATED_PATHS.each_with_index do |path, index|
    cases << {ROUTER_SPEC_METHODS[index % ROUTER_SPEC_METHODS.size], path}
  end

  value_sets = [
    ["1", "42", "abc", "ruby", "bob", "2025", "json", "xml"],
    ["a%20b", "a%2Fb", "%E2%9C%93", "x.json", "a,b", "0", "UPPER", "VALUE"],
    ["hello_world", "foo-bar", "v1.2", "pt", "en", "new", "edit", "rss"],
  ]
  splats = ["", "a", "dir/file.txt", "a/b/c", "x%20y", "deep/path/to/file.json"]
  format_sets = [["json", "xml", "rss", "html"], ["json", "rss"], ["txt", "json"]]

  router.routes.each_with_index do |route, route_index|
    pattern = route.pattern
    value_sets.each_with_index do |values, sample|
      path = diff_substitute(pattern, values.rotate(route_index + sample), splats[(route_index + sample) % splats.size], format_sets[sample % format_sets.size])
      method = route.http_method
      cases << {method, path}
      cases << {method, path + "/"}
      cases << {method, path + "/extra"}
      cases << {method.downcase, path} if route_index % 3 == 0
      cases << {"HEAD", path} if method == "GET"
      if route_index % 4 == 0 && path.bytesize > 1
        cases << {method, path[0...-1]}
      end
    end
  end
  cases
end

private def diff_route_key(route : Saci::Router::Route) : String
  "#{route.http_method} #{route.pattern} #{route.regex.source} #{route.name} #{route.controller.try(&.name)} #{route.action}"
end

private def diff_desc(result : {Saci::Router::Route, Hash(String, String)}?)
  if result
    route, params = result
    "#{diff_route_key(route)} #{params.inspect}"
  else
    "nil"
  end
end

private def diff_equal?(expected : {Saci::Router::Route, Hash(String, String)}?, actual : {Saci::Router::Route, Hash(String, String)}?) : Bool
  return true if expected.nil? && actual.nil?
  return false if expected.nil? || actual.nil?
  e_route, e_params = expected.not_nil!
  a_route, a_params = actual.not_nil!
  diff_route_key(e_route) == diff_route_key(a_route) && e_params == a_params
end

private def diff_check_router(router : Saci::Router, label : String) : Nil
  mismatches = [] of String
  diff_cases_for(router).each do |method, path|
    expected = diff_old_find(router, method, path)
    actual = router.find(method, path)
    unless diff_equal?(expected, actual)
      mismatches << "#{label} find #{method} #{path.inspect}: expected #{diff_desc(expected)} got #{diff_desc(actual)}"
      break if mismatches.size >= 5
    end
    expected_path = diff_old_find_path(router, path)
    actual_path = router.find_path(path)
    unless diff_equal?(expected_path, actual_path)
      mismatches << "#{label} find_path #{path.inspect}: expected #{diff_desc(expected_path)} got #{diff_desc(actual_path)}"
      break if mismatches.size >= 5
    end
    break if mismatches.size >= 5
  end
  mismatches.should eq([] of String)
end

describe "Router segment trie differential" do
  it "matches the old linear matcher on every router route set and generated path" do
    routers = [
      {"spec_router", diff_spec_router},
      {"only_router", diff_router_only_router},
      {"upgrade_router", diff_upgrade_router},
      {"tilde_router", diff_tilde_router},
      {"head_router", diff_head_router},
      {"route_helpers_router", diff_route_helpers_router},
      {"mapper_depth_router", diff_mapper_depth_router},
      {"mount_router", diff_mount_router},
      {"concern_router", diff_concern_router},
      {"defaults_router", diff_defaults_router},
      {"scope_root_router", diff_scope_root_router},
      {"localized_router", diff_localized_router},
      {"benchmark_router", diff_benchmark_router},
    ]
    routers.each do |label, router|
      diff_check_router(router, label)
    end
  end

  it "keeps first-declared-route precedence over later more-specific routes" do
    dynamic_first = Saci::Router.new.draw do |r|
      r.get "/:id", RouterSpecController, :show
      r.get "/new", RouterSpecController, :new
    end
    _route, params = dynamic_first.find("GET", "/new").not_nil!
    params["id"].should eq("new")

    static_first = Saci::Router.new.draw do |r|
      r.get "/new", RouterSpecController, :new
      r.get "/:id", RouterSpecController, :show
    end
    _route, params = static_first.find("GET", "/new").not_nil!
    params.should eq({} of String => String)

    cross_branch = Saci::Router.new.draw do |r|
      r.get "/:a/foo", RouterSpecController, :show
      r.get "/bar/:b", RouterSpecController, :edit
    end
    _route, params = cross_branch.find("GET", "/bar/foo").not_nil!
    params.should eq({"a" => "bar"})
  end

  it "rebuilds the index when routes are appended or mounted" do
    router = Saci::Router.new.draw do |r|
      r.get "/one", RouterSpecController, :index
    end
    router.find("GET", "/two").should be_nil
    router.get "/two", RouterSpecController, :show
    _route, params = router.find("GET", "/two").not_nil!
    params.should be_empty

    inner = Saci::Router.new.draw do |r|
      r.get "/three", RouterSpecController, :show
    end
    router.mount inner, at: "/mounted"
    router.find("GET", "/mounted/three").should_not be_nil
  end

  it "supports static, direct, regex and glob matching edges" do
    router = Saci::Router.new.draw do |r|
      r.get "/static", RouterSpecController, :index
      r.get "/items/:id(.:format)", RouterSpecController, :show
      r.get "/opt(/:page)", RouterSpecController, :show
      r.get "/mix/:a-:b", RouterSpecController, :show
      r.get "/~:username", RouterSpecController, :show
      r.get "/avatars/:username_size.png", RouterSpecController, :show
      r.get "/files/*path", RouterSpecController, :files
      r.get "/nums/:id", RouterSpecController, :show, constraints: {"id" => /[0-9]+/}
      r.get "/spannable/:rest", RouterSpecController, :show, constraints: {"rest" => /[^,]+/}
      r.get "/defaulted/:id", RouterSpecController, :show, defaults: {"format" => "json"}
      r.get "/plain-default", RouterSpecController, :index, defaults: {"format" => "json"}
    end
    router.find("GET", "/static").not_nil![1].should be_empty

    _route, params = router.find("GET", "/items/42.json").not_nil!
    params.should eq({"id" => "42", "format" => "json"})
    _route, params = router.find("GET", "/items/a%20b").not_nil!
    params["id"].should eq("a b")
    _route, params = router.find("GET", "/items/a%2Fb").not_nil!
    params["id"].should eq("a/b")

    router.find("GET", "/opt").should_not be_nil
    _route, params = router.find("GET", "/opt/2").not_nil!
    params["page"].should eq("2")
    _route, params = router.find("GET", "/mix/foo-bar").not_nil!
    params.should eq({"a" => "foo", "b" => "bar"})

    _route, params = router.find("GET", "/~bob").not_nil!
    params["username"].should eq("bob")
    _route, params = router.find("GET", "/avatars/bob_32.png").not_nil!
    params["username_size"].should eq("bob_32")
    router.find("GET", "/avatars/bob_32.jpg").should be_nil

    _route, params = router.find("GET", "/files/a/b/c.txt").not_nil!
    params["path"].should eq("a/b/c.txt")
    router.find("GET", "/files").should be_nil
    _route, params = router.find("GET", "/files/").not_nil!
    params["path"].should eq("")

    router.find("GET", "/nums/42").should_not be_nil
    router.find("GET", "/nums/abc").should be_nil
    _route, params = router.find("GET", "/spannable/a/b").not_nil!
    params["rest"].should eq("a/b")
    router.find("GET", "/spannable/a,b").should be_nil

    _route, params = router.find("GET", "/defaulted/7").not_nil!
    params.should eq({"id" => "7", "format" => "json"})
    _route, params = router.find("GET", "/plain-default").not_nil!
    params.should eq({"format" => "json"})
  end

  it "keeps HEAD fallback and explicit HEAD routes" do
    router = Saci::Router.new.draw do |r|
      r.get "/hello", RouterSpecController, :show
      r.add("HEAD", "/hello") { |ctx, _| ctx.response.print("head") }
      r.post "/only-post", RouterSpecController, :create
    end
    head_route = router.find("HEAD", "/hello").not_nil![0]
    head_route.http_method.should eq("HEAD")
    router.find("HEAD", "/only-post").should be_nil

    get_only = Saci::Router.new.draw do |r|
      r.get "/hello", RouterSpecController, :show
    end
    get_only.find("HEAD", "/hello").not_nil![0].http_method.should eq("GET")
  end

  it "handles root, trailing slashes, method casing and non-slash paths" do
    router = Saci::Router.new.draw do |r|
      r.root RouterSpecController, :index
      r.get "/posts", RouterSpecController, :index
      r.get "/trailing/", RouterSpecController, :show
    end
    router.find("GET", "/").should_not be_nil
    router.find("GET", "//").should be_nil
    router.find("GET", "/posts").should_not be_nil
    router.find("GET", "/posts/").should be_nil
    router.find("GET", "/trailing/").should_not be_nil
    router.find("get", "/posts").should_not be_nil
    router.find("GET", "posts").should be_nil
    router.find_path("posts").should be_nil
  end

  it "find_path returns the first declared route across methods" do
    router = Saci::Router.new.draw do |r|
      r.post "/same", RouterSpecController, :create
      r.get "/same", RouterSpecController, :index
    end
    router.find_path("/same").not_nil![0].http_method.should eq("POST")
    router.find("GET", "/same").not_nil![0].http_method.should eq("GET")
  end

  it "only scans across methods for POST 404s (method override lookup)" do
    router = Saci::Router.new
    router.draw do |r|
      r.get "/only-get", RouterSpecController, :index
      r.put "/tunneled", RouterSpecController, :update
    end

    Saci::TestSession.serve(router) do |app|
      Saci::Router.find_path_lookups = 0
      app.get("/missing").status_code.should eq(404)
      app.head("/missing").status_code.should eq(404)
      app.delete("/missing").status_code.should eq(404)
      Saci::Router.find_path_lookups.should eq(0)

      app.post("/missing").status_code.should eq(404)
      Saci::Router.find_path_lookups.should eq(1)

      tunneled = app.post(
        "/tunneled",
        HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"},
        "_method=PUT",
      )
      tunneled.status_code.should eq(200)
      Saci::Router.find_path_lookups.should eq(2)
    end
  end
end
