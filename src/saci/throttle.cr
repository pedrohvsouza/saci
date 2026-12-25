require "set"

module Saci
  # Fixed-window throttling and blocklisting, in-process by default and shared
  # across processes with `RedisStore` or `DbStore`.
  #
  # ```
  # Saci::Throttle.throttle("logins/ip", limit: 5, period: 1.minute) do |ctx|
  #   ctx.request.path == "/login" ? Saci::Throttle.client_ip(ctx) : nil
  # end
  # Saci::Throttle.safelist { |ctx| Saci::Throttle.client_ip(ctx) == "127.0.0.1" }
  # ```
  #
  # Throttled requests get 429 + `Retry-After`; blocklisted get 403. Rules with
  # `headers: true` add `RateLimit-Policy`/`RateLimit` headers. Degradation is
  # fail-open: an unreachable store warns to STDERR and allows the request.
  module Throttle
    # Raised when the Redis store is unreachable. `check` never
    # propagates it (fail-open, see above); it surfaces from direct
    # `RedisStore#increment` calls.
    class RedisDown < Exception
    end

    # Counter backend. `MemoryStore` is the default (single process);
    # `RedisStore` shares fixed windows across processes.
    abstract class Store
      # Increments the fixed-window bucket, creating it with a TTL when new.
      # Returns the new count. `bucket` encodes `"<rule>:<key>:<window>"`;
      # connection failures surface as store-down errors for fail-open.
      abstract def increment(bucket : String, window : Int64, period_secs : Int64, ttl_secs : Int32) : Int32

      # Best-effort reset of all counters (spec isolation); never raises.
      def clear : Nil
      end
    end

    # In-process fixed windows.
    class MemoryStore < Store
      SWEEP_EVERY         =     256
      SWEEP_INTERVAL_SECS =   1_i64
      DEFAULT_MAX_ENTRIES = 100_000

      # `max_entries` bounds memory under a distributed key/IP flood
      # (evicting expired entries first, then the oldest entry).
      def initialize(@max_entries : Int32 = DEFAULT_MAX_ENTRIES)
        @max_entries = 1 if @max_entries < 1
        # bucket => {count, window, period_secs}
        @counts = {} of String => Tuple(Int32, Int64, Int64)
        @mutex = Mutex.new
        @increments_since_sweep = 0
        @last_sweep = Time.utc.to_unix
        @capacity_swept = false
      end

      def increment(bucket : String, window : Int64, period_secs : Int64, ttl_secs : Int32) : Int32
        @mutex.synchronize do
          now = Time.utc.to_unix
          @increments_since_sweep += 1
          swept = false
          if @increments_since_sweep >= SWEEP_EVERY || now - @last_sweep >= SWEEP_INTERVAL_SECS
            sweep_locked(now)
            @increments_since_sweep = 0
            @last_sweep = now
            @capacity_swept = false
            swept = true
          end

          unless @counts.has_key?(bucket)
            if @counts.size >= @max_entries
              unless @capacity_swept || swept
                sweep_locked(now)
                @last_sweep = now
              end
              @capacity_swept = true
              while @counts.size >= @max_entries
                @counts.delete(@counts.first_key)
              end
            end
          end

          current = @counts[bucket]?.try(&.[0]) || 0
          @counts[bucket] = {current + 1, window, period_secs}
          current + 1
        end
      end

      def clear : Nil
        @mutex.synchronize do
          @counts.clear
          @increments_since_sweep = 0
          @last_sweep = Time.utc.to_unix
          @capacity_swept = false
        end
      end

      private def sweep_locked(now : Int64) : Nil
        @counts.reject! { |_, entry| entry[1] < now // entry[2] - 1 }
      end
    end

    # Redis-backed fixed windows shared across processes. Each bucket is one
    # key bumped and given a TTL by an atomic Lua script; keys rotate every
    # window and expire on their own.
    class RedisStore < Store
      INCR_SCRIPT = "local c = redis.call('INCR', KEYS[1]); if c == 1 then redis.call('EXPIRE', KEYS[1], ARGV[1]) end; return c"

      getter prefix : String

      @info : Cable::RedisWire::Info
      @conn : Cable::RedisWire::Conn?

      def initialize(url : String = ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379"), @prefix : String = "saci:throttle:")
        @info = Cable::RedisWire.parse_url(url)
        @mutex = Mutex.new
        @conn = nil
      end

      def increment(bucket : String, window : Int64, period_secs : Int64, ttl_secs : Int32) : Int32
        key = "#{@prefix}#{bucket}"
        begin
          result = with_conn &.call("EVAL", INCR_SCRIPT, "1", key, ttl_secs.to_s)
        rescue ex : Cable::RedisDown
          raise RedisDown.new(ex.message || "unreachable")
        end
        count = result.as?(Int64).try(&.to_i)
        raise RedisDown.new("redis: unexpected EVAL reply #{result.inspect}") if count.nil?
        count
      end

      # Deletes every key under this store's prefix using SCAN + batched
      # DEL (best-effort, never raises — a store outage during reset must
      # not fail specs). Other prefixes and unrelated data are untouched
      # (no FLUSHDB, ever).
      def clear : Nil
        pattern = "#{glob_escape(@prefix)}*"
        cursor = "0"
        begin
          loop do
            reply = with_conn &.call(["SCAN", cursor, "MATCH", pattern, "COUNT", "500"])
            parts = reply.as?(Array(Cable::RedisWire::RedisValue))
            break unless parts && parts.size == 2
            cursor = parts[0].as?(String) || "0"
            batch = parts[1].as?(Array(Cable::RedisWire::RedisValue))
            keys = batch ? batch.compact_map(&.as?(String)) : [] of String
            with_conn &.call(["DEL"] + keys) unless keys.empty?
            break if cursor == "0"
          end
        rescue
        end
        nil
      end

      private def glob_escape(value : String) : String
        String.build do |io|
          value.each_char do |ch|
            if ch == '*' || ch == '?' || ch == '[' || ch == ']' || ch == '\\'
              io << '\\'
            end
            io << ch
          end
        end
      end

      private def with_conn(& : Cable::RedisWire::Conn -> Cable::RedisWire::RedisValue) : Cable::RedisWire::RedisValue
        @mutex.synchronize do
          begin
            conn = @conn ||= Cable::RedisWire::Conn.new(@info)
            return yield conn
          rescue ex : Cable::RedisDown
            begin
              @conn.try(&.close)
            rescue
            end
            @conn = nil
            # One immediate retry: covers check-right-after-restart.
            conn2 = Cable::RedisWire::Conn.new(@info)
            @conn = conn2
            return yield conn2
          end
        end
      end
    end

    struct Rule
      getter name : String
      getter limit : Int32
      getter period : Time::Span
      getter key_for : HTTP::Server::Context -> String?
      getter? headers : Bool

      def initialize(@name : String, @limit : Int32, @period : Time::Span, @key_for : HTTP::Server::Context -> String?, @headers : Bool = false)
      end
    end

    # One window's state after a hit: `remaining` requests left and
    # `reset` seconds until the window ends.
    record Quota, policy : String, limit : Int32, period : Int32, remaining : Int32, reset : Int32

    # `RateLimit-Policy` and `RateLimit` header values, one item per quota.
    def self.rate_limit_headers(quotas : Array(Quota)) : Hash(String, String)
      return {} of String => String if quotas.empty?
      {
        "RateLimit-Policy" => quotas.map { |q| %(#{policy_token(q.policy)};q=#{q.limit};w=#{q.period}) }.join(", "),
        "RateLimit"        => quotas.map { |q| %(#{policy_token(q.policy)};r=#{q.remaining};t=#{q.reset}) }.join(", "),
      }
    end

    private def self.policy_token(name : String) : String
      %("#{name.gsub('\\', "\\\\").gsub('"', "\\\"")}")
    end

    # Copy-on-write snapshots: mutations replace the array under `@@mutex`,
    # readers grab the reference without locking. Nil until first registration.
    @@rules : Array(Rule)? = nil
    @@safelists : Array(HTTP::Server::Context -> Bool)? = nil
    @@blocklists : Array(HTTP::Server::Context -> Bool)? = nil
    @@mutex = Mutex.new
    @@store : Store? = nil
    @@store_mutex = Mutex.new

    private def self.store_locked : Store
      @@store ||= MemoryStore.new
    end

    # Counter backend (default: in-process `MemoryStore`). Swap for
    # `RedisStore` or `DbStore` to share windows across processes:
    # `Saci::Throttle.store = Saci::Throttle::RedisStore.new(url)`.
    def self.store : Store
      @@store_mutex.synchronize { store_locked }
    end

    def self.store=(store : Store) : Nil
      @@store_mutex.synchronize { @@store = store }
    end

    # `Saci::Throttle.store = :db` (requires `require "saci/throttle_db"`)
    # or `= :memory`.
    def self.store=(kind : Symbol) : Nil
      case kind
      when :memory then self.store = MemoryStore.new
      when :db
        raise ArgumentError.new(%(Saci::Throttle.store = :db requires `require "saci/throttle_db"`))
      else
        raise ArgumentError.new("Unknown throttle store #{kind.inspect} (expected :memory or :db, or assign a Saci::Throttle::Store)")
      end
    end

    # `headers: true` adds `RateLimit-Policy` / `RateLimit` to every
    # response the rule counts, so clients can pace themselves.
    def self.throttle(name : String | Symbol, limit : Int32, period : Time::Span, headers : Bool = false, &discriminator : HTTP::Server::Context -> String?) : Nil
      rule = Rule.new(name.to_s, limit, period, discriminator, headers)
      @@mutex.synchronize do
        current = @@rules
        @@rules = current ? (current.dup << rule) : [rule]
      end
    end

    # Multi-window helper: registers one rule per window sharing the same
    # discriminator (e.g. 4/s + 30/m), named `"#{name}/#{index}"`.
    #
    # ```
    # Saci::Throttle.multi("global", windows: [
    #   {limit: 4, period: 1.second},
    #   {limit: 30, period: 1.minute},
    # ]) { |ctx| Saci::Throttle.client_ip(ctx) }
    # ```
    def self.multi(name : String | Symbol, windows : Array(NamedTuple(limit: Int32, period: Time::Span)), headers : Bool = false, &discriminator : HTTP::Server::Context -> String?) : Nil
      base = name.to_s
      windows.each_with_index do |w, i|
        throttle("#{base}/#{i}", limit: w[:limit], period: w[:period], headers: headers, &discriminator)
      end
    end

    # Convenience login throttle (POST /login* per IP).
    def self.throttle_login(limit : Int32 = 4, period : Time::Span = 1.minute, name : String | Symbol = "login") : Nil
      throttle(name, limit: limit, period: period) do |ctx|
        path = ctx.request.path || ""
        if ctx.request.method == "POST" && path.starts_with?("/login")
          client_ip(ctx)
        else
          nil
        end
      end
    end

    def self.safelist(&rule : HTTP::Server::Context -> Bool) : Nil
      @@mutex.synchronize do
        current = @@safelists
        @@safelists = current ? (current.dup << rule) : [rule]
      end
    end

    def self.blocklist(&rule : HTTP::Server::Context -> Bool) : Nil
      @@mutex.synchronize do
        current = @@blocklists
        @@blocklists = current ? (current.dup << rule) : [rule]
      end
    end

    # Clears rules, lists and counters (spec isolation).
    def self.reset! : Nil
      store = @@store_mutex.synchronize { store_locked }
      @@mutex.synchronize do
        @@rules = nil
        @@safelists = nil
        @@blocklists = nil
      end
      store.clear
    end

    def self.clear_counts! : Nil
      store = @@store_mutex.synchronize { store_locked }
      store.clear
    end

    # Client address resolved by `Middleware::RemoteIp`. Never reads
    # `X-Forwarded-For` itself: `RemoteIp` only trusts it from configured
    # `trusted_proxies`, so configure that rather than trusting the header.
    def self.client_ip(context : HTTP::Server::Context) : String
      case addr = context.remote_address
      when Socket::IPAddress then addr.address
      when Nil               then "unknown"
      else                        addr.to_s
      end
    end

    def self.blocked?(context : HTTP::Server::Context) : Bool
      lists = @@blocklists
      return false unless lists
      lists.any? { |rule| rule.call(context) }
    end

    def self.safelisted?(context : HTTP::Server::Context) : Bool
      lists = @@safelists
      return false unless lists
      lists.any? { |rule| rule.call(context) }
    end

    # Returns nil when allowed, or seconds until retry when throttled.
    # Safelist/blocklist behavior is backend-independent. A dead store
    # is fail-open (STDERR warning, request allowed — see module docs).
    def self.check(context : HTTP::Server::Context) : Int32?
      evaluate(context)[0]
    end

    EMPTY_QUOTAS = [] of Quota

    # Like `check`, plus the quotas of the rules declared with
    # `headers: true` that counted this request.
    def self.evaluate(context : HTTP::Server::Context) : {Int32?, Array(Quota)}
      rules = @@rules
      return {nil, EMPTY_QUOTAS} unless rules
      return {nil, EMPTY_QUOTAS} if safelisted?(context)
      quotas = [] of Quota
      rules.each do |rule|
        key = rule.key_for.call(context)
        next if key.nil?
        quota = count(rule.name, key, rule.limit, rule.period)
        next unless quota
        quotas << quota if rule.headers?
        return {quota.reset, quotas} if quota.remaining < 0
      end
      {nil, quotas}
    end

    # Counts one hit for `key` under rule `name` outside a request (background
    # work, per-phone limits). Returns nil when allowed, or seconds until reset
    # once over `limit`; same fail-open behavior as `check`.
    def self.hit(name : String | Symbol, key : String, limit : Int32, period : Time::Span) : Int32?
      quota = count(name.to_s, key, limit, period)
      quota.reset if quota && quota.remaining < 0
    end

    # Counts one hit and returns the window's state (`remaining` is
    # negative once over the limit), or nil when the store is unreachable
    # (fail-open). `bucket_name` defaults to *name*.
    def self.count(name : String, key : String, limit : Int32, period : Time::Span, bucket_name : String = name) : Quota?
      store = @@store_mutex.synchronize { store_locked }
      now = Time.utc.to_unix
      period_secs = period.total_seconds.to_i64
      period_secs = 1_i64 if period_secs < 1
      window = now // period_secs
      bucket = "#{bucket_name}:#{key}:#{window}"
      ttl = ((window + 1) * period_secs - now).to_i
      ttl = 1 if ttl < 1
      hits = begin
        store.increment(bucket, window, period_secs, ttl)
      rescue ex : Exception
        STDERR.puts("warning: saci throttle store unreachable (#{ex.message}); allowing request (fail-open)")
        return nil
      end
      reset = ((window + 1) * period_secs - now).clamp(0_i64, period_secs).to_i
      remaining = hits > limit ? -1 : limit - hits
      Quota.new(name, limit, period_secs.to_i, remaining, reset)
    end
  end
end
