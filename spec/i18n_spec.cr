require "spec"
require "file_utils"
require "../src/saci"
require "./support/spec_tmp"

LOCALE_TMP = "#{SPEC_TMP}/saci-i18n"

def write_locale_file(name : String, content : String) : String
  Dir.mkdir_p(LOCALE_TMP)
  path = File.join(LOCALE_TMP, name)
  File.write(path, content)
  path
end

def with_i18n(files : Hash(String, String), &block : -> Nil) : Nil
  old_path = Saci::I18n.load_path.dup
  old_default = Saci::I18n.default_locale
  begin
    FileUtils.rm_rf(LOCALE_TMP)
    paths = files.map { |name, content| write_locale_file(name, content) }
    Saci::I18n.load_path.replace(paths)
    Saci::I18n.reload!
    Saci::I18n.locale = Saci::I18n.default_locale
    yield
  ensure
    Saci::I18n.load_path.replace(old_path)
    Saci::I18n.default_locale = old_default
    Saci::I18n.locale = old_default
    Saci::I18n.reload!
    FileUtils.rm_rf(LOCALE_TMP)
  end
end

EN_YML = <<-YAML
en:
  hello: "Hello"
  greeting: "Hello, %{name}!"
  items:
    zero: "no items"
    one: "%{count} item"
    other: "%{count} items"
  nested:
    deep:
      value: 42
YAML

ES_YML = <<-YAML
es:
  hello: "Hola"
  greeting: "Hola, %{name}!"
YAML

describe Saci::I18n do
  it "looks up simple and nested keys" do
    with_i18n({"en.yml" => EN_YML}) do
      Saci::I18n.t("hello").should eq("Hello")
      Saci::I18n.t(:hello).should eq("Hello")
      Saci::I18n.t("nested.deep.value").should eq("42")
    end
  end

  it "interpolates values and raises on missing ones" do
    with_i18n({"en.yml" => EN_YML}) do
      Saci::I18n.t("greeting", name: "Ada").should eq("Hello, Ada!")
      expect_raises(Saci::I18n::MissingInterpolation) do
        Saci::I18n.t("greeting")
      end
    end
  end

  it "pluralizes with zero/one/other and interpolates count" do
    with_i18n({"en.yml" => EN_YML}) do
      Saci::I18n.t("items", count: 0).should eq("no items")
      Saci::I18n.t("items", count: 1).should eq("1 item")
      Saci::I18n.t("items", count: 5).should eq("5 items")
    end
  end

  it "preserves empty interpolation markers and plural fallbacks" do
    files = {
      "en.yml" => EN_YML + "\n  empty_marker: \"keep %{} here\"\n  mixed:\n    other: \"%{count} of %{name}\"\n",
      "es.yml" => ES_YML,
    }
    with_i18n(files) do
      Saci::I18n.t("empty_marker").should eq("keep %{} here")
      Saci::I18n.t("mixed", count: 3, name: "Ada").should eq("3 of Ada")
      Saci::I18n.t("items", locale: "es", count: 0).should eq("0 items")
      Saci::I18n.t("items", locale: "es", count: 1).should eq("1 item")
      Saci::I18n.t("items", locale: "es", count: 4).should eq("4 items")
      Saci::I18n.raw("items", locale: "es", count: 2).should eq("%{count} items")
    end
  end

  it "falls back to the default locale, then a missing string" do
    with_i18n({"en.yml" => EN_YML, "es.yml" => ES_YML}) do
      Saci::I18n.t("hello", locale: :es).should eq("Hola")
      Saci::I18n.t("nested.deep.value", locale: :es).should eq("42")
      Saci::I18n.t("nope").should eq("translation missing: en.nope")
      Saci::I18n.t("nope", default: "fallback").should eq("fallback")
    end
  end

  it "supports with_locale nesting and restoration" do
    with_i18n({"en.yml" => EN_YML, "es.yml" => ES_YML}) do
      Saci::I18n.locale.should eq("en")
      Saci::I18n.with_locale(:es) do
        Saci::I18n.locale.should eq("es")
        Saci::I18n.with_locale(:en) do
          Saci::I18n.locale.should eq("en")
        end
        Saci::I18n.locale.should eq("es")
      end
      Saci::I18n.locale.should eq("en")
    end
  end

  it "keeps locales isolated across fibers" do
    with_i18n({"en.yml" => EN_YML, "es.yml" => ES_YML}) do
      done_ch = Channel(String).new(2)
      spawn do
        Saci::I18n.with_locale(:es) do
          sleep 0.05.seconds
          done_ch.send(Saci::I18n.t("hello"))
        end
      end
      spawn do
        Saci::I18n.with_locale(:en) do
          sleep 0.05.seconds
          done_ch.send(Saci::I18n.t("hello"))
        end
      end
      [done_ch.receive, done_ch.receive].sort.should eq(["Hello", "Hola"])
      Saci::I18n.locale.should eq("en")
    end
  end

  it "parses locales and Accept-Language headers" do
    with_i18n({"en.yml" => EN_YML, "es.yml" => ES_YML}) do
      Saci::I18n.available_locales.sort.should eq(["en", "es"])
      Saci::I18n.parse_locale("es").should eq("es")
      Saci::I18n.parse_locale("fr").should eq("en")
      Saci::I18n.parse_locale(nil).should eq("en")
      Saci::I18n.locale_from_header("es-MX,es;q=0.9,en;q=0.8").should eq("es")
      Saci::I18n.locale_from_header("fr-FR,de;q=0.7").should eq("en")
      Saci::I18n.locale_from_header(nil).should eq("en")
    end
  end

  it "translates via the controller helper with request locale" do
    with_i18n({"en.yml" => EN_YML, "es.yml" => ES_YML}) do
      router = Saci::Router.new.draw do |r|
        r.get "/hi", I18nDemoController, :show
      end
      Saci::TestSession.serve(router) do |app|
        app.get("/hi?locale=es&name=Ada").body.should eq("Hola, Ada!")
        app.get("/hi?name=Ada").body.should eq("Hello, Ada!")
      end
    end
  end
