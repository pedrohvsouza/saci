require "spec"
require "../src/saci"

class LocalizedPagesController < Saci::Controller
  def show
    render text: "#{Saci::I18n.locale}|#{Saci::Routes.current_router.not_nil!.path_for(:localized_tool)}"
  end
end

def localized_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/health", LocalizedPagesController, :show
    r.locales(:pt, :en, default: :pt, hreflang: {"pt" => "pt-BR"}) do |l|
      l.get "/", LocalizedPagesController, :show, as: :localized_home
      l.get "/password-generator", LocalizedPagesController, :show, as: :localized_tool
      l.only_locales(:pt) do |pt|
        pt.get "/cpf-generator", LocalizedPagesController, :show
      end
    end
  end
end

describe "Router#locales" do
  it "serves each locale under its prefix with I18n.locale set" do
    Saci::TestSession.serve(localized_router) do |app|
      app.get("/pt/password-generator").body.should eq("pt|/pt/password-generator")
      app.get("/en/password-generator").body.should eq("en|/en/password-generator")
      app.get("/en").body.should eq("en|/en/password-generator")
      app.get("/fr/password-generator").status_code.should eq(404)
    end
  end

  it "restricts routes declared in only_locales" do
    Saci::TestSession.serve(localized_router) do |app|
      app.get("/pt/cpf-generator").status_code.should eq(200)
      app.get("/en/cpf-generator").status_code.should eq(404)
    end
  end

  it "redirects / by cookie, then Accept-Language, then the default" do
    Saci::TestSession.serve(localized_router) do |app|
      plain = app.get("/")
      plain.status_code.should eq(302)
      plain.headers["Location"].should eq("/pt")
      plain.headers["Vary"].should contain("Accept-Language")
      app.get("/", HTTP::Headers{"Accept-Language" => "fr;q=1, en-US;q=0.8, pt;q=0.5"}).headers["Location"].should eq("/en")
      app.get("/", HTTP::Headers{"Accept-Language" => "pt-BR"}).headers["Location"].should eq("/pt")
      app.get("/?ref=x", HTTP::Headers{"Cookie" => "locale=en", "Accept-Language" => "pt"}).headers["Location"].should eq("/en?ref=x")
      app.get("/", HTTP::Headers{"Cookie" => "locale=xx"}).headers["Location"].should eq("/pt")
    end
  end

  it "reports per-page availability and swaps locale prefixes" do
    router = localized_router
    router.available_locales_for("/pt/password-generator").should eq(["pt", "en"])
    router.available_locales_for("/pt/cpf-generator").should eq(["pt"])
    router.available_locales_for("/health").should be_empty
    router.localized_path("/pt/password-generator?x=1", :en).should eq("/en/password-generator?x=1")
    router.localized_path("/pt", "en").should eq("/en")
    router.locale_config.not_nil!.hreflang_for("pt").should eq("pt-BR")
    router.localized_routes.map { |(route, locales)| {route.pattern, locales} }.should eq([
      {"/:locale", ["pt", "en"]},
      {"/:locale/password-generator", ["pt", "en"]},
      {"/:locale/cpf-generator", ["pt"]},
    ])
  end

  it "fills :locale in path helpers from the current locale" do
    router = localized_router
    Saci::I18n.with_locale("en") { router.path_for(:localized_tool).should eq("/en/password-generator") }
    router.path_for(:localized_tool, locale: "pt").should eq("/pt/password-generator")
  end

  it "rejects a default outside the list and only_locales outside locales" do
    expect_raises(ArgumentError) { Saci::Router.new.draw { |r| r.locales(:pt, default: :en) { } } }
    expect_raises(ArgumentError) { Saci::Router.new.draw { |r| r.only_locales(:pt) { } } }
    expect_raises(ArgumentError) do
      Saci::Router.new.draw { |r| r.locales(:pt, default: :pt) { |l| l.only_locales(:en) { } } }
    end
  end
end
