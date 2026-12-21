require "log"
require "json"
require "./notifications"

# Structured logging extensions loaded from `saci/logging.cr` (Router is
# already defined there). Provides request tags, JSON output, a broadcast
# logger, the default text/JSON backend, query logging and the slow-query
# hook.
module Saci
  # `:json` when `SACI_LOG_FORMAT=json`, otherwise `:text`.
  def self.log_format : Symbol
    ENV["SACI_LOG_FORMAT"]?.try(&.downcase) == "json" ? :json : :text
  end

  def self.log_json? : Bool
    log_format == :json
  end

  # Request tags applied to every log line emitted while a request runs.
  # Supported symbols: :request_id, :remote_ip, :method, :path, :route.
  @@log_tags : Array(String | Symbol) = [:request_id, :remote_ip, :method, :path] of String | Symbol
  @@log_tags_mutex = Mutex.new

  def self.log_tags : Array(String | Symbol)
    @@log_tags_mutex.synchronize { @@log_tags.dup }
  end

  def self.log_tags=(tags : Array(String | Symbol)) : Nil
    @@log_tags_mutex.synchronize { @@log_tags = tags.dup }
  end

  def self.request_tags(context : HTTP::Server::Context, request_id : String? = nil, path : String? = nil) : Array(String)
    tags = @@log_tags_mutex.synchronize { @@log_tags }
    result = Array(String).new(initial_capacity: tags.size)
    tags.each do |tag|
      if value = resolve_log_tag(tag, context, request_id, path)
        result << value
      end
    end
    result
  end

  private def self.resolve_log_tag(tag : String | Symbol, context : HTTP::Server::Context,
                                   request_id : String?, path : String?) : String?
    case tag
    when Symbol
      case tag
      when :request_id
        request_id || context.request.headers["X-Request-Id"]?
      when :remote_ip
        case address = context.request.remote_address
        when Socket::IPAddress then address.address
        when Nil               then ""
        else                        address.to_s
        end
      when :method
        context.request.method
      when :path, :route
        path || context.request.path
      else
        nil
      end
    else
      tag
    end
  end

  TAG_STACK_POOL_LIMIT = 64
  @@tag_stack_pool = [] of Array(String)

  private def self.take_tag_stack : Array(String)
    @@tag_mutex.synchronize { @@tag_stack_pool.pop? } || Array(String).new
  end

  private def self.return_tag_stack(stack : Array(String)) : Nil
    return unless stack.empty?
    @@tag_mutex.synchronize do
      @@tag_stack_pool << stack if @@tag_stack_pool.size < TAG_STACK_POOL_LIMIT
    end
  end

  def self.with_request_tags(context : HTTP::Server::Context, request_id : String, path : String, & : -> T) : T forall T
    log_tags = @@log_tags_mutex.synchronize { @@log_tags }
    return yield if log_tags.empty?

    tags = take_tag_stack
    begin
      log_tags.each do |tag|
        if value = resolve_log_tag(tag, context, request_id, path)
          tags << value
        end
      end
      if tags.empty?
        return_tag_stack(tags)
        return yield
      end
    rescue ex
      tags.clear
      return_tag_stack(tags)
      raise ex
    end

    key = Fiber.current.object_id
    added = tags.size
    adopted = false
    stack = @@tag_mutex.synchronize do
      if existing = @@tag_stacks[key]?
        existing.concat(tags)
        existing
      else
        adopted = true
        @@tag_stacks[key] = tags
        tags
      end
    end
    unless adopted
      tags.clear
      return_tag_stack(tags)
    end

    begin
      yield
    ensure
      @@tag_mutex.synchronize do
        current = @@tag_stacks[key]?
        if current
          added.times { current.pop? }
          if current.empty?
            @@tag_stacks.delete(key)
            @@tag_stack_pool << current if @@tag_stack_pool.size < TAG_STACK_POOL_LIMIT
          end
        end
      end
    end
  end

  # JSON formatter for `Log::IOBackend`:
  # `Log::IOBackend.new(STDOUT, formatter: Saci::JsonLogFormatter.new)`.
  class JsonLogFormatter
    include ::Log::Formatter

    def initialize
    end

    def format(entry : ::Log::Entry, io : IO) : Nil
      JSON.build(io) do |json|
        json.object do
          json.field "time", entry.timestamp.to_rfc3339(fraction_digits: 6)
          json.field "level", entry.severity.label
          json.field "source", entry.source
          json.field "message", entry.message
          entry.data.each do |key, value|
            case raw = value.raw
            when Int, Float, Bool then json.field key.to_s, raw
            else                       json.field key.to_s, value.to_s
            end
          end
          if exception = entry.exception
            json.field "exception", "#{exception.class}: #{exception.message}"
          end
        end
      end
    end
  end

  def self.json_log_backend(io : IO = STDOUT) : ::Log::IOBackend
    ::Log::IOBackend.new(io, formatter: JsonLogFormatter.new)
  end

  # Timestamp format of text log lines: `2026/11/14 03:15:02.494236`.
  LOG_TIME_FORMAT = "%Y/%m/%d %H:%M:%S.%6N"

  # Whether log lines written to `io` get ANSI colors: only on a terminal,
  # never with `NO_COLOR`. `SACI_LOG_COLOR=1`/`0` forces it on or off.
  def self.log_color?(io : IO = STDOUT) : Bool
    case ENV["SACI_LOG_COLOR"]?.try(&.downcase)
    when "1", "true", "always" then return true
    when "0", "false", "never" then return false
    end
    return false if ENV["NO_COLOR"]?.presence
    io.tty?
  end

  # Text formatter for terminal logs:
  # `2026/11/14 03:15:02.494236 INFO  saci: Completed 200 in 1.2ms | ...`.
  # Query entries (source `saci.sql`) render Rails-style, with the
  # statement colored by kind.
  class TextLogFormatter
    include ::Log::Formatter

    RESET  = "\e[0m"
    BOLD   = "\e[1m"
    DIM    = "\e[2m"
    RED    = "\e[31m"
    GREEN  = "\e[32m"
    YELLOW = "\e[33m"
    BLUE   = "\e[34m"
    PURPLE = "\e[35m"
    CYAN   = "\e[36m"

    def initialize(@color : Bool = false)
    end

    def format(entry : ::Log::Entry, io : IO) : Nil
      paint(io, entry.timestamp.to_local.to_s(LOG_TIME_FORMAT), DIM)
      io << ' '
      paint(io, entry.severity.label.ljust(5), severity_color(entry.severity))
      io << ' '
      if entry.source == SQL_LOG_SOURCE
        format_query(entry, io)
      else
        unless entry.source.empty?
          paint(io, entry.source, DIM)
          io << ": "
        end
        io << entry.message
      end
      if exception = entry.exception
        io << '\n'
        paint(io, exception.inspect_with_backtrace, RED)
      end
    end

    private def format_query(entry : ::Log::Entry, io : IO) : Nil
      label = String.build do |str|
        str << "SQL"
        if duration = entry.data[:duration_ms]?.try(&.raw)
          str << " (" << duration << "ms)"
        end
      end
      if @color
        paint(io, label, "#{BOLD}#{CYAN}")
        io << "  "
        paint(io, entry.message, "#{BOLD}#{sql_color(entry.message)}")
      else
        io << label << "  " << entry.message
      end
    end

    private def paint(io : IO, text : String, code : String) : Nil
      if @color
        io << code << text << RESET
      else
        io << text
      end
    end

    private def severity_color(severity : ::Log::Severity) : String
      case severity
      when .trace?, .debug? then CYAN
      when .info?, .notice? then GREEN
      when .warn?           then YELLOW
      else                       "#{BOLD}#{RED}"
      end
    end

    # Rails' palette: reads blue, inserts green, updates yellow, deletes
    # and rollbacks red, transactions cyan, everything else purple.
    private def sql_color(sql : String) : String
      bytes = sql.to_slice
      size = bytes.size
      i = 0
      loop do
        while i < size && sql_space_byte?(bytes[i])
          i += 1
        end
        if i + 1 < size && bytes[i] == 47_u8 && bytes[i + 1] == 42_u8 # "/*"
          j = i + 2
          closed = false
          while j + 1 < size
            if bytes[j] == 42_u8 && bytes[j + 1] == 47_u8 # "*/"
              i = j + 2
              closed = true
              break
            end
            j += 1
          end
          break unless closed
          next
        end
        break
      end
      start = i
      while i < size && !sql_space_byte?(bytes[i])
        i += 1
      end
      verb = i > start ? String.new(bytes[start, i - start]).upcase : ""
      case verb
      when "SELECT", "WITH"                          then BLUE
      when "INSERT"                                  then GREEN
      when "UPDATE"                                  then YELLOW
      when "DELETE", "ROLLBACK"                      then RED
      when "BEGIN", "COMMIT", "SAVEPOINT", "RELEASE" then CYAN
      else                                                PURPLE
      end
    end

    private def sql_space_byte?(byte : UInt8) : Bool
      byte == 32_u8 || byte == 9_u8 || byte == 10_u8 || byte == 13_u8 || byte == 12_u8 || byte == 11_u8
    end
  end

  def self.text_log_backend(io : IO = STDOUT, color : Bool = log_color?(io)) : ::Log::IOBackend
    ::Log::IOBackend.new(io, formatter: TextLogFormatter.new(color))
  end

  # Installs the default backend for every source: text (colored on a
  # terminal) or JSON with `SACI_LOG_FORMAT=json`, at `LOG_LEVEL`
  # (*default_level* when unset). Runs when Saci is required; set
  # `SACI_LOG_SETUP=0` to keep Crystal's default, or call `Log.setup`
  # afterwards to override it.
  #
  # Under `crystal spec` it runs again before the suite through
  # `setup_spec_logging`: in the test environment that sends Saci's format
  # to `log/test.log`, elsewhere to STDOUT. The spec runner calls
  # `Log.setup_from_env` just before the examples, which would otherwise
  # swap in Crystal's formatter halfway through the output. Specs stay
  # quiet unless `LOG_LEVEL` is set, as with plain `crystal spec`.
  def self.setup_logging(io : IO = STDOUT, default_level : ::Log::Severity = :info) : Nil
    backend = log_json? ? json_log_backend(io) : text_log_backend(io)
    ::Log.setup_from_env(backend: backend, default_level: default_level)
  end

  # Backend for a spec run. In the test environment Saci appends its text
  # (or JSON) format to `log/test.log`, so the suite's dots stay clean and
  # the output is still there to read afterwards. Other environments keep
  # STDOUT. `LOG_LEVEL` still wins over *default_level*.
  def self.setup_spec_logging(default_level : ::Log::Severity = :none) : Nil
    setup_logging(spec_log_io || STDOUT, default_level: default_level)
    if raw = ENV["LOG_LEVEL"]?
      if severity = ::Log::Severity.parse?(raw)
        logger.level = severity
      end
    end
  end

  @@spec_log : File? = nil

  # `log/test.log` under `Saci.root`, opened once per process. Nil outside
  # the test environment or when the directory cannot be written.
  private def self.spec_log_io : File?
    return nil unless env == "test"
    @@spec_log ||= begin
      path = File.join(root, "log", "test.log")
      Dir.mkdir_p(File.dirname(path))
      File.open(path, "a")
    end
  rescue File::Error
    nil
  end

  # Forgets the sink (specs that change `SACI_ROOT`). The descriptor stays
  # open on purpose: an async backend must never write into a closed file.
  def self.reset_spec_log! : Nil
    @@spec_log = nil
  end

  # Logger that fans out to several sinks (Rails `BroadcastLogger`). This is a
  # standalone facade (not a `::Log` subclass) so `Saci.logger` keeps working
  # through a small union type.
  class BroadcastLogger
    getter loggers : Array(::Log)
    forward_missing_to @loggers.first

    def initialize(@loggers : Array(::Log))
    end

    {% for method in %w(trace debug info notice warn error fatal) %}
      def {{method.id}}(*, exception : Exception) : Nil
        @loggers.each { |logger| logger.{{method.id}}(exception: exception) }
      end

      def {{method.id}}(*, exception : Exception? = nil, &block : -> String) : Nil
        @loggers.each { |logger| logger.{{method.id}}(exception: exception) { block.call } }
      end
    {% end %}

    def level : ::Log::Severity
      @loggers.first?.try(&.level) || ::Log::Severity::Info
    end

    def level=(value : ::Log::Severity) : ::Log::Severity
      @loggers.each(&.level = value)
      value
    end

    def loggers=(logs : Array(::Log)) : Nil
      @loggers = logs
    end
  end

  # Source of the per-query log entries (`Log.for("saci.sql")`).
  SQL_LOG_SOURCE = "saci.sql"
  SQL_LOG        = ::Log.for(SQL_LOG_SOURCE)

  # Every SQL statement is logged (info, source `saci.sql`) unless this is
  # off: `Saci.log_queries = false` or `SACI_LOG_QUERIES=0`.
  @@log_queries : Bool = !%w(0 false off no).includes?(ENV["SACI_LOG_QUERIES"]?.try(&.downcase))
  @@log_queries_mutex = Mutex.new

  def self.log_queries : Bool
    @@log_queries_mutex.synchronize { @@log_queries }
  end

  def self.log_queries=(value : Bool) : Nil
    @@log_queries_mutex.synchronize { @@log_queries = value }
  end

  def self.log_query(sql : String, duration_ms : Float64, adapter : String? = nil) : Nil
    return unless log_queries
    SQL_LOG.info &.emit(sql, duration_ms: duration_ms.round(1), adapter: adapter.to_s)
  end

  @@slow_query_threshold : Time::Span = 200.milliseconds
  @@slow_query_mutex = Mutex.new
  @@slow_query_handler : Proc(String, Time::Span, Nil)? = nil

  def self.slow_query_threshold : Time::Span
    @@slow_query_mutex.synchronize { @@slow_query_threshold }
  end

  def self.slow_query_threshold=(threshold : Time::Span) : Nil
    @@slow_query_mutex.synchronize { @@slow_query_threshold = threshold }
  end

  def self.on_slow_query(&handler : String, Time::Span ->) : Nil
    @@slow_query_mutex.synchronize { @@slow_query_handler = ->(sql : String, duration : Time::Span) { handler.call(sql, duration); nil } }
  end

  def self.reset_slow_query_handler! : Nil
    @@slow_query_mutex.synchronize { @@slow_query_handler = nil }
  end

  # Called by the SQL instrumentation; logs plus invokes the optional hook.
  def self.log_slow_query(sql : String, duration : Time::Span) : Nil
    threshold = slow_query_threshold
    return if duration < threshold
    handler = @@slow_query_mutex.synchronize { @@slow_query_handler }
    logger.warn { "Slow query #{duration.total_milliseconds.round(1)}ms: #{sql}" }
    handler.try(&.call(sql, duration))
  end
