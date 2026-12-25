require "./throttle"
require "./cable"

module Saci
  module Throttle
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
  end
end
