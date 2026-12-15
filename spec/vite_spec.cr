require "spec"
require "file_utils"
require "../src/saci"
require "./support/spec_tmp"

VITE_SPEC_ROOT = File.join(SPEC_TMP, "vite-islands")

private def write_vite_manifest(json : String) : Nil
  Dir.mkdir_p(File.join(VITE_SPEC_ROOT, ".vite"))
  File.write(File.join(VITE_SPEC_ROOT, ".vite", "manifest.json"), json)
end

class ViteDemoController < Saci::Controller
  def show
    render text: vite_tags + island_tag(:counter, {start: 3, label: %(<"x">)}, fallback: "<p>Loading</p>", class: "box")
  end
end

describe Saci::Vite do
  before_each do
    FileUtils.rm_rf(VITE_SPEC_ROOT)
    Saci::Vite.root = VITE_SPEC_ROOT
    Saci::Vite.dev_server = nil
    Saci::Vite.reset!
  end

  after_each do
    Saci::Vite.root = "public/islands"
    Saci::Vite.reset!
  end

  it "writes the entry, its CSS and modulepreload links for nested imports" do
    write_vite_manifest(<<-JSON)
      {
        "src/islands.ts": {"file": "assets/islands-a1.js", "imports": ["_shared-b2.js"], "css": ["assets/islands-c3.css"], "isEntry": true},
        "_shared-b2.js": {"file": "assets/shared-b2.js", "imports": ["_deep-d4.js"], "css": ["assets/shared-e5.css"]},
        "_deep-d4.js": {"file": "assets/deep-d4.js", "imports": ["_shared-b2.js"]},
        "src/islands/counter.tsx": {"file": "assets/counter-f6.js", "isDynamicEntry": true}
      }
      JSON
    html = Saci::Vite.tags(nonce: "abc")
    html.should contain(%(<link rel="stylesheet" href="/islands/assets/islands-c3.css">))
    html.should contain(%(<link rel="stylesheet" href="/islands/assets/shared-e5.css">))
    html.should contain(%(<link rel="modulepreload" href="/islands/assets/shared-b2.js">))
    html.should contain(%(<link rel="modulepreload" href="/islands/assets/deep-d4.js">))
    html.should_not contain("counter-f6")
    html.should end_with(%(<script type="module" nonce="abc" src="/islands/assets/islands-a1.js"></script>))
  end

  it "re-reads the manifest when it changes and explains a missing build" do
    Saci::Vite.tags.should start_with("<!-- vite entry src/islands.ts not built")
    write_vite_manifest(%({"src/islands.ts": {"file": "assets/one.js"}}))
    Saci::Vite.tags.should contain("assets/one.js")
    File.touch(File.join(VITE_SPEC_ROOT, ".vite", "manifest.json"), Time.utc + 5.seconds)
    write_vite_manifest(%({"src/islands.ts": {"file": "assets/two.js"}}))
    File.touch(File.join(VITE_SPEC_ROOT, ".vite", "manifest.json"), Time.utc + 10.seconds)
    Saci::Vite.tags.should contain("assets/two.js")
  end

  it "points at the dev server when one is configured" do
    Saci::Vite.dev_server = "http://localhost:5173/"
    html = Saci::Vite.tags("src/main.ts")
    html.should contain(%(src="http://localhost:5173/islands/@vite/client"))
    html.should contain(%(src="http://localhost:5173/islands/src/main.ts"))
  ensure
    Saci::Vite.dev_server = nil
  end

  it "renders island containers from controllers with escaped JSON props" do
    write_vite_manifest(%({"src/islands.ts": {"file": "assets/islands.js"}}))
    router = Saci::Router.new.draw { |r| r.get "/", ViteDemoController, :show }
    Saci::TestSession.serve(router) do |app|
      body = app.get("/").body
      body.should contain(%(src="/islands/assets/islands.js"))
      body.should contain(%(<div class="box" data-controller="island" data-island-name-value="counter" data-island-props-value="{&quot;start&quot;:3,&quot;label&quot;:&quot;&lt;\\&quot;x\\&quot;&gt;&quot;}"><p>Loading</p></div>))
    end
  end

  it "ships the island controller in the framework's Stimulus loader" do
    Saci::Stimulus::JS.should contain("window.SaciIslands")
    Saci::Stimulus::JS.should contain(%(registry.set("island", IslandController)))
  end
end
