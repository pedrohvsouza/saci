require "spec"
require "digest/sha256"
require "../src/saci"
require "../src/saci/cli/util"
require "../src/saci/cli/generate_command"
require "../src/saci/cli/new_command"

# Opening `<script ...>` tags of *html*. Skips
# each element's content up to its `</script>`, so "<script" text inside
# inline JavaScript (the vendored files mention it in comments) is never
# mistaken for a tag.
private def hotwire_script_tags(html : String) : Array(String)
  tags = [] of String
  pos = 0
  while start = html.index(/<script\b/i, pos)
    close = html.index('>', start) || break
    tags << html[start..close]
    finish = html.index(/<\/script\s*>/i, close) || break
    pos = finish + 1
  end
  tags
end

private def hotwire_attr(tag : String, name : String) : String?
  tag.match(/\s#{name}="([^"]*)"/).try(&.[1])
end

# Executable scripts: a data block (`application/json`) never runs.
private def hotwire_executable?(tag : String) : Bool
  type = hotwire_attr(tag, "type")
  type.nil? || type == "module" || type == "importmap" || type == "text/javascript"
end

# The policy the generated `config/initializers/content_security_policy.cr`
# applies: its uncommented directive lines, joined like the template does.
private def generated_app_policy : String
  template = Saci::CLI::New.initializer_content_security_policy
  template.lines.compact_map do |line|
    stripped = line.strip
    next if stripped.starts_with?("#")
    stripped.match(/\A"([^"]+)",?\z/).try(&.[1])
  end.join("; ")
end

