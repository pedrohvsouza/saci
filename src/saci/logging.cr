require "log"
require "digest/sha256"

module Saci
  # Central logger (`::Log` wrapper) plus request logging support.
  #
  # ```
  # Saci.logger.info { "booted" }
  # Saci.logger = ::Log.for("myapp") # swap in specs/apps
  #
  # Saci.tagged("worker-1") do
  #   Saci.logger.info { "[#{Saci.current_tags.join(" ")}] working" }
  # end
  # ```
  # Always a `BroadcastLogger` (even for a single sink), so `Saci.logger`
  # has one concrete type and block-dispatching stays simple.
  @@logger : BroadcastLogger = BroadcastLogger.new([::Log.for("saci")])
  @@logger_mutex = Mutex.new

  def self.logger : BroadcastLogger
    @@logger_mutex.synchronize { @@logger }
  end

  def self.logger=(log : ::Log) : Nil
    @@logger_mutex.synchronize { @@logger = BroadcastLogger.new([log]) }
  end

  # Fan out to several sinks: `Saci.logger = [Log.for("app"), Log.for("audit")]`.
  def self.logger=(logs : Array(::Log)) : Nil
    @@logger_mutex.synchronize { @@logger = BroadcastLogger.new(logs) }
  end

  def self.logger=(logger : BroadcastLogger) : Nil
    @@logger_mutex.synchronize { @@logger = logger }
  end

  # Rails-style globals delegating to existing components.
  def self.root : String
    ENV.fetch("SACI_ROOT", Dir.current)
  end

  def self.cache : Saci::Cache::Store
    Saci::Cache.store
  end

  def self.broadcast_logger(*logs : ::Log) : BroadcastLogger
    BroadcastLogger.new(logs.to_a)
  end

  # Emits the `Completed ...` request line in `Router#call`. Disable with
  # `Saci.log_requests = false` (framework specs do this to stay quiet).
  @@log_requests : Bool = true
  @@log_requests_mutex = Mutex.new

  def self.log_requests : Bool
    @@log_requests_mutex.synchronize { @@log_requests }
  end

  def self.log_requests=(value : Bool) : Nil
    @@log_requests_mutex.synchronize { @@log_requests = value }
  end

  # Parameter keys filtered from request logs. Strings are case-insensitive
  # substring matches (`passw` covers password/password_confirmation); a
  # leading `=` matches the key exactly (`"=code"`), and Regexes match as
  # given. Defaults match Rails' 12 keys.
  DEFAULT_FILTER_PARAMETERS = [
    "passw", "email", "secret", "token", "_key", "crypt",
    "salt", "certificate", "otp", "ssn", "cvv", "cvc",
  ]
  @@filter_parameters : Array(String | Regex) = DEFAULT_FILTER_PARAMETERS.map { |key| key.as(String | Regex) }
  @@filter_exact : Array(String) = [] of String
  @@filter_contains : Array(String) = DEFAULT_FILTER_PARAMETERS.map(&.downcase)
  @@filter_regex : Array(Regex) = [] of Regex
  @@unfiltered_path_parameters : Array(String) = [] of String
  @@filter_mutex = Mutex.new

  def self.filter_parameters : Array(String | Regex)
    @@filter_mutex.synchronize { @@filter_parameters.dup }
  end

  def self.filter_parameters=(keys : Array(String)) : Nil
    converted = keys.map { |key| key.as(String | Regex) }
    exact, contains, regexes = compile_filters(converted)
    @@filter_mutex.synchronize do
      @@filter_parameters = converted
      @@filter_exact = exact
      @@filter_contains = contains
      @@filter_regex = regexes
    end
  end

  def self.filter_parameters=(keys : Array(String | Regex)) : Nil
    exact, contains, regexes = compile_filters(keys)
    @@filter_mutex.synchronize do
      @@filter_parameters = keys
      @@filter_exact = exact
      @@filter_contains = contains
      @@filter_regex = regexes
    end
  end

  private def self.compile_filters(keys : Array(String | Regex)) : {Array(String), Array(String), Array(Regex)}
    exact = [] of String
    contains = [] of String
    regexes = [] of Regex
    keys.each do |filter|
      case filter
      when Regex
        regexes << filter
      else
        if filter.starts_with?("=")
          exact << filter[1..].downcase
        else
          contains << filter.downcase
        end
      end
    end
    {exact, contains, regexes}
  end

  # Route path parameter names whose value is still logged when a filter
  # matches the name (form and query parameters with that name stay
  # filtered). Empty by default; for example `["code"]` keeps `/sectors/:code`
  # debuggable while exact-filtering a `code` form field.
  def self.unfiltered_path_parameters : Array(String)
    @@filter_mutex.synchronize { @@unfiltered_path_parameters.dup }
  end

  def self.unfiltered_path_parameters=(keys : Array(String)) : Nil
    @@filter_mutex.synchronize { @@unfiltered_path_parameters = keys }
  end

  private def self.filter_snapshot : {Array(String), Array(String), Array(Regex), Array(String)}
    @@filter_mutex.synchronize do
      {@@filter_exact, @@filter_contains, @@filter_regex, @@unfiltered_path_parameters}
    end
  end

  def self.filter_params(values : Hash(String, String), path_params : Hash(String, String)? = nil) : Hash(String, String)
    exact, contains, regexes, unfiltered = filter_snapshot
    out = Hash(String, String).new(initial_capacity: values.size)
    values.each do |key, value|
      out[key] = filter_param_value(key, value, path_params, unfiltered, exact, contains, regexes)
    end
    out
  end

  private def self.filter_param_value(key : String, value : String, path_params : Hash(String, String)?,
                                      unfiltered : Array(String), exact : Array(String),
                                      contains : Array(String), regexes : Array(Regex)) : String
    if path_params && !unfiltered.empty? && unfiltered.includes?(key) && path_params.has_key?(key)
      return value
    end
    filter_parameter_key?(key, exact, contains, regexes) ? "[FILTERED]" : value
  end

  private def self.append_filtered_params(io : IO, values : Hash(String, String), path_params : Hash(String, String)?) : Nil
    exact, contains, regexes, unfiltered = filter_snapshot
    io << '{'
    first = true
    values.each do |key, value|
      unless first
        io << ", "
      end
      first = false
      key.inspect(io)
      io << " => "
      filter_param_value(key, value, path_params, unfiltered, exact, contains, regexes).inspect(io)
    end
    io << '}'
  end

  private def self.filter_parameter_key?(key : String, exact : Array(String), contains : Array(String), regexes : Array(Regex)) : Bool
    if key.ascii_only?
      return true if exact.any? { |filter| ascii_equals_ignore_case?(key, filter) }
      return true if contains.any? { |filter| ascii_includes_ignore_case?(key, filter) }
    else
      downcased = key.downcase
      return true if exact.any? { |filter| downcased == filter }
      return true if contains.any? { |filter| downcased.includes?(filter) }
    end
    regexes.any? { |regex| regex.matches?(key) }
  end

  private def self.ascii_downcase(byte : UInt8) : UInt8
    (65_u8 <= byte <= 90_u8) ? byte + 32_u8 : byte
  end

  private def self.ascii_equals_ignore_case?(value : String, downcased : String) : Bool
    return false if value.bytesize != downcased.bytesize
    bytes = value.to_unsafe
    expected = downcased.to_unsafe
    value.bytesize.times do |i|
      return false unless ascii_downcase(bytes[i]) == expected[i]
    end
    true
  end

  private def self.ascii_includes_ignore_case?(value : String, downcased : String) : Bool
    needle_size = downcased.bytesize
    return true if needle_size == 0
    haystack_size = value.bytesize
    return false if needle_size > haystack_size
    bytes = value.to_unsafe
    needle = downcased.to_unsafe
    limit = haystack_size - needle_size
    i = 0
    while i <= limit
      j = 0
      while j < needle_size && ascii_downcase(bytes[i + j]) == needle[j]
        j += 1
      end
      return true if j == needle_size
      i += 1
    end
    false
  end

  # Redirect URLs whose query string must not be logged (Rails
  # `config.filter_redirect`). Empty by default; add fragments or hosts.
  @@filter_redirect : Array(String) = [] of String
  @@filter_redirect_mutex = Mutex.new

  def self.filter_redirect : Array(String)
    @@filter_redirect_mutex.synchronize { @@filter_redirect.dup }
  end

  def self.filter_redirect=(patterns : Array(String)) : Nil
    @@filter_redirect_mutex.synchronize { @@filter_redirect = patterns }
  end

  def self.filter_redirect?(url : String) : Bool
    filters = filter_redirect
    !filters.empty? && filters.any? { |pattern| url.includes?(pattern) }
  end

  # Replaces filtered redirect URLs with `[FILTERED]` for log lines.
  def self.filter_redirect_value(url : String) : String
    filter_redirect?(url) ? "[FILTERED]" : url
  end

  # Fiber-local tag stack for correlating logs (`current_tags` reads it).
  # Mirrors `Saci::CurrentAttributes`/`TimeZone`: the array lives on the
  # `Fiber` instance, so concurrent fibers never share state and a finished
  # fiber leaves nothing behind. Empty arrays stay on live fibers for reuse.
  class ::Fiber
    @__saci_tag_stack : Array(String)? = nil
    @__saci_request_sql_count : Int32 = 0
    @__saci_request_sql_ms : Float64 = 0.0
    @__saci_tracking_request_sql : Bool = false

    @[AlwaysInline]
    def __saci_tag_stack : Array(String)?
      @__saci_tag_stack
    end

    @[AlwaysInline]
    def __saci_tag_stack=(stack : Array(String)?) : Array(String)?
      @__saci_tag_stack = stack
    end

    @[AlwaysInline]
    def __saci_tag_stack=(stack : Array(String)) : Array(String)
      @__saci_tag_stack = stack
      stack
    end

    @[AlwaysInline]
    def __saci_request_sql_count : Int32
      @__saci_request_sql_count
    end

    @[AlwaysInline]
    def __saci_request_sql_count=(count : Int32) : Int32
      @__saci_request_sql_count = count
    end

    @[AlwaysInline]
    def __saci_request_sql_ms : Float64
      @__saci_request_sql_ms
    end

    @[AlwaysInline]
    def __saci_request_sql_ms=(ms : Float64) : Float64
      @__saci_request_sql_ms = ms
    end

    @[AlwaysInline]
    def __saci_tracking_request_sql? : Bool
      @__saci_tracking_request_sql
    end

    @[AlwaysInline]
    def __saci_tracking_request_sql : Bool
      @__saci_tracking_request_sql
    end

    @[AlwaysInline]
    def __saci_tracking_request_sql=(value : Bool) : Bool
      @__saci_tracking_request_sql = value
    end

    @[AlwaysInline]
    def __saci_record_request_sql(duration_ms : Float64) : Nil
      @__saci_request_sql_count += 1
      @__saci_request_sql_ms += duration_ms
    end
  end

  def self.tagged(*tags : String, & : -> T) : T forall T
    return yield if tags.empty?
    fiber = Fiber.current
    stack = fiber.__saci_tag_stack
    unless stack
      stack = Array(String).new(initial_capacity: tags.size)
      fiber.__saci_tag_stack = stack
    end
    tags.each { |tag| stack << tag }
    begin
      yield
    ensure
      tags.size.times { stack.pop? }
    end
  end

  def self.current_tags : Array(String)
    if tags = Fiber.current.__saci_tag_stack
      tags.dup
    else
      [] of String
    end
  end

  private def self.append_tagged_prefix(io : IO, request_id : String) : Nil
    tags = Fiber.current.__saci_tag_stack
    io << '['
    if tags && !tags.empty?
      tags.each_with_index do |tag, index|
        io << "] [" if index > 0
        io << tag
      end
      unless tags.includes?(request_id)
        io << "] [" << request_id
      end
    else
      io << request_id
    end
    io << "] "
  end

  # Array form of `tagged` (Crystal cannot splat an `Array` into `*tags`).
  def self.tagged_list(tags : Array(String), & : -> T) : T forall T
    return yield if tags.empty?
    fiber = Fiber.current
    stack = fiber.__saci_tag_stack
    unless stack
      stack = Array(String).new(initial_capacity: tags.size)
      fiber.__saci_tag_stack = stack
    end
    count = tags.size
    stack.concat(tags)
    begin
      yield
    ensure
      count.times { stack.pop? }
    end
  end

  # Correlation id for logs/traces: unique enough, not a secret, so it uses
  # the fast PRNG instead of a getrandom syscall per request.
  def self.request_id : String
    Random.rand(UInt64::MAX).to_s(16, precision: 16)
  end

  # FNV-1a 64-bit hex digest (pure Crystal), the weak ETag digest. With
  # `strong: true` returns a SHA-256 hex digest; `etag_digest` stays FNV by
  # default so weak ETags do not change.
  def self.etag_digest(fragment : String, strong : Bool = false) : String
    return strong_etag_digest(fragment) if strong
    hash = 0xcbf29ce484222325_u64
    fragment.each_byte do |byte|
      hash ^= byte
      hash &*= 0x100000001b3_u64
    end
    hash.to_s(16).rjust(16, '0')
  end

  # SHA-256 hex digest used for strong ETags.
  def self.strong_etag_digest(fragment : String) : String
    Digest::SHA256.hexdigest(fragment)
  end

  # From `APP_ENV`, defaulting to development. Read live (spec-friendly).
  def self.env : String
    ENV.fetch("APP_ENV", "development")
  end

  def self.development? : Bool
    env == "development"
  end

  def self.test? : Bool
    env == "test"
  end

  def self.production? : Bool
    env == "production"
  end

  def self.staging? : Bool
    env == "staging"
  end

  @@log_level : Symbol = :info
  @@log_level_mutex = Mutex.new

  def self.log_level : Symbol
    @@log_level_mutex.synchronize { @@log_level }
  end

  # Sets the logger severity (`:debug/:info/:notice/:warn/:error/:fatal`).
  def self.log_level=(level : Symbol) : Nil
    severity = case level
               when :debug  then ::Log::Severity::Debug
               when :info   then ::Log::Severity::Info
               when :notice then ::Log::Severity::Notice
               when :warn   then ::Log::Severity::Warn
               when :error  then ::Log::Severity::Error
               when :fatal  then ::Log::Severity::Fatal
               else              raise ArgumentError.new("Unknown log level #{level.inspect}")
               end
    @@log_level_mutex.synchronize { @@log_level = level }
    logger.level = severity
  end

  @@force_ssl : Bool = false
  @@force_ssl_mutex = Mutex.new

  # Redirects plain-HTTP requests to HTTPS (honors `X-Forwarded-Proto`,
  # skips localhost). Enable in production.
  def self.force_ssl : Bool
    @@force_ssl_mutex.synchronize { @@force_ssl }
  end

  def self.force_ssl=(value : Bool) : Nil
    @@force_ssl_mutex.synchronize { @@force_ssl = value }
  end

  # Explicit override; default follows the environment (detailed everywhere
  # except production).
  @@detailed_exceptions : Bool? = nil
  @@detailed_mutex = Mutex.new

  def self.show_detailed_exceptions? : Bool
    @@detailed_mutex.synchronize do
      v = @@detailed_exceptions
      v.nil? ? (env != "production" && env != "staging") : v
    end
  end

  def self.show_detailed_exceptions=(value : Bool?) : Nil
    @@detailed_mutex.synchronize { @@detailed_exceptions = value }
  end

  # Pure log-line builder (unit-tested; `Router#call` fills it in). Honors
  # `SACI_LOG_FORMAT=json` and the fiber-local tag stack. When *sql_count* is
  # positive the text line includes the per-request `(SQL: ...)` summary;
  # with `sql_count == 0` the line stays byte-identical to the old format.
  def self.request_log_line(method : String, path : String, status : Int32, elapsed_ms : Float64, params : Hash(String, String), request_id : String, path_params : Hash(String, String)? = nil, sql_count : Int32 = 0, sql_ms : Float64 = 0.0) : String
    if log_json?
      filtered = filter_params(params, path_params)
      if sql_count > 0
        {
          "time"        => Time.utc.to_rfc3339,
          "level"       => "INFO",
          "request_id"  => request_id,
          "method"      => method,
          "path"        => path,
          "status"      => status,
          "duration_ms" => elapsed_ms.round(2),
          "sql_ms"      => sql_ms.round(2),
          "sql_count"   => sql_count,
          "params"      => filtered,
          "tags"        => current_tags,
        }.to_json
      else
        {
          "time"        => Time.utc.to_rfc3339,
          "level"       => "INFO",
          "request_id"  => request_id,
          "method"      => method,
          "path"        => path,
          "status"      => status,
          "duration_ms" => elapsed_ms.round(2),
          "params"      => filtered,
          "tags"        => current_tags,
        }.to_json
      end
    else
      capacity = 96 + method.bytesize + path.bytesize + params.size * 22
      capacity += 48 if sql_count > 0
      String.build(capacity) do |io|
        append_tagged_prefix(io, request_id)
        io << "Completed " << status << " in " << elapsed_ms.round(1) << "ms"
        if sql_count > 0
          io << " (SQL: " << sql_ms.round(1) << "ms, " << sql_count
          io << (sql_count == 1 ? " query)" : " queries)")
        end
        io << " | " << method << ' ' << path << " | params="
        append_filtered_params(io, params, path_params)
      end
    end
  end
end

require "./support/core_ext"
require "./support/duration"
require "./support/structured_logging"
