require "html"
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
  # require "saci/n_plus_one"
  #
  # Saci::NPlusOne.enable!(raise_errors: Saci.env.test?)
  # app.middleware.use(Saci::NPlusOne::Middleware.new) # HTML footer
  # ```
  #
  # Once enabled, every request, job, Cable channel action and task is
  # tracked (see `Saci.around_unit_of_work`). `track` tracks any block.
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
        model = owner.class.name
        return if NPlusOne.allowed?(kind, model, assoc)
        fresh = @mutex.synchronize { @reported.add?({kind, model, assoc}) }
        return unless fresh
        reader = "in '#{assoc}'"
        site = BacktraceCleaner.clean(caller).skip_while(&.ends_with?(reader)).first(NPlusOne.call_site_depth)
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
    @@allowed = Set(Tuple(Kind, String, String)).new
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

    # Silences one known case, e.g. `allow(:n_plus_one, "Post", "author")`.
    def self.allow(kind : Kind, model : String, association : String) : Nil
      @@mutex.synchronize { @@allowed << {kind, model, association} }
    end

    def self.allowed?(kind : Kind, model : String, association : String) : Bool
      @@mutex.synchronize { @@allowed.includes?({kind, model, association}) }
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

    # Tracks each request and, with `footer: true` (the default), appends
    # the warnings to HTML responses. The footer is one `<style>` (with the
    # response's CSP nonce when it has one) and plain markup: no script.
    class Middleware
      include HTTP::Handler

      def initialize(@footer : Bool = true)
      end

      def call(context : HTTP::Server::Context) : Nil
        return call_next(context) unless NPlusOne.enabled?
        response = context.response
        unit = "request #{context.request.method} #{context.request.path}"
        unless @footer
          NPlusOne.track(unit) { call_next(context) }
          return
        end
        original = response.output
        buffer = HtmlBuffer.new(response, original)
        response.output = buffer
        warnings = [] of Warning
        begin
          warnings = NPlusOne.track(unit) { call_next(context) }
        ensure
          response.output = original
          if body = buffer.buffered
            html = warnings.empty? ? String.new(body) : NPlusOne.inject_footer(String.new(body), warnings, response.saci_csp_nonce)
            response.headers["Content-Length"] = html.bytesize.to_s if response.headers.has_key?("Content-Length")
            original << html
          end
        end
      end
    end

    # :nodoc:
    class HtmlBuffer < IO
      @buffer : IO::Memory? = nil
      @decided = false

      def initialize(@response : HTTP::Server::Response, @inner : IO)
      end

      def buffered : Bytes?
        @buffer.try(&.to_slice)
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("response body is write-only")
      end

      def write(slice : Bytes) : Nil
        return if slice.empty?
        unless @decided
          @decided = true
          type = @response.headers["Content-Type"]?.try(&.downcase) || ""
          @buffer = IO::Memory.new if type.starts_with?("text/html")
        end
        if buffer = @buffer
          buffer.write(slice)
        else
          @inner.write(slice)
        end
      end

      def flush : Nil
        @inner.flush if @decided && @buffer.nil?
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
