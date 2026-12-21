require "ecr"
require "./output_buffer"
require "./assets"
require "./asset_tags"
require "./view_helpers"
require "./form_helpers"
require "./http_range"
require "./mime_types"

module Saci
  # Shared view helpers (also exposed as controller instance methods so
  # templates can call `markdown(...)`, `page_numbers(...)`, `rss_feed(...)`
  # directly).
  module Views
    # Minimal XSS-safe markdown: the input is HTML-escaped FIRST, then a
    # small subset is rendered — fenced code blocks, inline code, **bold**,
    # *italic*, [links](url) (http/https/relative only), `#` headings, and
    # blank-line-separated paragraphs. Anything else stays escaped text.
    def self.markdown(text : String) : String
      # Split out fenced code blocks first so their contents are never
      # formatted (only escaped).
      segments = [] of Tuple(Bool, String)
      pos = 0
      text.scan(/(?ms)^```(\w*)\n(.*?)^```[ \t]*$/) do |m|
        segments << {false, text[pos...m.begin(0)]} if m.begin(0) > pos
        segments << {true, m[2].rstrip}
        pos = m.end(0)
      end
      segments << {false, text[pos..]} if pos < text.size
      segments << {false, text} if segments.empty?
      segments.map do |(is_code, content)|
        if is_code
          %(<pre><code>#{HTML.escape(content)}</code></pre>)
        else
          render_markdown_text(content)
        end
      end.join("\n")
    end

    private def self.render_markdown_text(text : String) : String
      esc = HTML.escape(text)
      # Inline code (already escaped).
      esc = esc.gsub(/`([^`]+?)`/) { |_, m| "<code>#{m[1]}</code>" }
      # Links first (so `**` inside URLs is not mangled): only safe targets.
      esc = esc.gsub(/\[([^\]]+?)\]\(([^)\s]+?)\)/) do |_, m|
        label, url = m[1], m[2]
        if url.starts_with?("http://") || url.starts_with?("https://") || url.starts_with?("/") || url.starts_with?("#")
          %(<a href="#{url}">#{label}</a>)
        else
          label
        end
      end
      esc = esc.gsub(/\*\*([^*]+?)\*\*/) { |_, m| "<strong>#{m[1]}</strong>" }
      esc = esc.gsub(/(^|[^*\w])\*([^*\n]+?)\*/) { |_, m| "#{m[1]}<em>#{m[2]}</em>" }
      # Headings (# .. ###) and paragraphs.
      esc.split(/\n{2,}/).map do |para|
        para = para.strip
        if m = para.match(/\A(\#{1,3}) (.*)\z/m)
          level = m[1].size
          "<h#{level}>#{m[2].strip}</h#{level}>"
        elsif para.empty?
          ""
        else
          "<p>#{para.gsub(/\n/, "<br>")}</p>"
        end
      end.reject(&.empty?).join("\n")
    end

    # Page-number navigation (`/stories`, `/stories/page/2`, ...). `base`
    # may contain a `:page` (or `%{page}`) placeholder; otherwise page 1
    # links to `base` itself and the rest to `base/page/N` (or `?page=N`
    # when `base` already has a query string). Returns `""` for one page.
    # Link texts are translated like `Saci::Pagination.paginate_nav`.
    def self.page_numbers(current : Int32, total : Int32, base : String, window : Int32 = 2) : String
      return "" if total <= 1
      current = current.clamp(1, total)
      pages = [] of Int32?
      (1..total).each do |p|
        if p == 1 || p == total || (p - current).abs <= window
          pages << p
        elsif pages.last != nil
          pages << nil
        end
      end
      String.build do |io|
        io << Saci::Pagination.nav_open_tag
        if current > 1
          io << %(<a href="#{HTML.escape(page_url(base, current - 1))}" rel="prev">#{Saci::Pagination.label(:prev)}</a>)
        end
        pages.each do |p|
          if p.nil?
            io << %(<span class="gap">#{Saci::Pagination.label(:gap)}</span>)
          elsif p == current
            io << %(<span class="current">#{p}</span>)
          else
            io << %(<a href="#{HTML.escape(page_url(base, p))}">#{p}</a>)
          end
        end
        if current < total
          io << %(<a href="#{HTML.escape(page_url(base, current + 1))}" rel="next">#{Saci::Pagination.label(:next)}</a>)
        end
        io << "</nav>"
      end
    end

    private def self.page_url(base : String, page : Int32) : String
      if base.includes?(":page")
        base.sub(":page", page.to_s)
      elsif base.includes?("%{page}")
        base.gsub("%{page}", page.to_s)
      elsif base.includes?("?")
        "#{base}&page=#{page}"
      elsif page == 1
        base
      else
        stripped = base.ends_with?("/") ? base[0...-1] : base
        "#{stripped}/page/#{page}"
      end
    end

    # One RSS item for `rss_feed` (render the result with `render xml:`).
    struct RSSItem
      getter title : String
      getter link : String
      getter description : String
      getter pub_date : Time?
      getter guid : String?

      def initialize(@title : String, @link : String, @description : String, @pub_date : Time? = nil, @guid : String? = nil)
      end
    end

    # Builds an RSS 2.0 feed string (all text escaped).
    def self.rss_feed(*, title : String, link : String, description : String, items : Array(RSSItem)) : String
      String.build do |io|
        io << %(<?xml version="1.0" encoding="UTF-8"?>\n<rss version="2.0">\n<channel>\n)
        io << "<title>#{HTML.escape(title)}</title>\n"
        io << "<link>#{HTML.escape(link)}</link>\n"
        io << "<description>#{HTML.escape(description)}</description>\n"
        items.each do |item|
          io << "<item>\n"
          io << "<title>#{HTML.escape(item.title)}</title>\n"
          io << "<link>#{HTML.escape(item.link)}</link>\n"
          io << "<description>#{HTML.escape(item.description)}</description>\n"
          if date = item.pub_date
            io << "<pubDate>#{HTML.escape(date.to_utc.to_s("%a, %d %b %Y %H:%M:%S GMT"))}</pubDate>\n"
          end
          io << "<guid>#{HTML.escape(item.guid || item.link)}</guid>\n"
          io << "</item>\n"
        end
        io << "</channel>\n</rss>\n"
      end
    end

    # ```
    # # In an ECR template (controller instance context):
    # <%= cache(cache_key(@post)) { render_partial("posts/post", post: @post) } %>
    # <%= cache("sidebar", expires_in: 5.minutes) { render_partial("shared/sidebar") } %>
    # ```
    #
    # Miss renders the block and stores the String in `Saci::Cache`; hit
    # returns the stored String without running the block. Fail-open: a
    # `Saci::Cache::RedisDown` on read renders uncached (and on write serves
    # the rendered fragment without storing it), so a cache outage never
    # breaks pages. The block runs at most once per call.
    #
    # Russian-doll invalidation: nest `cache` calls for inner/outer fragments.
    # An inner hit is reused when the outer misses (the outer re-renders
    # around it). Deleting an inner key does NOT expire an outer entry that
    # already embedded the old inner HTML — bust the outer entry explicitly
    # (`Saci::Cache.delete(outer_key)`), bump `version:`, or couple the keys
    # by embedding the inner key in the outer one
    # (`cache("page/#{cache_key(@post)}") { ... }`), so touching the record
    # changes the outer key too.
    def self.cache(key, expires_in : Time::Span? = nil, version : Int? = nil, &block : -> String) : String
      full = expand_fragment_key(key, version)
      begin
        if hit = Cache.read(full)
          return hit
        end
      rescue Cache::RedisDown
        return block.call
      end
      rendered = block.call
      begin
        Cache.write(full, rendered, expires_in)
      rescue Cache::RedisDown
        # Fail-open: serve the rendered fragment without storing it.
      end
      rendered
    end

    # Plain keys pass through (`"sidebar"`); `version:` appends a `:vN`
    # suffix (`cache_key("sidebar", version: 2) # => "sidebar:v2"`), so a
    # deploy-time bump expires the entry without a `delete`.
    def self.cache_key(key : String, version : Int? = nil) : String
      version ? "#{key}:v#{version}" : key
    end

    def self.cache_key(key : Symbol, version : Int? = nil) : String
      cache_key(key.to_s, version: version)
    end

    # Record key (`table/id-updated_at`), mirroring the `stale?(record)` etag
    # logic: touching the record (bumps `updated_at`) changes the key.
    # Records without an `updated_at` value key as `table/id`.
    def self.cache_key(record : Record::Base, version : Int? = nil) : String
      pk = record.class.primary_key_name
      id_value = record.__saci_get_attr(pk)
      updated = record.__saci_get_attr("updated_at")
      base = updated.is_a?(Time) ? "#{record.class.table_name}/#{id_value}-#{updated.to_unix}" : "#{record.class.table_name}/#{id_value}"
      version ? "#{base}:v#{version}" : base
    end

    # Collection key (table/count + max `updated_at`, same second resolution
    # as record keys): adding/removing rows or touching any row changes it.
    # Empty collections key as `"collection/empty"`.
    def self.cache_key(collection : Array, version : Int? = nil) : String
      count = collection.size
      if count == 0
        base = "collection/empty"
      else
        table = "collection"
        max_stamp = 0_i64
        has_stamp = false
        collection.each do |item|
          if item.is_a?(Record::Base)
            table = item.class.table_name
            updated = item.__saci_get_attr("updated_at")
            if updated.is_a?(Time)
              ts = updated.to_unix
              max_stamp = ts if !has_stamp || ts > max_stamp
              has_stamp = true
            end
          end
        end
        base = has_stamp ? "#{table}/collection-#{count}-#{max_stamp}" : "#{table}/collection-#{count}"
      end
      version ? "#{base}:v#{version}" : base
    end

    # Normalizes anything `cache` accepts into a store key: Strings/Symbols
    # pass through, records use `cache_key(record)`, all-record Arrays use
    # the aggregate `cache_key(collection)`, and mixed Arrays join per-part
    # keys (`["v1", post]` → `"v1/posts/5-123"`). `version:` appends `:vN`.
    def self.expand_fragment_key(key, version : Int? = nil) : String
      base = case key
             when String, Symbol
               key.to_s
             when Record::Base
               cache_key(key)
             when Array
               if key.all? { |part| part.is_a?(Record::Base) }
                 cache_key(key)
               else
                 key.map { |part| part.is_a?(Record::Base) ? cache_key(part) : part.to_s }.join("/")
               end
             else
               key.to_s
             end
      version ? "#{base}:v#{version}" : base
    end
  end

  # Form builder used by `Controller#form_with` (plain string building —
  # usable anywhere, no template capture needed). With `model:` + `scope:`,
  # fields default their values from the model and names scope to
  # `scope[field]` (Rails `form_with model:` equivalent):
  #
  # ```
  # form_with("/stories", model: @story, scope: "story") do |f|
  #   f.error_messages +
  #     f.text_field("title") +
  #     f.check_box("user_is_author") +
  #     f.select("category", ["tech", "news"]) +
  #     f.submit
  # end
  # ```
  class FormBuilder
    def initialize(@url : String, @http_method : String = "post", @authenticity_token : String? = nil, @model : Saci::Record::Base? = nil, @scope : String? = nil, @multipart : Bool = false)
    end

    def build(content : String) : String
      method = @http_method
      if method.each_byte.any? { |byte| (byte >= 65_u8 && byte <= 90_u8) || byte >= 128_u8 }
        method = method.downcase
      end
      form_method = (method == "get" || method == "post") ? method : "post"
      size = 0
      write_form(Views::SizeWriter.new(pointerof(size)), content, method, form_method)
      written = 0
      String.new(size) do |pointer|
        write_form(Views::SliceWriter.new(pointer, pointerof(written)), content, method, form_method)
        {written, 0}
      end
    end

    private def write_form(w, content : String, method : String, form_method : String) : Nil
      Views.write_text(w, %(<form action="))
      Views.write_escaped(w, @url)
      Views.write_text(w, %(" method="))
      Views.write_text(w, form_method)
      Views.write_char(w, '"')
      Views.write_text(w, %( enctype="multipart/form-data")) if @multipart
      Views.write_char(w, '>')
      unless form_method == method
        Views.write_text(w, %(<input type="hidden" name="_method" value="))
        Views.write_escaped(w, method.upcase)
        Views.write_text(w, %(">))
      end
      if token = @authenticity_token
        Views.write_text(w, %(<input type="hidden" name="authenticity_token" value="))
        Views.write_escaped(w, token)
        Views.write_text(w, %(">))
      end
      Views.write_text(w, content)
      Views.write_text(w, "</form>")
      nil
    end

    def label(field : String, text : String, **attributes) : String
      for_override = Views.has_attribute?(attributes, "for") ? nil : Views::ScopedFieldId.new(@scope, field)
      Views.build_tag_with_overrides("label", attributes, { {"for", for_override} }, text)
    end

    def text_field(name : String, value : Views::FormValue = nil, **attributes) : String
      input("text", name, field_value(value, model_string(name)), **attributes)
    end

    def password_field(name : String, value : Views::FormValue = nil, **attributes) : String
      input("password", name, value.nil? ? nil : value.to_s, **attributes)
    end

    def hidden_field(name : String, value : Views::FormValue, **attributes) : String
      input("hidden", name, value.nil? ? "" : value.to_s, **attributes)
    end

    def textarea(name : String, value : Views::FormValue = nil, **attributes) : String
      content = value.nil? ? (model_string(name) || "") : value.to_s
      name_override = Views.has_attribute?(attributes, "name") ? nil : Views::ScopedFieldName.new(@scope, name)
      id_override = Views.has_attribute?(attributes, "id") ? nil : Views::ScopedFieldId.new(@scope, name)
      Views.build_tag_with_overrides("textarea", attributes, {
        {"name", name_override},
        {"id", id_override},
        {"class", error_class_override(attributes, name)},
      }, content)
    end

    # Rails-style checkbox (hidden `0` + `1` box, checked from the model
    # when `checked` is nil).
    def check_box(name : String, checked : Bool? = nil, **attributes) : String
      is_checked = checked.nil? ? model_truthy?(name) : checked
      id_override = Views.has_attribute?(attributes, "id") ? nil : Views::ScopedFieldId.new(@scope, name)
      value_override = Views.attribute_value(attributes, "value") ? nil : "1"
      checked_override = is_checked ? true : nil
      overrides = {
        {"type", "checkbox"},
        {"name", Views::ScopedFieldName.new(@scope, name)},
        {"id", id_override},
        {"value", value_override},
        {"checked", checked_override},
        {"class", error_class_override(attributes, name)},
      }
      size = 0
      write_check_box(Views::SizeWriter.new(pointerof(size)), name, attributes, overrides)
      written = 0
      String.new(size) do |pointer|
        write_check_box(Views::SliceWriter.new(pointer, pointerof(written)), name, attributes, overrides)
        {written, 0}
      end
    end

    private def write_check_box(w, name : String, attributes, overrides : Tuple) : Nil
      Views.write_text(w, %(<input type="hidden" name="))
      Views.write_scoped_field_name(w, @scope, name)
      Views.write_text(w, %(" value="0">))
      Views.write_tag_with_overrides(w, "input", attributes, overrides, nil, escape_content: true)
      nil
    end

    # `options` as bare values (`["tech", "news"]`), label/value pairs
    # (`[{"Tech", "tech"}]`) or a prebuilt options string. Selection
    # defaults to the model value.
    def select(name : String, options : Array(String) | Array(Tuple(String, String)), selected : String? = nil) : String
      current = selected || model_string(name)
      error = error_class(name)
      size = 0
      write_select(Views::SizeWriter.new(pointerof(size)), options, current, name, error)
      written = 0
      String.new(size) do |pointer|
        write_select(Views::SliceWriter.new(pointer, pointerof(written)), options, current, name, error)
        {written, 0}
      end
    end

    private def write_select(w, options, current : String?, name : String, error : String) : Nil
      Views.write_text(w, %(<select name="))
      Views.write_scoped_field_name(w, @scope, name)
      Views.write_text(w, %(" id="))
      Views.write_scoped_field_id(w, @scope, name)
      Views.write_char(w, '"')
      Views.write_text(w, error)
      Views.write_char(w, '>')
      options.each do |opt|
        label, value = opt.is_a?(Tuple) ? {opt[0], opt[1]} : {opt, opt}
        Views.write_text(w, %(<option value="))
        Views.write_escaped(w, value)
        Views.write_char(w, '"')
        Views.write_text(w, " selected") if current == value
        Views.write_char(w, '>')
        Views.write_escaped(w, label)
        Views.write_text(w, "</option>")
      end
      Views.write_text(w, "</select>")
      nil
    end

    def date_field(name : String, value : Views::FormValue = nil, **attributes) : String
      input("date", name, field_value(value, model_date(name)), **attributes)
    end

    def file_field(name : String, **attributes) : String
      input("file", name, nil, **attributes)
    end

    def submit(label : String = "Save", **attributes) : String
      Views.build_tag_with_overrides("input", attributes, {
        {"type", "submit"},
        {"value", label},
      })
    end

    # Renders `record.errors` as an error list (`""` when clean). Needs a
    # `model:` builder (plain builders render `""`).
    def error_messages : String
      model = @model
      return "" unless model
      messages = model.errors.full_messages
      return "" if messages.empty?
      String.build do |io|
        io << %(<div class="errors"><ul>)
        messages.each do |msg|
          io << "<li>"
          HTML.escape(msg, io)
          io << "</li>"
        end
        io << "</ul></div>"
      end
    end

    private def input(type : String, name : String, value : String?, **attributes) : String
      id_override = Views.has_attribute?(attributes, "id") ? nil : Views::ScopedFieldId.new(@scope, name)
      value_override = value && !Views.has_attribute?(attributes, "value") ? value : nil
      Views.build_tag_with_overrides("input", attributes, {
        {"type", type},
        {"name", Views::ScopedFieldName.new(@scope, name)},
        {"id", id_override},
        {"value", value_override},
        {"class", error_class_override(attributes, name)},
      })
    end

    private def error_class_override(attributes, name : String) : String?
      model = @model
      return nil unless model
      return nil if model.errors[name].empty?
      existing = Views.attribute_value(attributes, "class")
      existing ? "#{existing} field-with-errors" : "field-with-errors"
    end

    private def field_name(name : String) : String
      if scope = @scope
        size = scope.bytesize + name.bytesize + 2
        String.new(size) do |buffer|
          buffer.copy_from(scope.to_unsafe, scope.bytesize)
          buffer[scope.bytesize] = 91_u8
          (buffer + scope.bytesize + 1).copy_from(name.to_unsafe, name.bytesize)
          buffer[size - 1] = 93_u8
          {size, 0}
        end
      else
        name
      end
    end

    private def field_id(name : String) : String
      if scope = @scope
        size = scope.bytesize + name.bytesize + 1
        raw = String.new(size) do |buffer|
          buffer.copy_from(scope.to_unsafe, scope.bytesize)
          buffer[scope.bytesize] = 95_u8
          (buffer + scope.bytesize + 1).copy_from(name.to_unsafe, name.bytesize)
          {size, 0}
        end
        Views.tag_id(raw)
      else
        Views.tag_id(name)
      end
    end

    # Appends ` class="field-with-errors"` when the model has errors on the
    # field (leading space included, so it slots into a tag).
    private def error_class(name : String) : String
      model = @model
      return "" unless model
      model.errors[name].any? ? %( class="field-with-errors") : ""
    end

    private def model_raw(name : String) : Saci::Record::Value
      @model.try(&.__saci_get_attr(name))
    end

    private def model_string(name : String) : String?
      case v = model_raw(name)
      when Nil   then nil
      when Time  then v.to_s
      when Bytes then String.new(v)
      else            v.to_s
      end
    end

    private def model_date(name : String) : String?
      case v = model_raw(name)
      when Time then v.to_utc.to_s("%Y-%m-%d")
      when Nil  then nil
      else           nil
      end
    end

    private def model_truthy?(name : String) : Bool
      case v = model_raw(name)
      when Nil          then false
      when Bool         then v
      when Int32, Int64 then v != 0
      when Float32      then v != 0
      when Float64      then v != 0
      when String       then v == "1" || v.downcase == "true"
      else                   true
      end
    end
  end

  class Controller
    # Compiled templates, keyed by "path|io": `ecr/process` forks a child
    # process, and the render macros expand once per call site and per
    # controller that types them, so without this the same template is
    # processed dozens of times per build. The macro interpreter mutates
    # this literal in place, so it caches across expansions.
    # :nodoc:
    ECR_CACHE = {} of Nil => Nil

    # `ECR.embed` that runs `ecr_process` once per template and build; the
    # expansion is the same code (locals and blocks work as before).
    # `ecr_process` is `ecr/process` plus one fix: whitespace between
    # `<% case %>` and the first `<% when %>` is not emitted as output.
    # :nodoc:
    macro __saci_embed(path, io_name)
      {% key = path + "|" + io_name %}
      {% unless ::Saci::Controller::ECR_CACHE[key] %}
        {% ::Saci::Controller::ECR_CACHE[key] = run("./ecr_process", path, io_name) %}
      {% end %}
      {{ ::Saci::Controller::ECR_CACHE[key] }}
    end

    # Declares view-facing instance variables with a typed default, so
    # Crystal does not make them nilable just because an action assigns
    # them:
    #
    # ```
    # class PostsController < ApplicationController
    #   assigns posts: [] of Post, post: Post.new
    #
    #   def index
    #     @posts = Post.all.to_a
    #     render_template :index
    #   end
    # end
    # ```
    #
    # A nilable slot may omit the value: `assigns current_user : User?`
    # declares `@current_user : User? = nil`. The `name = value` and
    # `name : Type = value` forms also work. Assignments from an action
    # (`assigns post: Post.find(...)`) only set a slot declared here; they
    # do not establish its type, because Crystal guesses types outside
    # method bodies.
    macro assigns(*declarations, **values)
      {% for declaration in declarations %}
        {% if declaration.is_a?(Assign) %}
          @{{declaration.target.id}} = {{declaration.value}}
        {% elsif declaration.is_a?(TypeDeclaration) %}
          {% if declaration.value.nil? %}
            {% if declaration.type.stringify.includes?("Nil") %}
              @{{declaration.var.id}} : {{declaration.type}} = nil
            {% else %}
              {% raise "assigns: `#{declaration.var} : #{declaration.type}` needs a default (use a nilable type or `= value`)" %}
            {% end %}
          {% else %}
            @{{declaration.var.id}} : {{declaration.type}} = {{declaration.value}}
          {% end %}
        {% else %}
          {% raise "assigns expects `name = value` or `name : Type = value`, got #{declaration}" %}
        {% end %}
      {% end %}
      {% for name, value in values %}
        @{{name.id}} = {{value}}
      {% end %}
    end

    # Template content for layouts (`<%= content %>`).
    def content : String
      @__content ||= ""
    end

    # Renders `views/<path>.ecr` (Symbol = relative to this controller's
    # view dir, e.g. `render_template(:show)` in PostsController renders
    # `views/posts/show.ecr`; a name with a slash, `:"admin/posts/index"`
    # or `"admin/posts/index"`, is a path from `views/`) inside
    # `views/layouts/<layout>.ecr`
    # (`layout: false` skips the layout). `status:` sets the response code
    # (e.g. `render_template :new, status: 422`). Templates see controller
    # instance variables (`@post`) and helpers — escape output with `h()`.
    # Views resolve from `src/views`, relative to the compile-time working
    # directory (shard resolution already requires building from the
    # project root, so this holds for apps and specs alike).
    macro render_template(name, layout = "application", status = 200)
      {% views_root = "src/views" %}
      {% ctrl_path = @type.name.stringify.split("::").map { |p| p.gsub(/Controller$/, "").underscore }.join("/") %}
      {% if name.is_a?(SymbolLiteral) && !name.id.stringify.includes?("/") %}
        {% template = ctrl_path + "/" + name.id.stringify %}
      {% else %}
        {% template = name.id.stringify %}
      {% end %}
      {% if layout.is_a?(StringLiteral) %}
        @__content = __saci_buffered do |__saci_view_io|
          __saci_embed({{views_root + "/" + template + ".ecr"}}, "__saci_view_io")
        end
        __saci_layout_html = __saci_buffered do |__saci_layout_io|
          __saci_embed({{views_root + "/layouts/" + layout.id.stringify + ".ecr"}}, "__saci_layout_io")
        end
        render html: __saci_layout_html, status: {{status}}
      {% else %}
        __saci_view_html = __saci_buffered do |__saci_view_io|
          __saci_embed({{views_root + "/" + template + ".ecr"}}, "__saci_view_io")
        end
        render html: __saci_view_html, status: {{status}}
      {% end %}
    end

    # Renders a partial (`views/<path>.ecr`) to a String, for `<%= %>`.
    # Locals become template variables:
    #   render_partial("comments/comment", comment: comment)
    # With `collection:`, the partial renders once per item (joined); the
    # item variable defaults to the partial's singular basename (`as:`
    # overrides it):
    #   render_partial("comments/comment", collection: comments)
    #   render_partial("shared/row", collection: rows, as: "row")
    # Buffers are block-scoped (`__saci_buffered`) so a partial that renders
    # another partial can never rebind/clobber the caller's buffer.
    macro render_partial(path, **locals)
      {% views_root = "src/views" %}
      {% if locals.keys.map(&.id.stringify).includes?("collection") %}
        {% parts = path.id.stringify.split("/") %}
        {% base = parts.last %}
        {% singular = base.ends_with?("s") ? base[0...base.size - 1] : base %}
        {% as_name = locals["as".id] %}
        {% local_name = as_name ? as_name.stringify.gsub(/^:/, "").gsub(/^"/, "").gsub(/"$/, "") : singular %}
        __saci_buffered do |__saci_collection_io|
          ({{locals["collection".id]}}).each do |__saci_item|
            {{local_name.id}} = __saci_item
            __saci_embed({{views_root + "/" + path.id.stringify + ".ecr"}}, "__saci_collection_io")
          end
        end
      {% else %}
        {% for k, v in locals %}
          {% unless k.id.stringify == v.stringify %}
            {{k.id}} = {{v}}
          {% end %}
        {% end %}
        __saci_buffered do |__saci_partial_io|
          __saci_embed({{views_root + "/" + path.id.stringify + ".ecr"}}, "__saci_partial_io")
        end
      {% end %}
    end

    # Builds an HTML form (POST + `_method` override + CSRF token included).
    # With `model:` + `scope:`, fields bind to the model and scope their
    # names (`story[title]`); `multipart: true` sets the upload encoding.
    # All values are escaped.
    #
    # In ECR, write the fields inside the block and the form goes straight
    # into the template (ECR has no `<%= helper do %>`):
    #
    # ```text
    # <% form_with("/login") do |f| %>
    #   <%= f.email_field("email") %>
    #   <%= f.submit("Sign in") %>
    # <% end %>
    # ```
    #
    # A block that returns the fields as a String gets the form back
    # instead: `<%= form_with("/q", method: :get) { |f| f.text_field("q") } %>`.
    def form_with(url : String, method : String | Symbol = "post", authenticity_token : String? = nil, model : Saci::Record::Base? = nil, scope : String? = nil, multipart : Bool = false, & : FormBuilder -> _) : String
      verb = method.to_s.downcase
      token = authenticity_token.nil? && verb != "get" ? form_authenticity_token : authenticity_token
      builder = FormBuilder.new(url, verb, token, model, scope, multipart)
      result = nil
      buffer = @__saci_output_buffers.try(&.last?)
      captured = buffer ? buffer.capture { result = yield builder } : (result = yield builder; "")
      value = result
      return builder.build(value) if value.is_a?(String) && captured.empty?
      # ECR block: its markup went to the template buffer, so the form does too.
      html = builder.build(captured)
      if buffer
        buffer << html
        ""
      else
        html
      end
    end

    # Standalone link, or a self-contained mini-form for non-GET methods
    # (includes the CSRF token — no JavaScript needed).
    def link_to(text : String, url : String, method : Symbol? = nil, **attributes) : String
      if verb = method
        token = form_authenticity_token
        String.build do |io|
          io << %(<form action=")
          HTML.escape(url, io)
          io << %(" method="post" class="saci-inline-form">)
          io << %(<input type="hidden" name="_method" value=")
          HTML.escape(verb.to_s.upcase, io)
          io << %(">)
          io << %(<input type="hidden" name="authenticity_token" value=")
          HTML.escape(token, io)
          io << %(">)
          io << %(<button type="submit">)
          HTML.escape(text, io)
          io << %(</button></form>)
        end
      else
        Views.link_to(text, url, **attributes)
      end
    end

    def link_to(url : String, **attributes, &block : -> String) : String
      Views.link_to(url, **attributes, &block)
    end

    # XSS-safe minimal markdown (see `Saci::Views.markdown`).
    def markdown(text : String) : String
      Views.markdown(text)
    end

    # Page-number navigation HTML (see `Saci::Views.page_numbers`).
    def page_numbers(current : Int32, total : Int32, base : String, window : Int32 = 2) : String
      Views.page_numbers(current, total, base, window)
    end

    # RSS 2.0 feed string — render it with `render xml:`.
    def rss_feed(*, title : String, link : String, description : String, items : Array(Views::RSSItem)) : String
      Views.rss_feed(title: title, link: link, description: description, items: items)
    end

    # Fragment-caches a template section (see `Saci::Views.cache`): hit
    # returns the stored HTML, miss renders the block and stores it
    # (`expires_in:` TTLs, fail-open when the store is down). Composes with
    # `render_partial` (locals and collections alike):
    #   <%= cache(cache_key(@post)) { render_partial("posts/post", post: @post) } %>
    def cache(key, expires_in : Time::Span? = nil, version : Int? = nil, &block : -> String) : String
      Views.cache(key, expires_in, version, &block)
    end

    # Key helpers for `cache` (see `Saci::Views.cache_key`): plain
    # Strings/Symbols, records (`table/id-updated_at`) and collections
    # (count + max `updated_at`), each with optional `version:` (`:vN`).
    def cache_key(key : String, version : Int? = nil) : String
      Views.cache_key(key, version: version)
    end

    def cache_key(key : Symbol, version : Int? = nil) : String
      Views.cache_key(key, version: version)
    end

    def cache_key(record : Saci::Record::Base, version : Int? = nil) : String
      Views.cache_key(record, version: version)
    end

    def cache_key(collection : Array, version : Int? = nil) : String
      Views.cache_key(collection, version: version)
    end

    # Streams a file as a download (or inline). The content type defaults
    # to the one registered for the file's extension (`Saci::MimeTypes`).
    # Sets a strong `ETag` and `Last-Modified` unless the action already did,
    # and answers single byte ranges (`Range` / `If-Range`) with `206` or
    # `416` (see `Saci::HTTPRange`). Pass `filename: false` to send a bare
    # disposition (for example `Content-Disposition: inline`), or
    # `disposition: nil` to omit the header entirely.
    def send_file(path : String, filename : String | Bool | Nil = nil, content_type : String? = nil, disposition : String? = "attachment") : Nil
      inferred_name = File.basename(path)
      explicit_name = filename.is_a?(String) ? filename : nil
      info = File.info(path)
      response.headers["Content-Type"] = content_type || MimeTypes.from_filename(explicit_name || inferred_name)
      if disposition
        if filename == false
          response.headers["Content-Disposition"] = disposition
        else
          response.headers["Content-Disposition"] = "#{disposition}; filename=\"#{explicit_name || inferred_name}\""
        end
      end
      response.headers["ETag"] ||= HTTPRange.file_etag(info)
      response.headers["Last-Modified"] ||= HTTP.format_time(info.modification_time)
      etag = response.headers["ETag"]
      last_modified = HTTP.parse_time(response.headers["Last-Modified"])
      HTTPRange.send_file(request, response, path, info.size, etag, last_modified)
      @performed = true
    end

    # Sends in-memory bytes as a download (or inline). Pass `filename: false`
    # to omit the filename from `Content-Disposition`, or `disposition: nil`
    # to omit the header entirely.
    def send_data(data : Bytes | String, filename : String | Bool | Nil = nil, content_type : String = "application/octet-stream", disposition : String? = "attachment") : Nil
      bytes = data.is_a?(String) ? data.to_slice : data
      response.headers["Content-Type"] = content_type
      if disposition
        if name = filename.is_a?(String) ? filename : nil
          response.headers["Content-Disposition"] = "#{disposition}; filename=\"#{name}\""
        else
          response.headers["Content-Disposition"] = disposition
        end
      end
      response.content_length = bytes.size
      response.write(bytes)
      @performed = true
    end

    # ```
    # def show
    #   @post = Post.find(params["id"])
    #   return unless stale?(@post)
    #   render json: @post
    # end
    # ```
    #
    # Sets validators, replies 304 when the client copy is fresh, and returns
    # false in that case (so the `return unless` idiom skips rendering).
    # The ETag is weak by default; pass `strong: true` for a SHA-256
    # `"<hash>"`. `If-None-Match` is compared weakly for GET/HEAD either way.
    def stale?(etag : String? = nil, last_modified : Time? = nil, strong : Bool = false) : Bool
      validator = etag.try { |tag| strong ? strong_etag(tag) : weak_etag(tag) }
      response.headers["ETag"] = validator if validator
      if time = last_modified
        response.headers["Last-Modified"] = time.to_utc.to_s("%a, %d %b %Y %H:%M:%S GMT")
      end
      if cache_fresh?(validator, last_modified)
        head :not_modified
        false
      else
        true
      end
    end

    # Record overload: etag from table/id/updated_at, last-modified from
    # `updated_at` when the column exists.
    def stale?(record : Saci::Record::Base, strong : Bool = false) : Bool
      pk = record.class.primary_key_name
      id_value = record.__saci_get_attr(pk)
      updated = record.__saci_get_attr("updated_at")
      tag = updated.is_a?(Time) ? "#{record.class.table_name}/#{id_value}-#{updated.to_unix}" : "#{record.class.table_name}/#{id_value}"
      stale?(etag: tag, last_modified: updated.is_a?(Time) ? updated : nil, strong: strong)
    end

    # Same as `stale?` without the boolean (use, then render unconditionally).
    def fresh_when(etag : String? = nil, last_modified : Time? = nil, strong : Bool = false) : Nil
      stale?(etag: etag, last_modified: last_modified, strong: strong)
    end

    def fresh_when(record : Saci::Record::Base, strong : Bool = false) : Nil
      stale?(record, strong: strong)
    end

    # `Cache-Control: max-age=N, public|private`.
    def expires_in(duration : Time::Span, public : Bool = false) : Nil
      scope = public ? "public" : "private"
      response.headers["Cache-Control"] = "max-age=#{duration.total_seconds.to_i}, #{scope}"
    end

    # Formats `fragment` as a weak ETag (`W/"<hash>"`); an ETag passed in
    # already is returned unchanged.
    def weak_etag(fragment : String) : String
      return fragment if fragment.starts_with?("W/") || (fragment.starts_with?("\"") && fragment.ends_with?("\""))
      "W/\"#{Saci.etag_digest(fragment)}\""
    end

    # Formats `fragment` as a strong ETag (`"<hash>"`), dropping `W/` from
    # an ETag passed in already. The hash is SHA-256 based.
    def strong_etag(fragment : String) : String
      fragment = fragment[2..] if fragment.starts_with?("W/")
      return fragment if fragment.starts_with?("\"") && fragment.ends_with?("\"")
      "\"#{Saci.strong_etag_digest(fragment)}\""
    end

    private def cache_fresh?(etag : String?, last_modified : Time?) : Bool
      if inm = request.headers["If-None-Match"]?
        return true if inm.strip == "*"
        if tag = etag
          ours = normalize_etag(tag)
          return true if inm.split(",").any? { |candidate| normalize_etag(candidate) == ours }
        end
      end
      if ims = request.headers["If-Modified-Since"]?
        if time = last_modified
          begin
            since = Time.parse(ims.strip, "%a, %d %b %Y %H:%M:%S GMT", Time::Location::UTC)
            return true if time.to_unix <= since.to_unix
          rescue Time::Format::Error
          end
        end
      end
      false
    end

    private def normalize_etag(value : String) : String
      cleaned = value.strip
      cleaned = cleaned[2..] if cleaned.starts_with?("W/")
      if cleaned.size >= 2 && cleaned.starts_with?("\"") && cleaned.ends_with?("\"")
        cleaned = cleaned[1...-1]
      end
      cleaned
    end
  end
end