end

class I18nDemoController < Saci::Controller
  before_action :set_locale

  def show
    render text: t("greeting", name: params["name"]? || "?")
  end

  private def set_locale
    Saci::I18n.locale = Saci::I18n.parse_locale(params["locale"]?)
  end
end

describe "Saci::I18n.raw and tree" do
  it "returns translations without interpolating placeholders" do
    with_i18n({"en.yml" => "en:\n  counts:\n    parts: \"%{count} parts\"\n    items:\n      one: \"%{count} item\"\n      other: \"%{count} items\"\n"}) do
      Saci::I18n.raw("counts.parts").should eq("%{count} parts")
      Saci::I18n.raw("counts.items", count: 1).should eq("%{count} item")
      Saci::I18n.raw("counts.items", count: 3).should eq("%{count} items")
      Saci::I18n.raw("counts.nope", default: "x").should eq("x")
      expect_raises(Saci::I18n::MissingInterpolation) { Saci::I18n.t("counts.parts") }
    end
  end

  it "exports a subtree merged along the lookup chain" do
    files = {
      "en.yml" => "en:\n  tool:\n    title: Tool\n    counts:\n      parts: \"%{count} parts\"\n      words: \"%{count} words\"\n",
      "pt.yml" => "pt:\n  tool:\n    counts:\n      parts: \"%{count} partes\"\n    list: [a, b]\n",
    }
    with_i18n(files) do
      tree = Saci::I18n.tree("tool.counts", locale: "pt")
      tree["parts"].as_s.should eq("%{count} partes")
      tree["words"].as_s.should eq("%{count} words")
      tree.has_key?("title").should be_false
      Saci::I18n.tree("tool", locale: "pt")["list"].as_a.map(&.as_s).should eq(["a", "b"])
      Saci::I18n.tree("missing", locale: "pt").should be_empty
    end
  end
end

class I18nJsonController < Saci::Controller
  def show
    render text: "#{raw_t("tool.counts.parts")}|#{i18n_json("tool.counts")}"
  end
end

describe "i18n_json" do
  it "renders an attribute-safe JSON subtree" do
    with_i18n({"en.yml" => "en:\n  tool:\n    counts:\n      parts: \"%{count} <parts>\"\n"}) do
      router = Saci::Router.new.draw { |r| r.get "/", I18nJsonController, :show }
      Saci::TestSession.serve(router) do |app|
        app.get("/").body.should eq(%(%{count} <parts>|{&quot;parts&quot;:&quot;%{count} &lt;parts&gt;&quot;}))
      end
    end
  end
end

