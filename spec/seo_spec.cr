require "spec"
require "../src/saci"
require "../src/saci/seo"

class SeoPagesController < Saci::Controller
  def tool
    seo.title = "Gerador de <CPF>"
    seo.description = "Gera CPFs válidos"
    seo.image = "/og/cpf.png"
    seo.json_ld({"@type" => "WebApplication", "name" => "</script><script>alert(1)</script>"})
    render text: seo_tags
  end

  def custom
    seo.title = "Home"
    seo.full_title = true
    seo.canonical = "/pt"
    seo.robots = "noindex"
    seo.alternate("pt-BR", "/pt")
    seo.og(type: "article")
    seo.twitter(card: "summary")
    render text: "#{seo_tags}#{available_locales.join(",")}|#{locale_path(:en)}"
  end
end

def seo_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/plain", SeoPagesController, :custom
    r.locales(:pt, :en, default: :pt, hreflang: {"pt" => "pt-BR"}) do |l|
      l.get "/", SeoPagesController, :tool
      l.get "/password-generator", SeoPagesController, :tool
      l.only_locales(:pt) { |pt| pt.get "/cpf-generator", SeoPagesController, :tool }
    end
  end
end

describe Saci::SEO do
  before_each do
    Saci::SEO.base_url = "https://tools.example"
    Saci::SEO.site_name = "Tools"
  end

  after_each do
    Saci::SEO.base_url = nil
    Saci::SEO.site_name = nil
  end

  it "writes title, description, canonical, alternates, social tags and JSON-LD" do
    Saci::TestSession.serve(seo_router) do |app|
      body = app.get("/en/password-generator?utm=1").body
      body.should contain("<title>Gerador de &lt;CPF&gt; | Tools</title>")
      body.should contain(%(<meta name="description" content="Gera CPFs válidos">))
      body.should contain(%(<link rel="canonical" href="https://tools.example/en/password-generator">))
      body.should contain(%(<link rel="alternate" hreflang="pt-BR" href="https://tools.example/pt/password-generator">))
      body.should contain(%(<link rel="alternate" hreflang="en" href="https://tools.example/en/password-generator">))
      body.should contain(%(<link rel="alternate" hreflang="x-default" href="https://tools.example/pt/password-generator">))
      body.should contain(%(<meta property="og:image" content="https://tools.example/og/cpf.png">))
      body.should contain(%(<meta property="og:locale" content="en">))
      body.should contain(%(<meta property="og:site_name" content="Tools">))
      body.should contain(%(<meta name="twitter:card" content="summary_large_image">))
      body.should contain(%(<script type="application/ld+json">{"@type":"WebApplication","name":"\\u003c/script\\u003e\\u003cscript\\u003ealert(1)\\u003c/script\\u003e"}</script>))
      body.should_not contain("</script><script>")
    end
  end

  it "lists only the locales a page exists in and points x-default at / for the home page" do
    Saci::TestSession.serve(seo_router) do |app|
      cpf = app.get("/pt/cpf-generator").body
      cpf.should contain(%(hreflang="pt-BR"))
      cpf.should_not contain(%(hreflang="en"))
      cpf.should contain(%(<meta property="og:locale" content="pt_BR">))
      app.get("/en").body.should contain(%(<link rel="alternate" hreflang="x-default" href="https://tools.example/">))
    end
  end

  it "uses explicit values over the automatic ones" do
    Saci::TestSession.serve(seo_router) do |app|
      body = app.get("/plain").body
      body.should contain("<title>Home</title>")
      body.should contain(%(<link rel="canonical" href="https://tools.example/pt">))
      body.should contain(%(<meta name="robots" content="noindex">))
      body.scan(/hreflang=/).size.should eq(1)
      body.should contain(%(<meta property="og:type" content="article">))
      body.should_not contain(%(content="website"))
      body.scan(/twitter:card/).size.should eq(1)
      body.should end_with("|/en/plain")
    end
  end
end
