require "spec"
require "file_utils"
require "json"
require "../src/saci"
require "../src/saci/importmap"
require "../src/saci/turbo_drive"
require "../src/saci/stimulus"
require "../src/saci/pwa"
require "../src/saci/frontend"
require "../src/saci/cli/importmap_command"
require "./support/spec_tmp"

def frontend_tmp_dir(name : String, & : String ->) : Nil
  dir = File.join(SPEC_TMP, "saci-frontend-#{name}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

def with_frontend_assets_root(dir : String, & : ->) : Nil
  previous_root = Saci::Assets.root
  previous_manifest = Saci::Assets.manifest_path
  Saci::Assets.configure(root: dir)
  begin
    yield
  ensure
    Saci::Assets.configure(root: previous_root, manifest_path: previous_manifest)
    Saci::Importmap.reset!
  end
end

private def frontend_run_fibers(count : Int32, &block : Int32 ->) : Nil
  done = Channel(Exception?).new(count)
  count.times do |i|
    spawn do
      begin
        block.call(i)
        done.send(nil)
      rescue ex
        done.send(ex)
      end
    end
  end
  count.times do
    if ex = done.receive
      raise ex
    end
  end
end

describe "Saci::Importmap" do
  it "builds pins and standard imports JSON" do
    Saci::Importmap.reset!
    manifest = Saci::Importmap.draw do |map|
      map.pin "application", to: "app/javascript/application.js", preload: true
      map.pin "turbo", to: "vendor/javascript/turbo.js"
      map.pin "remote", to: "https://cdn.example.com/turbo.js"
    end

    manifest.pins.map(&.name).should eq(["application", "turbo", "remote"])
    imports = JSON.parse(manifest.to_json)["imports"]
    imports["application"].as_s.should eq("/assets/application.js")
    imports["turbo"].as_s.should eq("/assets/turbo.js")
    imports["remote"].as_s.should eq("https://cdn.example.com/turbo.js")
    manifest.preloads.map(&.name).should eq(["application"])
  end

  it "pins every .js file recursively with a name prefix" do
    frontend_tmp_dir("pin-all") do |dir|
      Dir.mkdir_p(File.join(dir, "app/javascript/controllers/nested"))
      File.write(File.join(dir, "app/javascript/controllers/hello_controller.js"), "export default class {}\n")
      File.write(File.join(dir, "app/javascript/controllers/nested/inner.js"), "export default 1\n")
      File.write(File.join(dir, "app/javascript/controllers/README.md"), "not a controller\n")

      with_frontend_assets_root(dir) do
        Saci::Importmap.reset!
        manifest = Saci::Importmap.draw do |map|
          map.pin_all_from "app/javascript/controllers", under: "controllers"
        end
        manifest.pins.map(&.name).should eq([
          "controllers/hello_controller",
          "controllers/nested/inner",
        ])
        imports = JSON.parse(manifest.to_json)["imports"]
        imports["controllers/hello_controller"].as_s.should eq("/assets/controllers/hello_controller.js")
        imports["controllers/nested/inner"].as_s.should eq("/assets/controllers/nested/inner.js")
      end
    end
  end

  it "resolves digest-fingerprinted paths through Saci::Assets" do
    frontend_tmp_dir("digest") do |dir|
      source = File.join(dir, "app/javascript")
      Dir.mkdir_p(File.join(source, "controllers"))
      File.write(File.join(source, "application.js"), "console.log('app')\n")
      File.write(File.join(source, "controllers/hello_controller.js"), "export default class {}\n")

      with_frontend_assets_root(dir) do
        Saci::Assets.build_manifest(source, File.join(dir, "public/assets"))
        Saci::Importmap.reset!
        manifest = Saci::Importmap.draw do |map|
          map.pin "application", to: "app/javascript/application.js", preload: true
          map.pin_all_from "app/javascript/controllers", under: "controllers"
        end

        imports = JSON.parse(manifest.to_json)["imports"]
        imports["application"].as_s.should match(%r{\A/assets/application-[0-9a-f]{64}\.js\z})
        imports["controllers/hello_controller"].as_s.should match(
          %r{\A/assets/controllers/hello_controller-[0-9a-f]{64}\.js\z}
        )

        manifest.pin("explicit", to: "/assets/application.js")
        Saci::Importmap.resolve(manifest.pins.last).should eq(imports["application"].as_s)
      end
    end
  end

  it "pins from the precompiled manifest when the source directory is gone" do
    frontend_tmp_dir("pin-all-precompiled") do |dir|
      source = File.join(dir, "app/javascript")
      Dir.mkdir_p(File.join(source, "controllers/nested"))
      File.write(File.join(source, "controllers/hello_controller.js"), "export default class {}\n")
      File.write(File.join(source, "controllers/nested/inner.js"), "export default 1\n")
      File.write(File.join(source, "controllers/README.md"), "not a controller\n")

      with_frontend_assets_root(dir) do
        Saci::Assets.build_manifest(source, File.join(dir, "public/assets"))
        FileUtils.rm_rf(source)
        Saci::Importmap.reset!
        manifest = Saci::Importmap.draw do |map|
          map.pin_all_from "app/javascript/controllers", under: "controllers", preload: true
        end

        manifest.pins.map(&.name).should eq([
          "controllers/hello_controller",
          "controllers/nested/inner",
        ])
        imports = JSON.parse(manifest.to_json)["imports"]
        imports["controllers/hello_controller"].as_s.should match(
          %r{\A/assets/controllers/hello_controller-[0-9a-f]{64}\.js\z}
        )
        imports["controllers/nested/inner"].as_s.should match(
          %r{\A/assets/controllers/nested/inner-[0-9a-f]{64}\.js\z}
        )
        manifest.preloads.map(&.name).should eq([
          "controllers/hello_controller",
          "controllers/nested/inner",
        ])
      end
    end
  end

  it "filters pins by group and always includes the default group" do
    Saci::Importmap.reset!
    manifest = Saci::Importmap.draw do |map|
      map.pin "application", to: "app/javascript/application.js", preload: true
      map.pin "admin", to: "app/javascript/admin.js", preload: true, group: :admin
      map.pin "report", to: "app/javascript/report.js", group: :reports
    end

    default_tags = Saci::Importmap.importmap_tags(manifest)
    default_tags.should contain(%("/assets/application.js"))
    default_tags.should contain(%(<link rel="modulepreload" href="/assets/application.js">))
    default_tags.should_not contain("/assets/admin.js")
    default_tags.should_not contain("/assets/report.js")

    admin_tags = Saci::Importmap.importmap_tags(manifest, groups: [:admin])
    admin_tags.should contain(%("/assets/application.js"))
    admin_tags.should contain(%("/assets/admin.js"))
    admin_tags.should contain(%(<link rel="modulepreload" href="/assets/admin.js">))
    admin_tags.should_not contain("/assets/report.js")

    imports = JSON.parse(manifest.to_json(groups: [:admin]))["imports"].as_h
    imports.keys.sort.should eq(["admin", "application"])
    manifest.pins_for([:reports]).map(&.name).should eq(["application", "report"])
    manifest.preloads(groups: [:admin]).map(&.name).should eq(["application", "admin"])
  end

  it "assigns groups to pins from pin_all_from" do
    frontend_tmp_dir("pin-group") do |dir|
      Dir.mkdir_p(File.join(dir, "app/javascript/admin"))
      File.write(File.join(dir, "app/javascript/admin/chart.js"), "export default 1\n")

      with_frontend_assets_root(dir) do
        Saci::Importmap.reset!
        manifest = Saci::Importmap.draw do |map|
          map.pin_all_from "app/javascript/admin", under: "admin", group: :admin
        end

        manifest.pins.map { |pin| {pin.name, pin.group} }.should eq([{"admin/chart", :admin}])
        Saci::Importmap.importmap_tags(manifest).should_not contain("admin/chart")
        Saci::Importmap.importmap_tags(manifest, groups: [:admin]).should contain("admin/chart")
      end
    end
  end

  it "escapes inline JSON so pin names cannot close the script element" do
    Saci::Importmap.reset!
    Saci::Importmap.pin(%(evil</script><!--<script>alert(1)</script>), to: "/assets/evil.js")
    manifest = Saci::Importmap.default
    tags = Saci::Importmap.importmap_tags(manifest, preload: false)

    tags.scan("</script>").size.should eq(1)
    tags.should_not contain("</script><script>")
    tags.should contain("evil<\\/script>")
    inline_json = tags[(tags.index('>').not_nil! + 1)..].sub("</script>", "")
    JSON.parse(inline_json)["imports"].as_h.size.should eq(1)
    JSON.parse(manifest.to_json)["imports"].as_h.size.should eq(1)
  end

  it "refreshes cached tags when pins or the asset manifest change" do
    frontend_tmp_dir("cache-invalidation") do |dir|
      source = File.join(dir, "app/javascript")
      Dir.mkdir_p(source)
      File.write(File.join(source, "application.js"), "console.log(1)\n")

      with_frontend_assets_root(dir) do
        Saci::Assets.build_manifest(source, File.join(dir, "public/assets"))
        manifest = Saci::Importmap::Manifest.new
        manifest.pin "application", to: "app/javascript/application.js", preload: true
        initial = Saci::Importmap.importmap_tags(manifest)
        initial.should contain("/assets/application-")
        initial.should_not contain("extra")

        manifest.pin "extra", to: "app/javascript/application.js", preload: true
        updated = Saci::Importmap.importmap_tags(manifest)
        updated.should contain("extra")

        manifest.pins << Saci::Importmap::Pin.new("direct", to: "app/javascript/application.js", preload: true)
        Saci::Importmap.importmap_tags(manifest).should contain("direct")

        File.write(File.join(source, "application.js"), "console.log(2)\n")
        Saci::Assets.build_manifest(source, File.join(dir, "public/assets"))
        changed = Saci::Importmap.importmap_tags(manifest)
        changed.should_not eq(updated)
      end
    end
  end

  it "serves concurrent cache hits and group caches identically" do
    Saci::Importmap.draw do |map|
      map.pin "application", to: "app/javascript/application.js", preload: true
      map.pin "admin", to: "app/javascript/admin.js", preload: true, group: :admin
      map.pin "report", to: "app/javascript/report.js", group: :reports
    end
    expected_default = Saci::Importmap.importmap_tags
    expected_admin = Saci::Importmap.importmap_tags(groups: [:admin])
    expected_reports = Saci::Importmap.importmap_tags(groups: [:reports])
    frontend_run_fibers(16) do |i|
      100.times do
        case i % 3
        when 0
          Saci::Importmap.importmap_tags.should eq(expected_default)
        when 1
          Saci::Importmap.importmap_tags(groups: [:admin]).should eq(expected_admin)
        else
          Saci::Importmap.importmap_tags(groups: [:reports]).should eq(expected_reports)
        end
      end
    end
  end

  it "caches plain tags while honoring per-call preload and nonce options" do
    Saci::Importmap.reset!
    manifest = Saci::Importmap.draw do |map|
      map.pin "application", to: "app/javascript/application.js", preload: true
    end
    plain = Saci::Importmap.importmap_tags(manifest)
    Saci::Importmap.importmap_tags(manifest).should eq(plain)
    no_preload = Saci::Importmap.importmap_tags(manifest, preload: false)
    no_preload.should_not contain("modulepreload")
    no_preload.should contain("/assets/application.js")
    nonced = Saci::Importmap.importmap_tags(manifest, nonce: %(n"1))
    nonced.should contain(%(<script type="importmap" nonce="n&quot;1">))
    nonced.should contain(%(<link rel="modulepreload" href="/assets/application.js" nonce="n&quot;1">))
    plain.should_not contain("nonce")
  end

  it "renders modulepreload links for flagged pins" do
    Saci::Importmap.reset!
    Saci::Importmap.pin("application", to: "app/javascript/application.js", preload: true)
    tags = Saci::Importmap.importmap_tags
    tags.should start_with(%(<script type="importmap">))
    tags.should contain(%(<link rel="modulepreload" href="/assets/application.js">))
    tags.should contain(%("/assets/application.js"))
  end

  it "writes config/importmap.json and leaves rooted paths alone" do
    frontend_tmp_dir("write") do |dir|
      path = File.join(dir, "config/importmap.json")
      Saci::Importmap.reset!
      Saci::Importmap.pin("custom", to: "/custom/name.js")
      Saci::Importmap.write(path, Saci::Importmap.default).should eq(path)
      content = File.read(path)
      content.ends_with?("\n").should be_true
      JSON.parse(content)["imports"]["custom"].as_s.should eq("/custom/name.js")
    end
  end
end

describe "Saci::TurboDrive" do
  it "ships the vendored dependency-free implementation as a resource" do
    js = Saci::TurboDrive::JS
    js.should contain("DOMParser")
    js.should contain("pushState")
    js.should contain("replaceState")
    js.should contain("popstate")
    js.should contain("before-fetch-request")
    js.should contain("data-turbo")
    js.should contain("SaciTurboDrive")
    js.should_not contain("import ")
  end

  it "emits a meta marker and module script when enabled" do
    previous = Saci.config.turbo_drive
    begin
      Saci.config.turbo_drive = true
      tags = Saci::TurboDrive.turbo_drive_tags
      tags.should contain(%(<meta name="turbo-drive" content="enabled">))
      tags.should contain(%(<script type="module" src="#{Saci::FrameworkAssets.turbo_drive.path}" data-turbo-drive></script>))
      tags.should_not contain("SaciTurboDrive")
      inline = Saci::TurboDrive.turbo_drive_tags(inline: true)
      inline.should contain(%(<script type="module" data-turbo-drive>))
      inline.should contain("SaciTurboDrive")
      Saci.turbo_drive?.should be_true
    ensure
      Saci.config.turbo_drive = previous
    end
  end

  it "returns nothing when globally disabled but allows a local override" do
    previous = Saci.config.turbo_drive
    begin
      Saci.config.turbo_drive = false
      Saci::TurboDrive.turbo_drive_tags.should eq("")
      Saci::TurboDrive.turbo_drive_tags(enabled: true).should contain("data-turbo-drive")
    ensure
      Saci.config.turbo_drive = previous
    end
  end
end

describe "Saci::Stimulus" do
  it "stores a controller manifest and emits the loader" do
    Saci::Stimulus.reset!
    manifest = Saci::Stimulus.draw do |map|
      map.controller "hello", path: "controllers/hello_controller"
      map.controller "world"
    end

    manifest.stimulus_controllers.map(&.identifier).should eq(["hello", "world"])
    manifest.to_h["world"].should eq("controllers/world_controller")
    tags = Saci::Stimulus.stimulus_tags(manifest)
    tags.should contain(%(<meta name="stimulus-controllers" content="hello world">))
    tags.should contain(%(<script type="application/json" data-stimulus-modules>{"hello":"controllers/hello_controller","world":"controllers/world_controller"}</script>))
    tags.should contain(%(<script type="module" src="#{Saci::FrameworkAssets.stimulus.path}" data-stimulus></script>))
    # The manifest data block precedes the loader that reads it.
    tags.index!("data-stimulus-modules").should be < tags.index!("data-stimulus>")
    inline = Saci::Stimulus.stimulus_tags(manifest, inline: true)
    inline.should contain(%(window.__SACI_STIMULUS_MODULES__ = {"hello":"controllers/hello_controller","world":"controllers/world_controller"};))
    inline.should contain(%(<script type="module" data-stimulus>))
    inline.should contain("SaciStimulus")
  end

  it "vendors data-controller, data-action, targets and values support" do
    js = Saci::Stimulus::JS
    js.should contain("data-controller")
    js.should contain("data-action")
    js.should contain("-target")
    js.should contain("-value")
    js.should contain("SaciStimulus")
    js.should contain("MutationObserver")
    js.should contain("turbo:load")
    js.should_not contain("import {")
  end

  it "hands elements over to a controller registered again under the same identifier" do
    js = Saci::Stimulus::JS
    register = js[js.index!("register: function (identifier, ControllerClass)")..]
    register = register[0, register.index!("unregister:")]
    register.should contain("disconnectEverywhere(identifier)")
    js.should contain("function disconnectEverywhere(identifier)")
  end

  it "filters controllers by group and always includes the default group" do
    Saci::Stimulus.reset!
    manifest = Saci::Stimulus.draw do |map|
      map.controller "hello"
      map.controller "admin_panel", path: "controllers/admin_panel_controller", group: :admin
    end

    tags = Saci::Stimulus.stimulus_tags(manifest)
    tags.should contain("hello")
    tags.should_not contain("admin-panel")
    tags.should_not contain("admin_panel")
    inline = Saci::Stimulus.stimulus_tags(manifest, inline: true)
    inline.should contain(%({"hello":"controllers/hello_controller"}))
    inline.should_not contain("admin-panel")

    admin = Saci::Stimulus.stimulus_tags(manifest, groups: [:admin])
    admin.should contain(%(<meta name="stimulus-controllers" content="hello admin-panel">))
    admin.should contain(%({"hello":"controllers/hello_controller","admin-panel":"controllers/admin_panel_controller"}))
    inline_admin = Saci::Stimulus.stimulus_tags(manifest, groups: [:admin], inline: true)
    inline_admin.should contain("admin-panel")
    manifest.to_h(groups: [:admin]).keys.sort.should eq(["admin-panel", "hello"])
    manifest.to_h.keys.sort.should eq(["admin-panel", "hello"])
  end

  it "refreshes cached tags when controllers change" do
    Saci::Stimulus.reset!
    manifest = Saci::Stimulus::Manifest.new
    manifest.controller "hello"
    first = Saci::Stimulus.stimulus_tags(manifest)
    first.should contain("hello")

    manifest.controller "world"
    second = Saci::Stimulus.stimulus_tags(manifest)
    second.should contain("world")
    second.should_not eq(first)

    manifest.stimulus_controllers << Saci::Stimulus::ControllerEntry.new("direct")
    Saci::Stimulus.stimulus_tags(manifest).should contain("direct")
  end

  it "caches external tags and applies per-call nonce and inline options" do
    Saci::Stimulus.reset!
    manifest = Saci::Stimulus.draw do |map|
      map.controller "hello"
    end
    plain = Saci::Stimulus.stimulus_tags(manifest)
    Saci::Stimulus.stimulus_tags(manifest).should eq(plain)
    plain.should contain(%(<script type="module" src="#{Saci::FrameworkAssets.stimulus.path}" data-stimulus></script>))
    nonced = Saci::Stimulus.stimulus_tags(manifest, nonce: "abc")
    nonced.should contain(%(src="#{Saci::FrameworkAssets.stimulus.path}" data-stimulus nonce="abc">))
    Saci::Stimulus.stimulus_tags(manifest, inline: true).should contain("SaciStimulus")
  end

  it "serves concurrent cache hits and group caches identically" do
    Saci::Stimulus.draw do |map|
      map.controller "hello"
      map.controller "admin_panel", group: :admin
      map.controller "reporter", group: :reports
    end
    expected_default = Saci::Stimulus.stimulus_tags
    expected_admin = Saci::Stimulus.stimulus_tags(groups: [:admin], inline: true)
    expected_reports = Saci::Stimulus.stimulus_tags(groups: [:reports])
    frontend_run_fibers(16) do |i|
      100.times do
        case i % 3
        when 0
          Saci::Stimulus.stimulus_tags.should eq(expected_default)
        when 1
          Saci::Stimulus.stimulus_tags(groups: [:admin], inline: true).should eq(expected_admin)
        else
          Saci::Stimulus.stimulus_tags(groups: [:reports]).should eq(expected_reports)
        end
      end
    end
  end

  it "normalizes manifest identifiers, module paths and nested controllers" do
    Saci::Stimulus.reset!
    manifest = Saci::Stimulus.draw do |map|
      map.controller "spike_map", path: "controllers/spike_map_controller"
      map.controller "admin/NestedWidget"
    end

    manifest.stimulus_controllers.map(&.identifier).should eq(["spike-map", "admin--nested-widget"])
    manifest.to_h["spike-map"].should eq("controllers/spike_map_controller")
    manifest.to_h["admin--nested-widget"].should eq("controllers/admin/nested_widget_controller")
    tags = Saci::Stimulus.stimulus_tags(manifest)
    tags.should contain(%({"spike-map":"controllers/spike_map_controller","admin--nested-widget":"controllers/admin/nested_widget_controller"}))
    tags.should contain(%(<meta name="stimulus-controllers" content="spike-map admin--nested-widget">))

    Saci::Stimulus.controller("spike_map", path: "controllers/other_controller")
    manifest.to_h.size.should eq(2)
    manifest.to_h["spike-map"].should eq("controllers/other_controller")
  end

  it "normalizes identifiers in the loader" do
    js = Saci::Stimulus::JS
    js.should contain("function normalizeIdentifier(name)")
    js.should contain("normalizeModules(manifestFromDocument())")
    js.should contain("normalizeIdentifier(parsed.identifier) !== identifier")
    js.should contain("map.get(normalizeIdentifier(identifier))")
  end

  it "generates controller templates and normalizes identifiers" do
    Saci::Stimulus.identifier_for("HelloController").should eq("hello")
    Saci::Stimulus.identifier_for("hello_controller").should eq("hello")
    Saci::Stimulus.identifier_for("spike_map_controller").should eq("spike-map")
    Saci::Stimulus.identifier_for("nested/MyWidget").should eq("nested--my-widget")

    source = Saci::Stimulus.stimulus_controller("HelloController", ["greet"])
    source.should contain(%(// app/javascript/controllers/hello_controller.js))
    source.should contain(%(export default class extends window.SaciStimulus.Controller))
    source.should contain(%(data-controller="hello"))
    source.should contain(%(data-action="click->hello#greet"))
    source.should contain("greet(event)")
    nested = Saci::Stimulus.stimulus_controller("admin/spike_map")
    nested.should contain(%(// app/javascript/controllers/admin/spike_map_controller.js))
    nested.should contain(%(data-controller="admin--spike-map"))
    Saci::CLI::Generate.stimulus_controller("hello").should eq(Saci::Stimulus.controller_template("hello"))
  end
end

describe "Saci::PWA" do
  it "generates a parseable web app manifest" do
    json = Saci::PWA.manifest_json(
      name: "Saci App",
      short_name: "Saci",
      start_url: "/app",
      theme_color: "#123456",
      description: nil
    )
    parsed = JSON.parse(json)
    parsed["name"].as_s.should eq("Saci App")
    parsed["short_name"].as_s.should eq("Saci")
    parsed["start_url"].as_s.should eq("/app")
    parsed["theme_color"].as_s.should eq("#123456")
    parsed["display"].as_s.should eq("standalone")
    parsed["icons"].as_a.size.should eq(2)
    parsed.as_h.has_key?("description").should be_false
  end

  it "supports custom icons and writes manifest/service-worker templates" do
    frontend_tmp_dir("pwa") do |dir|
      manifest_path = File.join(dir, "public/manifest.json")
      worker_path = File.join(dir, "public/service-worker.js")
      icons = [Saci::PWA::Icon.new("/custom.png", "144x144", "image/png")]

      Saci::PWA.write_manifest(manifest_path, name: "PWA", icons: icons).should eq(manifest_path)
      JSON.parse(File.read(manifest_path))["icons"].as_a.first["src"].as_s.should eq("/custom.png")

      Saci::PWA.write_service_worker(
        worker_path,
        version: "v7",
        precache: ["/", "/app.js"],
        offline_url: "/offline.html"
      ).should eq(worker_path)
      source = File.read(worker_path)
      source.should contain(%(const VERSION = "v7";))
      source.should contain(%(const CACHE_NAME = "saci-pwa-v7";))
      source.should contain(%(const PRECACHE_URLS = ["/","/app.js"];))
      source.should contain(%(const OFFLINE_URL = "/offline.html";))
      source.should contain("cache.match(OFFLINE_URL)")
      source.should contain("skipWaiting")
    end
  end

  it "renders manifest, theme and service-worker registration tags" do
    tags = Saci::PWA.pwa_tags(
      manifest_path: "/manifest.json",
      service_worker: "/service-worker.js",
      theme_color: "#0f172a",
      icon: "/icon-192.png"
    )
    tags.should contain(%(<link rel="manifest" href="/manifest.json">))
    tags.should contain(%(<meta name="theme-color" content="#0f172a">))
    tags.should contain(%(<link rel="apple-touch-icon" href="/icon-192.png">))
    tags.should contain(%(navigator.serviceWorker.register("/service-worker.js", { scope: "/" })))
    Saci::PWA.pwa_tags(service_worker: nil).should_not contain("serviceWorker")
  end
end

class FrontendDemoController < Saci::Controller
  def index
    html = [
      importmap_tags,
      turbo_drive_tags,
      stimulus_tags,
      pwa_tags(theme_color: "#000000"),
      turbo_stream_from("room:1"),
      turbo_stream("append", target: "msgs", html: "<p>hi</p>"),
      turbo_frame_tag("profile") { "<p>x</p>" },
    ].join("\n")
    render html: html
  end

  def grouped
    render html: [importmap_tags(groups: [:admin]), stimulus_tags(groups: [:admin], inline: true)].join("\n")
  end
end

def frontend_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/frontend", FrontendDemoController, :index
    r.get "/frontend/groups", FrontendDemoController, :grouped
  end
end

describe "frontend tag helpers" do
  it "exposes every helper in controller/ECR context exactly once" do
    Saci::Importmap.reset!
    Saci::Stimulus.reset!
    Saci::TestSession.serve(frontend_router) do |app|
      response = app.get("/frontend")
      response.status_code.should eq(200)
      response.body.should contain(%(<script type="importmap">))
      response.body.should contain(%(<script type="module" src="#{Saci::FrameworkAssets.turbo_drive.path}" data-turbo-drive></script>))
      response.body.should contain(%(data-stimulus))
      response.body.should contain(%(<link rel="manifest" href="/manifest.json">))
      response.body.should contain(%(<turbo-cable-stream-source channel="Saci::Turbo::StreamsChannel" stream="room:1">))
      response.body.should contain(%(<turbo-stream action="append" target="msgs"><template><p>hi</p></template></turbo-stream>))
      response.body.should contain(%(<turbo-frame id="profile"><p>x</p></turbo-frame>))
    end
  end

  it "forwards groups from the controller helpers" do
    Saci::Importmap.draw do |map|
      map.pin "application", to: "app/javascript/application.js"
      map.pin "admin", to: "app/javascript/admin.js", group: :admin
    end
    Saci::Stimulus.draw do |map|
      map.controller "hello"
      map.controller "admin_panel", group: :admin
    end
    Saci::TestSession.serve(frontend_router) do |app|
      plain = app.get("/frontend").body
      plain.should contain("/assets/application.js")
      plain.should_not contain("/assets/admin.js")
      plain.should_not contain("admin-panel")
      grouped = app.get("/frontend/groups").body
      grouped.should contain("/assets/application.js")
      grouped.should contain("/assets/admin.js")
      grouped.should contain("admin-panel")
    end
  end

  it "escapes stream names and targets in tag helpers" do
    Saci::Turbo.turbo_stream_from(%(a"b)).should contain(%(stream="a&quot;b"))
    Saci::Turbo.turbo_stream("append", target: %(a"b), html: "<p>x</p>").should contain(%(target="a&quot;b"))
    Saci::Turbo.turbo_stream("append", "msgs", "<p>x</p>").should eq(
      %(<turbo-stream action="append" target="msgs"><template><p>x</p></template></turbo-stream>)
    )
    Saci::Views.turbo_frame_tag("profile") { "<p>raw</p>" }.should eq(
      %(<turbo-frame id="profile"><p>raw</p></turbo-frame>)
    )
  end

  it "does not redefine turbo_frame_tag on Controller" do
    source = File.read("src/saci/frontend.cr")
    source.scan(/def self\.turbo_frame_tag/).size.should eq(1)
    source.scan(/def turbo_frame_tag/).size.should eq(0)

    controller_definitions = Dir.glob("src/saci/**/*.cr").sum do |path|
      File.read(path).scan(/def turbo_frame_tag/).size
    end
    controller_definitions.should eq(1)
  end
end

describe "Saci::CLI::ImportmapCommand" do
  it "installs config/importmap.json and scaffolds application.js" do
    frontend_tmp_dir("cli-install") do |dir|
      Dir.cd(dir) do
        Saci::Importmap.reset!
        io = IO::Memory.new
        Saci::CLI::ImportmapCommand.run(["install"], io).should eq(0)
        File.file?("config/importmap.json").should be_true
        File.file?("app/javascript/application.js").should be_true
        imports = JSON.parse(File.read("config/importmap.json"))["imports"]
        imports["application"].as_s.should eq("/assets/application.js")
        io.to_s.should contain("Wrote config/importmap.json")

        json_io = IO::Memory.new
        Saci::CLI::ImportmapCommand.run(["json"], json_io).should eq(0)
        JSON.parse(json_io.to_s)["imports"]["application"].as_s.should eq("/assets/application.js")
      end
    end
  end

  it "pins a package and prints an explicit manifest path" do
    frontend_tmp_dir("cli-pin") do |dir|
      Dir.cd(dir) do
        Saci::Importmap.reset!
        io = IO::Memory.new
        Saci::CLI::ImportmapCommand.run(["pin", "turbo", "--to=vendor/javascript/turbo.js", "--preload"], io).should eq(0)
        imports = JSON.parse(File.read("config/importmap.json"))["imports"]
        imports["turbo"].as_s.should eq("/assets/turbo.js")

        output = IO::Memory.new
        Saci::CLI::ImportmapCommand.run(["json", "--output=config/printed.json"], output).should eq(0)
        File.file?("config/printed.json").should be_true
        JSON.parse(File.read("config/printed.json"))["imports"]["turbo"].as_s.should eq("/assets/turbo.js")
      end
    end
  end
end
