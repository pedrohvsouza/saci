require "spec"
require "compress/gzip"
require "xml"
require "../src/saci"
require "../src/saci/sitemap"

class SitemapPagesController < Saci::Controller
  def show
    render text: "page"
  end
end

def sitemap_router(max_posts : Int32 = 2) : Saci::Router
  Saci::Router.new.draw do |r|
    r.locales(:pt, :en, default: :pt, hreflang: {"pt" => "pt-BR"}) do |l|
      l.get "/", SitemapPagesController, :show
      l.get "/password-generator", SitemapPagesController, :show
      l.get "/posts/:id", SitemapPagesController, :show
      l.only_locales(:pt) { |pt| pt.get "/cpf-generator", SitemapPagesController, :show }
    end
    r.sitemap "/sitemap.xml", base_url: "https://tools.example" do |s|
      s.localized_routes
      max_posts.times { |i| s.url("/posts/#{i}?a=1&b=2", lastmod: Time.utc(2026, 12, 1), changefreq: :weekly, priority: 0.8) }
    end
  end
end

def robots_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.robots_txt "/robots.txt", base_url: "https://tools.example"
    r.robots_txt "/custom-robots.txt",
      sitemap: ["/sitemap.xml", "https://cdn.example/sitemap.xml"],
      allow: ["/", "/public"], disallow: ["/admin", "/private"],
      base_url: "https://tools.example/", cache_control: "public, max-age=60"
    r.robots_txt "/grouped-robots.txt", base_url: "https://tools.example" do |robots|
      robots.user_agent("Googlebot")
      robots.allow("/")
      robots.disallow("/private")
      robots.crawl_delay(5)
      robots.user_agent("BadBot")
      robots.disallow("/")
    end
    r.robots_txt "/no-sitemap-robots.txt", sitemap: nil, base_url: "https://tools.example"
  end
end

