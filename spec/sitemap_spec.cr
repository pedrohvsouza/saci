require "spec"
require "compress/gzip"
require "../src/saci"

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

describe "Saci::Router#robots" do
  it "serves allow/disallow rules and the sitemap URL" do
    router = Saci::Router.new.draw do |r|
      r.sitemap "/sitemap.xml", base_url: "https://tools.example" do |s|
        s.url "/"
      end
      r.robots "/robots.txt", allow: ["/"], disallow: ["/admin", "/private"]
    end
    Saci::TestSession.serve(router) do |app|
      response = app.get("/robots.txt")
      response.status_code.should eq(200)
      response.headers["Content-Type"].should contain("text/plain")
      response.body.should eq(
        "User-agent: *\n" \
        "Allow: /\n" \
        "Disallow: /admin\n" \
        "Disallow: /private\n" \
        "Sitemap: https://tools.example/sitemap.xml\n"
      )
      router.path_for("robots").should eq("/robots.txt")
    end
  end

  it "accepts explicit sitemap URLs and block-style rules" do
    router = Saci::Router.new.draw do |r|
      r.robots "/crawl.txt", base_url: "https://tools.example", user_agent: "ExampleBot", crawl_delay: 2 do |robots|
        robots.allow "/blog"
        robots.disallow "/drafts"
        robots.sitemap "/custom-sitemap.xml"
      end
    end
    Saci::TestSession.serve(router) do |app|
      body = app.get("/crawl.txt").body
      body.should eq(
        "User-agent: ExampleBot\n" \
        "Crawl-delay: 2\n" \
        "Allow: /blog\n" \
        "Disallow: /drafts\n" \
        "Sitemap: https://tools.example/custom-sitemap.xml\n"
      )
    end
  end

  it "uses the request host for a relative sitemap when no base URL is configured" do
    previous_base = Saci::SEO.base_url
    Saci::SEO.base_url = nil
    begin
      router = Saci::Router.new.draw do |r|
        r.robots "/robots.txt", sitemap: "/sitemap.xml", allow: "/"
      end
      Saci::TestSession.serve(router) do |app|
        body = app.get("/robots.txt", HTTP::Headers{"Host" => "crawler.example"}).body
        body.should contain("User-agent: *")
        body.should contain("Allow: /")
        body.should contain("Sitemap: http://crawler.example/sitemap.xml")
      end
    ensure
      Saci::SEO.base_url = previous_base
    end
  end
end
