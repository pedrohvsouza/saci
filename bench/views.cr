require "../src/saci"

QUICK = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"

# In-process benchmark for the rendering path:
#   - layout with importmap + stimulus tags (default and explicit groups)
#   - form with ~10 fields via FormBuilder
#   - list partial rendered 100 times with link_to/content_tag
#   - translation-heavy view (100 I18n.t calls)

module ViewsBench
  def self.temp_root : String
    dir = "/tmp/opencode/saci-views-bench-#{Process.pid}"
    Dir.mkdir_p(dir)
    manifest = {
      "application.js"                            => "application-a1b2c3d4.js",
      "turbo.js"                                  => "turbo-e5f6a7b8.js",
      "controllers/hello_controller.js"           => "controllers/hello_controller-01234567.js",
      "controllers/search_controller.js"          => "controllers/search_controller-89abcdef.js",
      "controllers/modal_controller.js"           => "controllers/modal_controller-fedcba98.js",
      "controllers/admin/dashboard_controller.js" => "controllers/admin/dashboard_controller-76543210.js",
      "controllers/admin/chart_controller.js"     => "controllers/admin/chart_controller-abcdef01.js",
    }
    path = File.join(dir, "manifest.json")
    File.write(path, manifest.to_json)
    Saci::Assets.configure(root: dir, manifest_path: path)
    dir
  end

  def self.setup_i18n : String
    dir = "/tmp/opencode/saci-views-bench-i18n-#{Process.pid}"
    Dir.mkdir_p(dir)
    yaml = String.build do |io|
      io << "en:\n"
      80.times { |i| io << "  k#{i}: \"Label number #{i}\"\n" }
      10.times { |i| io << "  g#{i}: \"Hello %{name} #{i}!\"\n" }
      10.times do |i|
        io << "  items#{i}:\n"
        io << "    zero: \"no items #{i}\"\n"
        io << "    one: \"%{count} item #{i}\"\n"
        io << "    other: \"%{count} items #{i}\"\n"
      end
    end
    path = File.join(dir, "en.yml")
    File.write(path, yaml)
    Saci::I18n.load_path.replace([path])
    Saci::I18n.reload!
    Saci::I18n.default_locale = "en"
    Saci::I18n.locale = "en"
    path
  end

  def self.measure(name : String, iterations : Int32, warmup : Int32 = 200, & : -> String) : String
    if QUICK
      iterations = [iterations // 5, 10].max
      warmup = [warmup, 20].min
    end
    warmup.times { yield }
    GC.collect
    bytes_before = GC.stats.total_bytes
    started = Time.instant
    result = ""
    iterations.times { result = yield }
    elapsed = (Time.instant - started).total_seconds
    bytes = GC.stats.total_bytes - bytes_before
    ops = iterations / elapsed
    puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [name, bytes.fdiv(iterations), ops]
    result
  end

  def self.run
    temp_root
    setup_i18n

    importmap = Saci::Importmap.draw do |map|
      map.pin "application", to: "app/javascript/application.js", preload: true
      map.pin "@hotwired/turbo", to: "vendor/javascript/turbo.js", preload: true
      map.pin "search", to: "app/javascript/controllers/search_controller.js"
      map.pin "admin/dashboard", to: "app/javascript/admin/dashboard_controller.js", preload: true, group: :admin
      map.pin "admin/chart", to: "app/javascript/admin/chart_controller.js", group: :admin
    end

    stimulus = Saci::Stimulus.draw do |map|
      map.controller "hello", path: "controllers/hello_controller"
      map.controller "search", path: "controllers/search_controller"
      map.controller "modal", path: "controllers/modal_controller"
      map.controller "admin--dashboard", path: "controllers/admin/dashboard_controller", group: :admin
      map.controller "admin--chart", path: "controllers/admin/chart_controller", group: :admin
    end

    body = Saci::Views.content_tag("main", "Welcome to Saci", class: "layout")
    layout = ->(tags : String) { "<!DOCTYPE html><html><head>#{tags}</head><body>#{body}</body></html>" }

    admin_groups = [:admin]

    measure("layout_default", 2_000) do
      layout.call(Saci::Views.importmap_tags(importmap) + "\n" + Saci::Views.stimulus_tags(stimulus))
    end

    measure("layout_admin_groups", 2_000) do
      layout.call(Saci::Views.importmap_tags(importmap, groups: admin_groups) + "\n" +
                  Saci::Views.stimulus_tags(stimulus, groups: admin_groups))
    end

    measure("form_builder_10_fields", 1_000) do
      builder = Saci::FormBuilder.new("/posts", "post", "csrf-token", nil, "post")
      fields = builder.label("title", "Title", class: "label") +
               builder.text_field("title", "Hello", class: "input", required: true) +
               builder.text_field("subtitle", "Sub", placeholder: "Subtitle") +
               builder.email_field("email", "ada@example.com") +
               builder.password_field("password") +
               builder.number_field("position", 3) +
               builder.textarea("body", "Some <body> content") +
               builder.check_box("published", true) +
               builder.select("category", ["tech", "news", "life"], "news") +
               builder.file_field("avatar", accept: "image/*") +
               builder.submit("Save", class: "btn")
      builder.build(fields)
    end

    items = Array.new(100) do |i|
      {title: "Item #{i} <script>", url: "/items/#{i}?ref=list", active: i % 3 == 0}
    end

    measure("list_partial_100_items", 200) do
      String.build do |io|
        io << Saci::Views.content_tag("ul", class: "items") do
          String.build do |inner|
            items.each do |item|
              link = Saci::Views.link_to(item[:title], item[:url], class: item[:active] ? "item active" : "item")
              inner << Saci::Views.content_tag("li", link, class: "row")
            end
          end
        end
      end
    end

    simple_keys = Array.new(80) { |i| "k#{i}" }
    greeting_keys = Array.new(10) { |i| "g#{i}" }
    plural_keys = Array.new(10) { |i| "items#{i}" }

    measure("i18n_view_100_lookups", 200) do
      String.build do |io|
        simple_keys.each do |key|
          io << "<p>" << Saci::I18n.t(key) << "</p>\n"
        end
        greeting_keys.each do |key|
          io << "<p>" << Saci::I18n.t(key, name: "Ada") << "</p>\n"
        end
        plural_keys.each_with_index do |key, i|
          io << "<p>" << Saci::I18n.t(key, count: i) << "</p>\n"
        end
      end
    end
  end
end

ViewsBench.run