describe "Saci::I18n flattened tables" do
  it "preserves typed and array leaves for tree and string lookups" do
    yaml = <<-YAML
      en:
        typed:
          number: 42
          flag: true
          ratio: 1.5
          nothing: ~
          list: [a, 2, false]
      YAML
    with_i18n({"en.yml" => yaml}) do
      Saci::I18n.t("typed.number").should eq("42")
      Saci::I18n.t("typed.flag").should eq("true")
      Saci::I18n.t("typed.ratio").should eq("1.5")
      Saci::I18n.t("typed.nothing").should eq("")
      Saci::I18n.raw("typed.list").should eq("[\"a\", 2, false]")

      tree = Saci::I18n.tree("typed")
      tree["number"].as_i.should eq(42)
      tree["flag"].as_bool.should be_true
      tree["ratio"].as_f.should eq(1.5)
      tree["nothing"].raw.should be_nil
      list = tree["list"].as_a
      list[0].as_s.should eq("a")
      list[1].as_i.should eq(2)
      list[2].as_bool.should be_false

      list << JSON::Any.new("mutated")
      Saci::I18n.tree("typed")["list"].as_a.size.should eq(3)
    end
  end

  it "keeps the last value when later files change the leaf type" do
    with_i18n({
      "a.yml" => "en:\n  thing:\n    value: 42\n    other: [x]\n",
      "b.yml" => "en:\n  thing:\n    value: \"text\"\n    other: 7\n",
    }) do
      Saci::I18n.t("thing.value").should eq("text")
      Saci::I18n.raw("thing.other").should eq("7")
      tree = Saci::I18n.tree("thing")
      tree["value"].as_s.should eq("text")
      tree["other"].as_i.should eq(7)
    end
    with_i18n({
      "a.yml" => "en:\n  thing:\n    value: \"text\"\n    other: 7\n",
      "b.yml" => "en:\n  thing:\n    value: 42\n    other: [y]\n",
    }) do
      Saci::I18n.t("thing.value").should eq("42")
      Saci::I18n.raw("thing.other").should eq("[\"y\"]")
      tree = Saci::I18n.tree("thing")
      tree["value"].as_i.should eq(42)
      tree["other"].as_a.map(&.as_s).should eq(["y"])
    end
  end

  it "returns a copy of available locales" do
    with_i18n({"en.yml" => EN_YML, "es.yml" => ES_YML}) do
      locales = Saci::I18n.available_locales
      locales.clear
      Saci::I18n.available_locales.sort.should eq(["en", "es"])
    end
  end

  it "stores the locale on the current fiber and clears it" do
    with_i18n({"en.yml" => EN_YML, "es.yml" => ES_YML}) do
      Saci::I18n.clear_fiber_locale!
      Saci::I18n.fiber_locale?.should be_nil
      Saci::I18n.locale.should eq("en")
      Saci::I18n.locale = "es"
      Saci::I18n.fiber_locale?.should eq("es")
      Saci::I18n.locale.should eq("es")
      Saci::I18n.clear_fiber_locale!
      Saci::I18n.fiber_locale?.should be_nil
      Saci::I18n.locale.should eq("en")
    end
  end

  it "keeps previously registered pluralization rules when adding another" do
    files = {
      "xx.yml" => "xx:\n  units:\n    few: \"%{count} few\"\n    other: \"%{count} other\"\n",
      "yy.yml" => "yy:\n  units:\n    many: \"%{count} many\"\n    other: \"%{count} other\"\n",
    }
    with_i18n(files) do
      Saci::I18n.pluralization_rule(:xx) { |count| count == 2 ? "few" : "other" }
      Saci::I18n.pluralization_rule(:yy) { |count| count == 4 ? "many" : "other" }
      Saci::I18n.t("units", locale: "xx", count: 2).should eq("2 few")
      Saci::I18n.t("units", locale: "xx", count: 3).should eq("3 other")
      Saci::I18n.t("units", locale: "yy", count: 4).should eq("4 many")
      Saci::I18n.t("units", locale: "yy", count: 5).should eq("5 other")
    end
  end

  it "publishes reloaded tables atomically under concurrent lookups" do
    with_i18n({"en.yml" => EN_YML, "es.yml" => ES_YML}) do
      results = Channel(String?).new(4)
      4.times do
        spawn do
          failure : String? = nil
          begin
            300.times do |i|
              got = Saci::I18n.t("greeting", name: "Ada")
              unless got == "Hello, Ada!"
                failure ||= "got #{got.inspect}"
                break
              end
              Fiber.yield if i % 16 == 0
            end
          rescue ex
            failure ||= "#{ex.class}: #{ex.message}"
          end
          results.send(failure)
        end
      end
      reload_result = Channel(String?).new(1)
      spawn do
        failure : String? = nil
        begin
          20.times do
            Saci::I18n.reload!
            Fiber.yield
          end
        rescue ex
          failure = "#{ex.class}: #{ex.message}"
        end
        reload_result.send(failure)
      end
      failures = [] of String
      4.times { results.receive.try { |f| failures << f } }
      reload_result.receive.try { |f| failures << f }
      failures.should be_empty
      Saci::I18n.t("hello").should eq("Hello")
    end
  end
end