describe Saci::Sitemap do
  it "lists localized pages with hreflang alternates and plain URLs" do
    Saci::TestSession.serve(sitemap_router) do |app|
      resp = app.get("/sitemap.xml")
      resp.status_code.should eq(200)
      resp.headers["Content-Type"].should contain("application/xml")
      xml = resp.body
      xml.should contain(%(<loc>https://tools.example/pt/password-generator</loc>))
      xml.should contain(%(<loc>https://tools.example/en/password-generator</loc>))
      xml.should contain(%(<xhtml:link rel="alternate" hreflang="pt-BR" href="https://tools.example/pt/password-generator"/>))
      xml.should contain(%(<xhtml:link rel="alternate" hreflang="x-default" href="https://tools.example/pt/password-generator"/>))
      xml.should contain(%(<xhtml:link rel="alternate" hreflang="x-default" href="https://tools.example/"/>))
      xml.should contain(%(<loc>https://tools.example/pt/cpf-generator</loc>))
      xml.should_not contain("/en/cpf-generator")
      xml.should_not contain(":id")
      xml.should contain("<loc>https://tools.example/posts/0?a=1&amp;b=2</loc><lastmod>2026-12-01T00:00:00Z</lastmod><changefreq>weekly</changefreq><priority>0.8</priority>")
      XML.parse(xml).first_element_child.not_nil!.name.should eq("urlset")
    end
  end

  it "serves a gzip copy" do
    Saci::TestSession.serve(sitemap_router) do |app|
      resp = app.get("/sitemap.xml.gz")
      resp.headers["Content-Type"].should eq("application/gzip")
      Compress::Gzip::Reader.open(IO::Memory.new(resp.body.to_slice)) { |gz| gz.gets_to_end }.should contain("<urlset")
    end
  end

  it "splits into an index past the URL limit" do
    sitemap = Saci::Sitemap.new("https://tools.example/", max_urls: 2)
    5.times { |i| sitemap.url("/p/#{i}") }
    files = sitemap.files
    files.keys.should eq(["sitemap.xml", "sitemap-1.xml", "sitemap-2.xml", "sitemap-3.xml"])
    files["sitemap.xml"].should contain("<sitemapindex")
    files["sitemap.xml"].should contain("<loc>https://tools.example/sitemap-3.xml</loc>")
    files["sitemap-3.xml"].should contain("https://tools.example/p/4")
  end

  it "splits by size and serves the parts" do
    sitemap = Saci::Sitemap.new("https://tools.example", max_bytes: 260)
    4.times { |i| sitemap.url("/p/#{i}") }
    sitemap.files.size.should be > 2
    Saci::TestSession.serve(sitemap_router(60_000)) do |app|
      app.get("/sitemap.xml").body.should contain("<sitemapindex")
      app.get("/sitemap-2.xml").body.should contain("<urlset")
      app.get("/sitemap-9.xml").status_code.should eq(404)
    end
  end
end

describe Saci::RobotsTxt do
  it "renders the default rules and resolves sitemap paths against base_url" do
    Saci::RobotsTxt.new(sitemap: nil).to_s.should eq("User-agent: *\nAllow: /\n")
    robots = Saci::RobotsTxt.new("https://tools.example/")
    robots.to_s.should eq("User-agent: *\nAllow: /\nSitemap: https://tools.example/sitemap.xml\n")

    robots.sitemap("/sitemap-news.xml")
    robots.to_s.should eq("User-agent: *\nAllow: /\nSitemap: https://tools.example/sitemap-news.xml\n")

    robots.sitemap("https://cdn.example/sitemap.xml").sitemap("sitemap-pt.xml")
    body = robots.to_s
    body.should contain("Sitemap: https://cdn.example/sitemap.xml")
    body.should contain("Sitemap: https://tools.example/sitemap-pt.xml")
    body.should contain("Sitemap: https://tools.example/sitemap-news.xml")
    body.should_not contain("Sitemap: https://tools.example/sitemap.xml\n")

    robots.sitemap(nil).to_s.should eq("User-agent: *\nAllow: /\n")
  end

  it "renders allow, disallow and crawl-delay directives" do
    robots = Saci::RobotsTxt.new("https://tools.example", sitemap: nil)
    robots.disallow("/admin").allow("/public").crawl_delay(5)
    expected = <<-TXT
    User-agent: *
    Allow: /
    Disallow: /admin
    Allow: /public
    Crawl-delay: 5
    TXT
    robots.to_s.should eq(expected + "\n")
  end

  it "renders multiple user-agent groups" do
    robots = Saci::RobotsTxt.new("https://tools.example", sitemap: ["/sitemap.xml", "/news.xml"])
    robots.user_agent("Googlebot").user_agent("Bingbot").allow("/").disallow("/private")
    robots.user_agent("BadBot").disallow("/")
    expected = <<-TXT
    User-agent: Googlebot
    User-agent: Bingbot
    Allow: /
    Disallow: /private

    User-agent: BadBot
    Disallow: /
    Sitemap: https://tools.example/sitemap.xml
    Sitemap: https://tools.example/news.xml
    TXT
    robots.to_s.should eq(expected + "\n")
  end

  it "yields the builder from user_agent blocks" do
    robots = Saci::RobotsTxt.new("https://tools.example", sitemap: nil)
    robots.user_agent("Googlebot") do |r|
      r.allow("/")
      r.crawl_delay(2.5)
    end
    robots.to_s.should eq("User-agent: Googlebot\nAllow: /\nCrawl-delay: 2.5\n")
  end
end

describe "Saci::Router#robots_txt" do
  it "serves the default robots.txt pointing at the sitemap" do
    Saci::TestSession.serve(robots_router) do |app|
      resp = app.get("/robots.txt")
      resp.status_code.should eq(200)
      resp.headers["Content-Type"].should eq("text/plain; charset=utf-8")
      resp.headers["Cache-Control"].should eq("public, max-age=3600")
      resp.body.should eq("User-agent: *\nAllow: /\nSitemap: https://tools.example/sitemap.xml\n")
    end
  end

  it "supports custom rules, multiple sitemaps and cache_control" do
    Saci::TestSession.serve(robots_router) do |app|
      resp = app.get("/custom-robots.txt")
      resp.status_code.should eq(200)
      resp.headers["Cache-Control"].should eq("public, max-age=60")
      expected = <<-TXT
      User-agent: *
      Allow: /
      Allow: /public
      Disallow: /admin
      Disallow: /private
      Sitemap: https://tools.example/sitemap.xml
      Sitemap: https://cdn.example/sitemap.xml
      TXT
      resp.body.should eq(expected + "\n")
    end
  end

  it "supports multi-user-agent blocks" do
    Saci::TestSession.serve(robots_router) do |app|
      resp = app.get("/grouped-robots.txt")
      resp.status_code.should eq(200)
      expected = <<-TXT
      User-agent: Googlebot
      Allow: /
      Disallow: /private
      Crawl-delay: 5

      User-agent: BadBot
      Disallow: /
      Sitemap: https://tools.example/sitemap.xml
      TXT
      resp.body.should eq(expected + "\n")
    end
  end

  it "omits Sitemap when sitemap is nil" do
    Saci::TestSession.serve(robots_router) do |app|
      resp = app.get("/no-sitemap-robots.txt")
      resp.status_code.should eq(200)
      resp.body.should eq("User-agent: *\nAllow: /\n")
    end
  end
end