end

# Query and slow-query logging listen to `sql.saci` (published by the ORM
# instrumentation) so the ORM never has to know about logging.
Saci::Notifications.subscribe("sql.saci") do |event|
  if sql = event["sql"]?.try(&.to_s)
    Saci.log_query(sql, event.duration, event["adapter"]?.try(&.to_s))
    Saci.log_slow_query(sql, event.duration.milliseconds)
  end
end

Saci.setup_logging unless ENV["SACI_LOG_SETUP"]? == "0"

# :nodoc:
module Saci::SpecLogging
  # Expanded once every file is required, so it sees `Spec` whether the
  # app's spec_helper requires "spec" before or after "saci".
  macro finished
    {% if @top_level.has_constant?("Spec") %}
      ::Spec.before_suite do
        Saci.setup_spec_logging unless ENV["SACI_LOG_SETUP"]? == "0"
      end
    {% end %}
  end
end

module Saci
  class Router
    # Establishes automatic request tags around dispatch. The request id is
    # written to the request header *before* the original `call` runs, so the
    # router's own id and `X-Request-Id` response header stay consistent.
    def call(context : HTTP::Server::Context) : Nil
      request = context.request
      request_id = request.headers["X-Request-Id"]? || Saci.request_id
      request.headers["X-Request-Id"] = request_id
      Saci.with_request_tags(context, request_id, request.path || "/") { previous_def }
    end
  end

  class Controller
    # Redirect log line with `Saci.filter_redirect` applied to the target.
    def redirect_to(location : String, status : Int32 | Symbol = 302,
                    allow_other_host : Bool = false) : Nil
      if Saci.log_requests
        Saci.logger.info { "Redirected to #{Saci.filter_redirect_value(location)}" }
      end
      previous_def(location, status, allow_other_host)
    end
  end
end