class HotwireLayoutController < Saci::Controller
  def index
    render html: layout(turbo_drive_tags + "\n" + stimulus_tags)
  end

  def inline
    render html: layout(turbo_drive_tags(inline: true) + "\n" + stimulus_tags(inline: true))
  end

  def importmap
    render html: layout(importmap_tags)
  end

  def everything
    render html: layout([importmap_tags, turbo_drive_tags, stimulus_tags,
                         turbo_drive_tags(inline: true), stimulus_tags(inline: true),
                         pwa_tags].join("\n"))
  end

  private def layout(head : String) : String
    %(<!DOCTYPE html><html><head>#{head}</head><body><p data-controller="hello">hi</p></body></html>)
  end
end

class HotwireNonceController < HotwireLayoutController
  csp "default-src 'self'; script-src 'self' 'nonce'"
end

def hotwire_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/hotwire", HotwireLayoutController, :index
    r.get "/hotwire/inline", HotwireLayoutController, :inline
    r.get "/importmap", HotwireLayoutController, :importmap
    r.get "/nonce", HotwireNonceController, :index
    r.get "/nonce/inline", HotwireNonceController, :inline
    r.get "/nonce/everything", HotwireNonceController, :everything
  end
end

describe "Hotwire tags under the generated app's CSP" do
  before_each do
    Saci::SecureHeaders.reset!
    Saci::Stimulus.reset!
    Saci::Importmap.reset!
    Saci.config.turbo_drive = true
  end

  after_each do
    Saci::SecureHeaders.reset!
    Saci::Stimulus.reset!
  end

  it "reads the default generated policy" do
    generated_app_policy.should eq("default-src 'self'; script-src 'self' 'nonce'")
  end

  it "loads Turbo Drive and Stimulus as same-origin files the default policy allows" do
    policy = generated_app_policy
    Saci::SecureHeaders.configure { |headers| headers["Content-Security-Policy"] = policy }
    Saci::Stimulus.draw { |map| map.controller "hello" }
    Saci::TestSession.serve(hotwire_router) do |app|
      resp = app.get("/hotwire")
      resp.status_code.should eq(200)
      header = resp.headers["Content-Security-Policy"]
      nonce = header.match(/'nonce-([^']+)'/).not_nil![1]
      header.should contain("script-src 'self' 'nonce-#{nonce}'")
      html = resp.body
      tags = hotwire_script_tags(html)
      tags.size.should eq(3)
      tags.select { |tag| hotwire_executable?(tag) }.each do |tag|
        src = hotwire_attr(tag, "src").should_not be_nil
        src.should start_with(Saci::FrameworkAssets::PREFIX)
        hotwire_attr(tag, "nonce").should eq(nonce)
      end
      html.should_not contain("SaciTurboDrive")
      html.should contain(%(<script type="application/json" data-stimulus-modules>))
      Saci::SecureHeaders.csp_violations(header, html).should be_empty

      # The referenced files are served.
      tags.compact_map { |tag| hotwire_attr(tag, "src") }.each do |src|
        file = app.get(src)
        file.status_code.should eq(200)
        file.headers["Content-Type"].should eq("text/javascript; charset=utf-8")
      end
    end
  end

  it "allows the inline fallback with the generated policy and flags it without a nonce" do
    policy = generated_app_policy
    Saci::SecureHeaders.configure { |headers| headers["Content-Security-Policy"] = policy }
    Saci::TestSession.serve(hotwire_router) do |app|
      resp = app.get("/hotwire/inline")
      hotwire_script_tags(resp.body).size.should eq(2)
      Saci::SecureHeaders.csp_violations(resp.headers["Content-Security-Policy"], resp.body).should be_empty
    end

    Saci::SecureHeaders.reset!
    Saci::SecureHeaders.configure { |headers| headers["Content-Security-Policy"] = "default-src 'self'" }
    Saci::TestSession.serve(hotwire_router) do |app|
      html = app.get("/hotwire/inline").body
      hotwire_script_tags(html).size.should eq(2)
      Saci::SecureHeaders.csp_violations("default-src 'self'", html).should_not be_empty
    end
  end

  it "nonces the inline import map under the generated app policy" do
    policy = generated_app_policy
    policy.should contain("script-src 'self' 'nonce'")
    Saci::SecureHeaders.configure { |headers| headers["Content-Security-Policy"] = policy }
    Saci::Importmap.draw { |map| map.pin "application", to: "app/javascript/application.js" }
    Saci::TestSession.serve(hotwire_router) do |app|
      resp = app.get("/importmap")
      resp.status_code.should eq(200)
      header = resp.headers["Content-Security-Policy"]
      nonce = header.match(/'nonce-([^']+)'/).not_nil![1]
      tag = hotwire_script_tags(resp.body).find { |t| hotwire_attr(t, "type") == "importmap" }
      tag.should_not be_nil
      hotwire_attr(tag.not_nil!, "nonce").should eq(nonce)
      Saci::SecureHeaders.csp_violations(header, resp.body).should be_empty
    end
  end

  it "puts the policy's nonce on every executable script when the policy uses one" do
    Saci::TestSession.serve(hotwire_router) do |app|
      ["/nonce", "/nonce/inline", "/nonce/everything"].each do |path|
        resp = app.get(path)
        resp.status_code.should eq(200)
        header = resp.headers["Content-Security-Policy"]
        nonce = header.match(/'nonce-([^']+)'/).not_nil![1]
        tags = hotwire_script_tags(resp.body).select { |tag| hotwire_executable?(tag) }
        tags.should_not be_empty
        tags.each { |tag| hotwire_attr(tag, "nonce").should eq(nonce) }
        Saci::SecureHeaders.csp_violations(header, resp.body).should be_empty
      end

      everything = app.get("/nonce/everything").body
      everything.should contain(%(<script type="importmap" nonce=))
      everything.should contain(%(<script type="module" data-turbo-drive nonce=))
      everything.should contain(%(<script type="module" data-stimulus nonce=))
      everything.should contain(%(<script nonce=))
    end
  end

  it "keeps the module-level helpers nonce-free unless asked" do
    Saci::Views.turbo_drive_tags(true).should_not contain("nonce")
    Saci::Views.stimulus_tags.should_not contain("nonce")
    Saci::Views.importmap_tags.should_not contain("nonce")
    Saci::Views.turbo_drive_tags(true, nonce: "abc").should contain(%( data-turbo-drive nonce="abc"></script>))
    Saci::Views.stimulus_tags(nonce: "abc").should contain(%( data-stimulus nonce="abc"></script>))
    Saci::Views.turbo_drive_tags(true, nonce: "abc", inline: true).should contain(%(<script type="module" data-turbo-drive nonce="abc">))
    Saci::Views.importmap_tags(nonce: "abc").should start_with(%(<script type="importmap" nonce="abc">))
    Saci::Views.pwa_tags(nonce: "abc").should contain(%(<script nonce="abc">))
    Saci::Views.turbo_drive_tags(true, nonce: %(a"b)).should contain(%(nonce="a&quot;b"))
  end

  it "ignores tag-like text inside script bodies when checking a page" do
    policy = "script-src 'self' 'nonce-n1'"
    html = %(<script nonce="n1">// re-creates <script> elements; <p style="x"></script><p>ok</p>)
    Saci::SecureHeaders.csp_violations(policy, html).should be_empty
    Saci::SecureHeaders.csp_violations(policy, html + "<script>x()</script>").size.should eq(1)
  end

  it "SecureHeaders.policy_nonce only reports a nonce the policy references" do
    response = HTTP::Server::Response.new(IO::Memory.new)
    Saci::SecureHeaders.policy_nonce(response).should be_nil
    Saci::SecureHeaders.set_csp_header(response, "default-src 'self'")
    Saci::SecureHeaders.policy_nonce(response).should be_nil
    Saci::SecureHeaders.nonce_for(response) # generated, but not in the policy
    Saci::SecureHeaders.policy_nonce(response).should be_nil
    Saci::SecureHeaders.set_csp_header(response, "script-src 'self' 'nonce'")
    Saci::SecureHeaders.policy_nonce(response).should eq(response.saci_csp_nonce)

    report_only = HTTP::Server::Response.new(IO::Memory.new)
    nonce = Saci::SecureHeaders.nonce_for(report_only)
    report_only.headers["Content-Security-Policy-Report-Only"] = "script-src 'nonce-#{nonce}'"
    Saci::SecureHeaders.policy_nonce(report_only).should eq(nonce)
  end
end

describe Saci::FrameworkAssets do
  it "fingerprints each file with the SHA-256 of its content" do
    turbo = Saci::FrameworkAssets.turbo_drive
    turbo.digest.should eq(Digest::SHA256.hexdigest(Saci::TurboDrive::JS))
    turbo.path.should eq("/saci/turbo_drive-#{turbo.digest}.js")
    Saci::FrameworkAssets.stimulus.path.should eq("/saci/stimulus-#{Digest::SHA256.hexdigest(Saci::Stimulus::JS)}.js")
    Saci::Middleware::Static.digested?(turbo.path).should be_true
  end

  it "changes the digest when the content changes" do
    a = Saci::FrameworkAssets::Asset.new("x", "console.log(1)")
    b = Saci::FrameworkAssets::Asset.new("x", "console.log(2)")
    a.digest.should_not eq(b.digest)
    a.path.should_not eq(b.path)
  end

  it "matches only well-formed paths of known files" do
    turbo = Saci::FrameworkAssets.turbo_drive
    Saci::FrameworkAssets.match(turbo.path).should eq({turbo, true})
    Saci::FrameworkAssets.match("/saci/turbo_drive-#{"0" * 64}.js").should eq({turbo, false})
    Saci::FrameworkAssets.match("/saci/other-#{"0" * 64}.js").should be_nil
    Saci::FrameworkAssets.match("/saci/turbo_drive.js").should be_nil
    Saci::FrameworkAssets.match("/assets/turbo_drive-#{turbo.digest}.js").should be_nil
  end

  it "serves the files with long-lived caching, ETags and 304s" do
    Saci::TestSession.serve(hotwire_router) do |app|
      Saci::FrameworkAssets.all.each do |asset|
        resp = app.get(asset.path)
        resp.status_code.should eq(200)
        resp.headers["Content-Type"].should eq("text/javascript; charset=utf-8")
        resp.headers["Cache-Control"].should eq("public, max-age=31536000, immutable")
        resp.headers["X-Content-Type-Options"].should eq("nosniff")
        resp.headers["ETag"].should eq(%("#{asset.digest}"))
        resp.body.should eq(asset.body)

        cached = app.get(asset.path, headers: HTTP::Headers{"If-None-Match" => %("#{asset.digest}")})
        cached.status_code.should eq(304)
        cached.body.should be_empty
      end
      Saci::FrameworkAssets.stimulus.body.should contain("data-stimulus-modules")
    end
  end

  it "answers an outdated digest with the current file, uncached" do
    Saci::TestSession.serve(hotwire_router) do |app|
      resp = app.get("/saci/stimulus-#{"0" * 64}.js")
      resp.status_code.should eq(200)
      resp.headers["Cache-Control"].should eq("no-cache")
      resp.body.should eq(Saci::Stimulus::JS)
    end
  end

  it "falls through for unknown paths and other methods" do
    Saci::TestSession.serve(hotwire_router) do |app|
      app.get("/saci/nope-#{"0" * 64}.js").status_code.should eq(404)
      app.post(Saci::FrameworkAssets.turbo_drive.path).status_code.should eq(404)
      head = app.head(Saci::FrameworkAssets.turbo_drive.path)
      head.status_code.should eq(200)
      head.headers["Content-Length"].should eq(Saci::TurboDrive::JS.bytesize.to_s)
      head.body.should be_empty
    end
  end

  it "is part of the default middleware stack" do
    Saci::Configuration.new.middleware.to_a.any?(Saci::Middleware::FrameworkAssets).should be_true
  end
end
