require "./cache"
require "./cable"

module Saci
  module Cache
    # Redis-backed entries shared across processes. Each entry is one key
    # (`"<prefix><namespace:><key>"`) holding the same type-tagged
    # encoding as `MemoryStore`; TTLs come from `expires_in` (`SET ...
    # EX`). Connection handling mirrors `Throttle::RedisStore` (lazy
    # connect, one immediate retry, then `RedisDown`).
    #
    # `increment` is read-modify-write (atomic per instance, not across
    # processes — use Throttle-style Lua counters when linearity
    # matters). `clear` deletes every key under this store's `@prefix`
    # using SCAN + batched DEL (never FLUSHDB).
    class RedisStore < Store
      getter prefix : String

      @info : Cable::RedisWire::Info
      @conn : Cable::RedisWire::Conn?

      def initialize(url : String = ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379"), @prefix : String = "saci:cache:")
        info = begin
          Cable::RedisWire.parse_url(url)
        rescue ex : Cable::RedisDown
          raise RedisDown.new(ex.message || "unreachable")
        end
        @info = info
        @mutex = Mutex.new
        @incr_mutex = Mutex.new
        @conn = nil
      end

      def read(key : String) : String?
        case v = read_value(key)
        when String then v
        else             nil
        end
      end

      def read_value(key : String) : Value
        raw = get(namespaced(key))
        raw.nil? ? nil : decode(raw)
      end

      def write(key : String, value : String | Int | Float | Bool | Time | Nil, expires_in : Time::Span? = nil) : Bool
        full = "#{@prefix}#{namespaced(key)}"
        payload = encode(normalize(value))
        if secs = expiry_secs(expires_in)
          with_conn &.call(["SET", full, payload, "EX", secs.to_s])
        else
          with_conn &.call(["SET", full, payload])
        end
        true
      end

      def delete(key : String) : Bool
        full = "#{@prefix}#{namespaced(key)}"
        result = with_conn &.call(["DEL", full])
        result == 1_i64
      end

      def exist?(key : String) : Bool
        result = with_conn &.call(["EXISTS", "#{@prefix}#{namespaced(key)}"])
        result == 1_i64
      end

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

      def read_multi(keys : Enumerable(String)) : Hash(String, Value)
        requested = keys.to_a
        result = {} of String => Value
        return result if requested.empty?
        command = ["MGET"] of String
        requested.each { |key| command << "#{@prefix}#{namespaced(key)}" }
        reply = with_conn &.call(command)
        values = reply.as?(Array(Cable::RedisWire::RedisValue))
        return result unless values
        requested.each_with_index do |key, index|
          next if index >= values.size
          raw = values[index]
          next if raw.nil?
          if value = raw.as?(String)
            result[key] = decode(value)
          end
        end
        result
      end

      def increment(key : String, by : Int = 1) : Int64
        delta = by.to_i64
        # Own lock: `get`/`write` below take the connection mutex
        # themselves, so reusing it here would deadlock.
        @incr_mutex.synchronize do
          full = namespaced(key)
          raw = get(full)
          total = if raw.nil?
                    delta
                  else
                    case current = decode(raw)
                    when Int
                      current.to_i64 + delta
                    when String
                      if n = current.to_i64?
                        n + delta
                      else
                        raise ArgumentError.new("cache: cannot increment non-numeric value for #{key.inspect}")
                      end
                    else
                      raise ArgumentError.new("cache: cannot increment non-numeric value for #{key.inspect}")
                    end
                  end
          # Preserve the stored shape (String counters stay Strings so
          # `read` keeps hitting; integers stay tagged integers).
          if raw && decode(raw).is_a?(String)
            write(key, total.to_s)
          else
            write(key, total)
          end
          total
        end
      end

      def fetch(key : String, expires_in : Time::Span? = nil, &block : -> String) : String
        fetch(key, expires_in, nil, &block)
      end

      def fetch(key : String, expires_in : Time::Span? = nil, race_condition_ttl : Time::Span? = nil, &block : -> String) : String
        result = fetch_value(key, expires_in, race_condition_ttl) { block.call }
        return result if result.is_a?(String)
        fresh = block.call
        write(key, fresh, expires_in)
        fresh
      end

      def fetch_value(key : String, expires_in : Time::Span? = nil, &block : -> Value) : Value
        fetch_value(key, expires_in, nil, &block)
      end

      # `race_condition_ttl` is accepted for API parity with
      # `MemoryStore` but has no effect here: server-side TTLs drop
      # expired values, so there is no stale value to serve — a miss
      # recomputes synchronously.
      def fetch_value(key : String, expires_in : Time::Span? = nil, race_condition_ttl : Time::Span? = nil, &block : -> Value) : Value
        # A single raw GET disambiguates a miss (nil reply) from a stored
        # Nil hit (`"N:"`), avoiding a second EXISTS round-trip.
        if raw = get(namespaced(key))
          return decode(raw)
        end
        value = block.call
        write(key, value, expires_in)
        value
      end

      private def get(full : String) : String?
        result = with_conn &.call(["GET", "#{@prefix}#{full}"])
        result.as?(String)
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

      private def normalize(value : String | Int | Float | Bool | Time | Nil) : Value
        case value
        when Int   then value.to_i64
        when Float then value.to_f64
        else            value.as(Value)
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
            # One immediate retry: covers call-right-after-restart.
            begin
              conn2 = Cable::RedisWire::Conn.new(@info)
            rescue ex2 : Cable::RedisDown
              raise RedisDown.new(ex2.message || "unreachable")
            end
            @conn = conn2
            begin
              return yield conn2
            rescue ex3 : Cable::RedisDown
              raise RedisDown.new(ex3.message || "unreachable")
            end
          end
        end
      end
    end
  end
end
