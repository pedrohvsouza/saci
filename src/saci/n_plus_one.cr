require "html"
require "json"
require "./backtrace_cleaner"
require "./unit_of_work"

module Saci
  # N+1 query detection for development and test, in the spirit of Ruby's
  # Bullet. It reports:
  #
  # * N+1 queries: an association loaded one record at a time on records
  #   that were loaded together (fix: `includes`);
  # * unused eager loading: an `includes` whose records nobody read (fix:
  #   remove it);
  # * per-record counts: `size`/`empty?`/`any?` running `COUNT` on records
  #   that were loaded together (fix: `counter_cache:`).
  #
  # ```
  # # Top-level require: a `require` cannot be inside a runtime `if`.
  # require "saci/n_plus_one"
  #
  # if Saci.development? || Saci.test?
  #   Saci::NPlusOne.enable!(raise_errors: Saci.test?)
  # end
  # app.middleware.use(Saci::NPlusOne::Middleware.new) # HTML footer
  # ```
  #
  # Once enabled, every request, job, Cable channel action and task is
  # tracked (see `Saci.around_unit_of_work`). `track` tracks any block.
  #
  # ```
  # Saci::NPlusOne.disable_kind(:counter_cache)
  # Saci::NPlusOne.allow(:unused_eager_loading, model: "Author")
  # Saci::NPlusOne.stacktrace_includes = ["lib/my_shard/"]
  # ```
  module NPlusOne
    Log = ::Log.for("saci.n_plus_one")

    enum Kind
      NPlusOne
      UnusedEagerLoading
      CounterCache
    end

    struct Warning
      getter kind : Kind
      getter model : String
      getter association : String
      getter call_site : Array(String)
      getter unit : String?

      def initialize(@kind, @model, @association, @call_site = [] of String, @unit = nil)
      end

      def title : String
        case kind
        in .n_plus_one?           then "N+1 query"
        in .unused_eager_loading? then "Unused eager loading"
        in .counter_cache?        then "Count per record"
        end
      end

      def advice : String
        case kind
        in .n_plus_one?
          "#{model}##{association} is loaded one record at a time. Add `includes(:#{association})` where the #{model} records are loaded."
        in .unused_eager_loading?
          "#{model} preloads :#{association} but never reads it. Remove `includes(:#{association})`."
        in .counter_cache?
          "#{model}##{association}.size runs COUNT for each #{model}. Add `counter_cache: true` to the inverse belongs_to (and its column on #{model}), or preload :#{association}."
        end
      end

      def to_s(io : IO) : Nil
        io << title << ": " << advice
        io << " (" << unit << ")" if unit
        call_site.each { |frame| io << "\n  " << frame }
      end
    end

    class Detected < Exception
      getter warnings : Array(Warning)

      def initialize(@warnings : Array(Warning))
        super("N+1 detection found #{@warnings.size} problem(s):\n" + @warnings.join("\n"))
      end
    end

    class Session
      getter warnings = [] of Warning
      getter unit : String?
      @batched = Set(String).new
      @preloads = {} of Tuple(String, String) => Set(String)
      @reads = Set(Tuple(String, String)).new
      @reported = Set(Tuple(Kind, String, String)).new
      @mutex = Mutex.new

      def initialize(@unit : String? = nil)
      end

      def records_loaded(records : Array(Record::Base)) : Nil
        return if records.size < 2
        @mutex.synchronize { records.each { |r| (key = NPlusOne.key(r)) && @batched << key } }
      end

      def lazy_load(owner : Record::Base, assoc : String) : Nil
        report(Kind::NPlusOne, owner, assoc) if batched?(owner)
      end

      def lazy_count(owner : Record::Base, assoc : String) : Nil
        report(Kind::CounterCache, owner, assoc) if batched?(owner)
      end

      def preloaded(klass : Record::Base.class, owners : Array(Record::Base), assoc : String) : Nil
        @mutex.synchronize do
          keys = @preloads[{klass.name, assoc}] ||= Set(String).new
          owners.each { |o| (key = NPlusOne.key(o)) && keys << key }
        end
      end

      def preloaded_read(owner : Record::Base, assoc : String) : Nil
        return unless key = NPlusOne.key(owner)
        @mutex.synchronize { @reads << {key, assoc} }
      end

      # Adds the unused-eager-loading warnings (only known at the end).
      def finish : Array(Warning)
        @mutex.synchronize do
          @preloads.each do |(model, assoc), keys|
            next if keys.empty?
            next unless NPlusOne.kind_enabled?(Kind::UnusedEagerLoading)
            next if keys.any? { |key| @reads.includes?({key, assoc}) }
            next unless @reported.add?({Kind::UnusedEagerLoading, model, assoc})
            next if NPlusOne.allowed?(Kind::UnusedEagerLoading, model, assoc)
            @warnings << Warning.new(Kind::UnusedEagerLoading, model, assoc, [] of String, @unit)
          end
          @warnings.dup
        end
      end

      private def batched?(owner : Record::Base) : Bool
        return false unless key = NPlusOne.key(owner)
        @mutex.synchronize { @batched.includes?(key) }
      end

      private def report(kind : Kind, owner : Record::Base, assoc : String) : Nil
        return unless NPlusOne.kind_enabled?(kind)
        model = owner.class.name
        return if NPlusOne.allowed?(kind, model, assoc)
        fresh = @mutex.synchronize { @reported.add?({kind, model, assoc}) }
        return unless fresh
        reader = "in '#{assoc}'"
        frames = BacktraceCleaner.clean(caller, NPlusOne.stacktrace_includes, NPlusOne.stacktrace_excludes)
        site = frames.skip_while(&.ends_with?(reader)).first(NPlusOne.call_site_depth)
        @mutex.synchronize { @warnings << Warning.new(kind, model, assoc, site, @unit) }
      end
    end

    class State < CurrentAttributes
      attribute session : Session?
    end

    class Listener < Record::LoadListener
      def records_loaded(klass : Record::Base.class, records : Array(Record::Base)) : Nil
        State.session?.try(&.records_loaded(records))
      end

      def lazy_load(owner : Record::Base, assoc : String) : Nil
        State.session?.try(&.lazy_load(owner, assoc))
      end

      def lazy_count(owner : Record::Base, assoc : String) : Nil
        State.session?.try(&.lazy_count(owner, assoc))
      end

      def preloaded(klass : Record::Base.class, owners : Array(Record::Base), assoc : String) : Nil
        State.session?.try(&.preloaded(klass, owners, assoc))
      end

      def preloaded_read(owner : Record::Base, assoc : String) : Nil
        State.session?.try(&.preloaded_read(owner, assoc))
      end
    end

    @@listener : Listener? = nil
    @@hook : UnitOfWork::Hook? = nil
    @@raise_errors = false
    @@log = true
    @@call_site_depth = 3
    @@allowed = [] of Tuple(Kind?, String?, String?)
    @@disabled_kinds = Set(Kind).new
    @@stacktrace_includes = [] of String | Regex
    @@stacktrace_excludes = [] of String | Regex
    @@callbacks = [] of Proc(Array(Warning), Nil)
    @@mutex = Mutex.new

    # Turns detection on for every unit of work. `raise_errors` raises
    # `Detected` at the end of a unit that found problems; `log` writes
    # each warning to the `saci.n_plus_one` log.
    def self.enable!(raise_errors : Bool = false, log : Bool = true) : Nil
      @@mutex.synchronize do
        @@raise_errors = raise_errors
        @@log = log
        unless @@listener
          listener = Listener.new
          Record.add_load_listener(listener)
          @@listener = listener
          @@hook = UnitOfWork.around(->(kind : Symbol, name : String, work : Proc(Nil)) do
            track("#{kind} #{name}") { work.call }
            nil
          end)
        end
      end
    end

    def self.disable! : Nil
      @@mutex.synchronize do
        @@listener.try { |l| Record.remove_load_listener(l) }
        @@hook.try { |h| UnitOfWork.remove(h) }
        @@listener = nil
        @@hook = nil
      end
    end

    def self.enabled? : Bool
      @@mutex.synchronize { !@@listener.nil? }
    end

    def self.raise_errors? : Bool
      @@mutex.synchronize { @@raise_errors }
    end

    def self.call_site_depth : Int32
      @@mutex.synchronize { @@call_site_depth }
    end

    def self.call_site_depth=(depth : Int32) : Nil
      @@mutex.synchronize { @@call_site_depth = depth }
    end

    # Silences known cases; a nil argument matches anything:
    # `allow(:n_plus_one, "Post", "author")`,
    # `allow(:unused_eager_loading, model: "Author")`,
    # `allow(association: "tags")`.
    def self.allow(kind : Kind? = nil, model : String? = nil, association : String? = nil) : Nil
      @@mutex.synchronize { @@allowed << {kind, model, association} }
    end

    def self.allowed?(kind : Kind, model : String, association : String) : Bool
      @@mutex.synchronize do
        @@allowed.any? do |(k, m, a)|
          (k.nil? || k == kind) && (m.nil? || m == model) && (a.nil? || a == association)
        end
      end
    end

    # Turns one kind of warning off (or back on), e.g.
    # `disable_kind(:counter_cache)`. Every kind starts enabled.
    def self.disable_kind(kind : Kind) : Nil
      @@mutex.synchronize { @@disabled_kinds << kind }
    end

    def self.enable_kind(kind : Kind) : Nil
      @@mutex.synchronize { @@disabled_kinds.delete(kind) }
    end

    def self.kind_enabled?(kind : Kind) : Bool
      @@mutex.synchronize { !@@disabled_kinds.includes?(kind) }
    end

    # Frames kept in call sites even though they are outside the
    # application, such as a shard in `lib/` (substring or Regex).
    def self.stacktrace_includes : Array(String | Regex)
      @@mutex.synchronize { @@stacktrace_includes.dup }
    end

    def self.stacktrace_includes=(patterns : Array) : Nil
      list = patterns.map(&.as(String | Regex))
      @@mutex.synchronize { @@stacktrace_includes = list }
    end

    # Application frames left out of call sites (substring or Regex).
    def self.stacktrace_excludes : Array(String | Regex)
      @@mutex.synchronize { @@stacktrace_excludes.dup }
    end

    def self.stacktrace_excludes=(patterns : Array) : Nil
      list = patterns.map(&.as(String | Regex))
      @@mutex.synchronize { @@stacktrace_excludes = list }
    end

    # Restores every setting changed after `enable!`: allowed cases,
    # disabled kinds, stack trace filters, call site depth and callbacks.
    def self.reset_settings! : Nil
      @@mutex.synchronize do
        @@allowed.clear
        @@disabled_kinds.clear
        @@stacktrace_includes = [] of String | Regex
        @@stacktrace_excludes = [] of String | Regex
        @@call_site_depth = 3
        @@callbacks.clear
      end
    end

    def self.clear_allowed! : Nil
      @@mutex.synchronize { @@allowed.clear }
    end

    # Called with the warnings of every unit of work that found any.
    def self.on_detection(&block : Array(Warning) -> Nil) : Nil
      @@mutex.synchronize { @@callbacks << block }
    end

    def self.clear_callbacks! : Nil
      @@mutex.synchronize { @@callbacks.clear }
    end

    def self.current_session : Session?
      State.session?
    end

    # Tracks the block and returns what it found. Nested calls join the
    # outer session, which reports everything once at its end (and returns
    # an empty array from the inner call). Detection must be enabled.
    def self.track(unit : String? = nil, raise_errors : Bool? = nil, & : -> _) : Array(Warning)
      if State.session?
        yield
        return [] of Warning
      end
      session = Session.new(unit)
      State.session = session
      begin
        yield
      ensure
        State.reset_session
      end
      warnings = session.finish
      emit(warnings, raise_errors) unless warnings.empty?
      warnings
    end

    private def self.emit(warnings : Array(Warning), raise_override : Bool?) : Nil
      log, raise_errors, callbacks = @@mutex.synchronize { {@@log, @@raise_errors, @@callbacks.dup} }
      warnings.each { |w| Log.warn { w.to_s } } if log
      callbacks.each(&.call(warnings))
      raise Detected.new(warnings) if raise_override.nil? ? raise_errors : raise_override
    end

    HEADER = "X-Saci-N-Plus-One"

    # Tracks each request. With `footer: true` (the default) it appends the
    # warnings to HTML responses: one `<style>` (with the response's CSP
    # nonce when it has one) and plain markup, no script. With
    # `headers: true` (the default) JSON responses and responses without a
    # body carry them in an `X-Saci-N-Plus-One` header, a JSON array of
    # one-line messages, for API clients and XHR (a cross-origin client
    # needs it in `Access-Control-Expose-Headers`).
    class Middleware
      include HTTP::Handler

      def initialize(@footer : Bool = true, @headers : Bool = true)
      end

      def call(context : HTTP::Server::Context) : Nil
        return call_next(context) unless NPlusOne.enabled?
        response = context.response
        unit = "request #{context.request.method} #{context.request.path}"
        unless @footer || @headers
          NPlusOne.track(unit) { call_next(context) }
          return
        end
        original = response.output
        buffer = ResponseBuffer.new(response, original, html: @footer, json: @headers)
        response.output = buffer
        warnings = [] of Warning
        begin
          warnings = NPlusOne.track(unit) { call_next(context) }
        ensure
          response.output = original
          finish(response, original, buffer, warnings)
        end
      end

      private def finish(response : HTTP::Server::Response, original : IO, buffer : ResponseBuffer, warnings : Array(Warning)) : Nil
        body = buffer.buffered
        unless warnings.empty?
          if body && buffer.html?
            html = NPlusOne.inject_footer(String.new(body), warnings, response.saci_csp_nonce)
            body = html.to_slice
            response.headers["Content-Length"] = body.size.to_s if response.headers.has_key?("Content-Length")
          elsif @headers && !buffer.passed_through?
            response.headers[HEADER] = NPlusOne.header_value(warnings)
          end
        end
        original.write(body) if body
      end
    end

    # One line per warning (title, advice, first call-site frame) as a
    # JSON array, for the `X-Saci-N-Plus-One` header.
    def self.header_value(warnings : Array(Warning)) : String
      warnings.map do |w|
        line = "#{w.title}: #{w.advice}"
        (frame = w.call_site.first?) ? "#{line} (#{frame})" : line
      end.to_json
    end

    # :nodoc:
    class ResponseBuffer < IO
      @buffer : IO::Memory? = nil
      @decided = false
      @html = false

      def initialize(@response : HTTP::Server::Response, @inner : IO, @want_html : Bool, @want_json : Bool)
      end

      def initialize(response : HTTP::Server::Response, inner : IO, *, html : Bool, json : Bool)
        initialize(response, inner, html, json)
      end

      def buffered : Bytes?
        @buffer.try(&.to_slice)
      end

      def html? : Bool
        @html
      end

      # True once part of the body went straight to the client.
      def passed_through? : Bool
        @decided && @buffer.nil?
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("response body is write-only")
      end

      def write(slice : Bytes) : Nil
        return if slice.empty?
        unless @decided
          @decided = true
          type = @response.headers["Content-Type"]?.try(&.downcase) || ""
          @html = type.starts_with?("text/html")
          json = type.includes?("json")
          @buffer = IO::Memory.new if (@html && @want_html) || (json && @want_json)
        end
        if buffer = @buffer
          buffer.write(slice)
        else
          @inner.write(slice)
        end
      end

      def flush : Nil
        @inner.flush if passed_through?
      end
    end

    FOOTER_STYLE = "#saci-n-plus-one{position:fixed;left:0;right:0;bottom:0;max-height:40vh;overflow:auto;" \
                   "z-index:2147483647;margin:0;padding:8px 12px;background:#fff8e1;color:#3e2723;" \
                   "border-top:2px solid #ffb300;font:13px/1.45 ui-monospace,SFMono-Regular,Menlo,monospace}" \
                   "#saci-n-plus-one pre{margin:6px 0 0;white-space:pre-wrap}"

    # The footer markup for `warnings`, inserted before `</body>` (or
    # appended when the page has none).
    def self.inject_footer(html : String, warnings : Array(Warning), nonce : String? = nil) : String
      nonce_attr = nonce ? %( nonce="#{HTML.escape(nonce)}") : ""
      footer = String.build do |io|
        io << "<style" << nonce_attr << ">" << FOOTER_STYLE << "</style>"
        io << %(<aside id="saci-n-plus-one" role="status"><strong>N+1 detection: )
        io << warnings.size << " problem" << (warnings.size == 1 ? "" : "s") << "</strong>"
        warnings.each { |w| io << "<pre>" << HTML.escape(w.to_s) << "</pre>" }
        io << "</aside>"
      end
      if index = html.rindex(/<\/body>/i)
        html.insert(index, footer)
      else
        html + footer
      end
    end

    # :nodoc:
    def self.key(record : Record::Base) : String?
      pk = record.__saci_get_attr(record.class.__saci_primary_key)
      pk.nil? ? nil : "#{record.class.name}:#{pk}"
    end
  end
end
