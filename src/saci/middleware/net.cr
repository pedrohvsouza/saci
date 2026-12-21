module Saci
  module Middleware
    # Small, dependency-free host/IP helpers shared by `HostAuthorization` and
    # `RemoteIp`. Crystal's `Socket::IPAddress` parses addresses but has no
    # CIDR or host-header helpers, so the prefix maths lives here.
    module Net
      LOOPBACK_HOSTS = {"localhost", "127.0.0.1", "::1", "0.0.0.0"}

      # Splits an HTTP `Host` value (or a configured host entry) into a
      # lower-cased host and an optional port. Bracketed IPv6 literals are
      # handled: `[::1]:3000` -> `{"::1", 3000}`.
      def self.split_host_port(value : String) : {String, Int32?}
        value = value.strip
        if value.starts_with?("[") && (close = value.index(']'))
          host = value[1...close].downcase
          rest = value[(close + 1)..]
          port = rest.starts_with?(":") ? rest[1..].to_i? : nil
          return {host, port}
        end

        # One colon means host:port. Multiple colons are an unbracketed IPv6
        # address, which cannot carry a port in a Host header.
        if value.count(':') == 1
          if index = value.rindex(':')
            host = value[0...index]
            port = value[(index + 1)..].to_i?
            if port
              return {host.downcase.rstrip('.'), port}
            end
          end
        end
        {value.downcase.rstrip('.'), nil}
      end

      # Matches a configured host entry against a request host/port.
      #
      # Supported entries:
      # * `example.com` (any port), `example.com:3000` (exact port)
      # * `*.example.com` (one or more subdomain labels, not the apex)
      # * `localhost` (also loopback IPs and `*.localhost`)
      # * IPv4 / bracketed IPv6 literals
      # * `*` (allow all)
      def self.host_entry_matches?(entry : String, host : String, port : Int32?) : Bool
        entry = entry.strip
        return false if entry.empty?

        if scheme_index = entry.index("://")
          entry = entry[(scheme_index + 3)..]
        end
        entry = entry.split('/', 2)[0]
        entry_host, entry_port = split_host_port(entry)
        return false if entry_port && entry_port != port
        return true if entry_host == "*"

        host = host.downcase.rstrip('.')
        if entry_host.starts_with?("*.")
          suffix = entry_host[1..] # ".example.com"
          return host.ends_with?(suffix) && host.size > suffix.size
        end

        if LOOPBACK_HOSTS.includes?(entry_host)
          return LOOPBACK_HOSTS.includes?(host) || host.ends_with?(".localhost")
        end

        entry_host == host
      end

      # A parsed trusted-proxy entry list: CIDRs and exact IPs are parsed once
      # and matched by network bytes. The snapshot cache in `Net.proxy_matcher`
      # invalidates when the configured array changes (assignment or `<<`).
      class ProxyMatcher
        @entries = [] of {Bytes, Int32}

        def initialize(entries : Array(String))
          entries.each do |entry|
            entry = entry.strip
            next if entry.empty?
            if entry.includes?('/')
              if parsed = Net.parse_cidr(entry)
                network, bits = parsed
                @entries << {network, bits}
              end
            elsif bytes = Net.ip_bytes(entry)
              @entries << {bytes, bytes.size * 8}
            end
          end
        end

        def matches?(bytes : Bytes) : Bool
          size = bytes.size
          @entries.any? do |network, bits|
            next false unless network.size == size
            Net.cidr_matches?(bytes, network, bits)
          end
        end
      end

      @@proxy_snapshot : Array(String)? = nil
      @@proxy_matcher : ProxyMatcher? = nil

      # Cached matcher for *entries*, rebuilt when the array contents change.
      def self.proxy_matcher(entries : Array(String)) : ProxyMatcher
        if matcher = @@proxy_matcher
          return matcher if @@proxy_snapshot == entries
        end
        snapshot = entries.dup
        matcher = ProxyMatcher.new(snapshot)
        @@proxy_snapshot = snapshot
        @@proxy_matcher = matcher
        matcher
      end

      # Parses an IPv4 or IPv6 literal into its 4/16 network bytes. Returns nil
      # for hostnames, malformed addresses and values carrying a port.
      def self.ip_bytes(value : String) : Bytes?
        value = value.strip
        return nil if value.empty?
        value = value[1...-1] if value.starts_with?("[") && value.ends_with?("]")
        if zone = value.index('%')
          value = value[0...zone]
        end
        return nil if value.includes?('/')
        return nil if value.includes?(':') == false && value.includes?('.') == false

        bytes = value.includes?(':') ? parse_ipv6(value) : parse_ipv4(value)
        return nil unless bytes

        # Canonicalise IPv4-mapped IPv6 (`::ffff:127.0.0.1`) so trusted-proxy
        # comparisons work regardless of how a proxy formats the address.
        if bytes.size == 16 && bytes[0, 10].all?(&.zero?) && bytes[10] == 0xff_u8 && bytes[11] == 0xff_u8
          return bytes[12, 4]
        end
        bytes
      end

      # True when *ip* is one of the configured proxy entries (IP or CIDR).
      def self.trusted_proxy?(ip : String, entries : Array(String)) : Bool
        bytes = ip_bytes(ip)
        return false unless bytes
        trusted_proxy?(bytes, entries)
      end

      # True when the already-parsed *bytes* match a configured proxy entry.
      def self.trusted_proxy?(bytes : Bytes, entries : Array(String)) : Bool
        proxy_matcher(entries).matches?(bytes)
      end

      # Parses `10.0.0.0/8` / `2001:db8::/32` into `{bytes, prefix_bits}`.
      def self.parse_cidr(entry : String) : {Bytes, Int32}?
        entry = entry.strip
        if slash = entry.index('/')
          ip_part = entry[0...slash]
          bits_part = entry[(slash + 1)..]
          return nil if bits_part.includes?('/')
          bytes = ip_bytes(ip_part)
          return nil unless bytes
          max_bits = bytes.size * 8
          bits = bits_part.to_i?
          return nil unless bits
          return nil if bits < 0 || bits > max_bits
          {bytes, bits}
        else
          bytes = ip_bytes(entry)
          return nil unless bytes
          {bytes, bytes.size * 8}
        end
      end

      # Returns the canonical textual form of an IP literal, or nil if the
      # value is not an IP address. Used for `X-Forwarded-For` values.
      def self.normalize_ip(value : String) : String?
        bytes = ip_bytes(value)
        return nil unless bytes
        format_ip(bytes)
      end

      # Convenience used by `RemoteIp`: is *value* a valid IP with an optional
      # `:port` suffix (some proxies append one to X-Forwarded-For entries)?
      def self.normalize_forwarded_ip(value : String) : String?
        parse_forwarded_ip(value).try(&.first)
      end

      # Parses a forwarded value once and returns both its canonical string and
      # network bytes, so `RemoteIp` can match and format without reparsing.
      def self.parse_forwarded_ip(value : String) : {String, Bytes}?
        value = value.strip
        return nil if value.empty?
        if bytes = ip_bytes(value)
          return {format_ip(bytes), bytes}
        end

        # `203.0.113.7:41234` (IPv4) and `[2001:db8::1]:41234` (IPv6).
        if value.starts_with?("[") && (close = value.index(']'))
          if bytes = ip_bytes(value[1...close])
            return {format_ip(bytes), bytes}
          end
        end
        if value.count(':') == 1 && (index = value.rindex(':'))
          candidate = value[0...index]
          if candidate.includes?('.')
            if bytes = ip_bytes(candidate)
              return {format_ip(bytes), bytes}
            end
          end
        end
        nil
      end

      private def self.parse_ipv4(value : String) : Bytes?
        slice = value.to_slice
        packed = parse_ipv4_bytes(slice, 0, slice.size)
        return nil unless packed
        bytes = Bytes.new(4)
        bytes[0] = ((packed >> 24) & 0xff).to_u8
        bytes[1] = ((packed >> 16) & 0xff).to_u8
        bytes[2] = ((packed >> 8) & 0xff).to_u8
        bytes[3] = (packed & 0xff).to_u8
        bytes
      end

      private def self.parse_ipv4_bytes(slice : Bytes, start : Int32, finish : Int32) : UInt32?
        length = finish - start
        return nil if length < 7 || length > 15
        result = 0_u32
        parts = 0
        i = start
        while i < finish
          part_start = i
          number = 0
          while i < finish && (byte = slice[i]) >= 48_u8 && byte <= 57_u8
            return nil if i - part_start >= 3
            number = number * 10 + (byte - 48_u8).to_i32
            i += 1
          end
          return nil if i == part_start || number > 255
          result = (result << 8) | number.to_u32
          parts += 1
          if i < finish
            return nil unless slice[i] == 46_u8
            i += 1
            return nil if i == finish
          end
        end
        return nil unless parts == 4
        result
      end

      private def self.parse_hex_word(slice : Bytes, start : Int32, finish : Int32) : UInt16?
        length = finish - start
        return nil if length < 1 || length > 4
        value = 0_u16
        i = start
        while i < finish
          byte = slice[i]
          digit = if byte >= 48_u8 && byte <= 57_u8
                    byte - 48_u8
                  elsif byte >= 97_u8 && byte <= 102_u8
                    byte - 97_u8 + 10
                  elsif byte >= 65_u8 && byte <= 70_u8
                    byte - 65_u8 + 10
                  else
                    return nil
                  end
          value = (value << 4) | digit.to_u16
          i += 1
        end
        value
      end

      private def self.parse_ipv6(value : String) : Bytes?
        slice = value.to_slice
        n = slice.size
        return nil if n < 2

        left = uninitialized StaticArray(UInt16, 8)
        right = uninitialized StaticArray(UInt16, 8)
        left_count = 0
        right_count = 0
        compressed = false
        i = 0

        if slice[0] == 58_u8 # ':'
          return nil unless n >= 2 && slice[1] == 58_u8
          compressed = true
          i = 2
        end

        while i < n
          token_start = i
          has_dot = false
          while i < n && slice[i] != 58_u8
            has_dot = true if slice[i] == 46_u8
            i += 1
          end
          token_len = i - token_start
          return nil if token_len == 0

          if has_dot
            return nil unless i == n
            packed = parse_ipv4_bytes(slice, token_start, i)
            return nil unless packed
            high = ((packed >> 16) & 0xffff).to_u16
            low = (packed & 0xffff).to_u16
            if compressed
              return nil if right_count + 2 > 8
              right[right_count] = high
              right[right_count + 1] = low
              right_count += 2
            else
              return nil if left_count + 2 > 8
              left[left_count] = high
              left[left_count + 1] = low
              left_count += 2
            end
          else
            word = parse_hex_word(slice, token_start, i)
            return nil unless word
            if compressed
              return nil if right_count >= 8
              right[right_count] = word
              right_count += 1
            else
              return nil if left_count >= 8
              left[left_count] = word
              left_count += 1
            end
          end

          if i < n
            i += 1 # consume ':'
            return nil if i >= n
            if slice[i] == 58_u8
              return nil if compressed
              compressed = true
              i += 1
            end
          end
        end

        total = left_count + right_count
        if compressed
          return nil if total >= 8
          zeros = 8 - total
        else
          return nil unless total == 8
          zeros = 0
        end

        bytes = Bytes.new(16)
        pos = 0
        left_count.times do |index|
          word = left[index]
          bytes[pos] = (word >> 8).to_u8
          bytes[pos + 1] = (word & 0xff).to_u8
          pos += 2
        end
        zeros.times do
          bytes[pos] = 0_u8
          bytes[pos + 1] = 0_u8
          pos += 2
        end
        right_count.times do |index|
          word = right[index]
          bytes[pos] = (word >> 8).to_u8
          bytes[pos + 1] = (word & 0xff).to_u8
          pos += 2
        end
        bytes
      end

      def self.cidr_matches?(bytes : Bytes, network : Bytes, bits : Int32) : Bool
        return false unless network.size == bytes.size
        full_bytes = bits // 8
        index = 0
        while index < full_bytes
          return false unless bytes[index] == network[index]
          index += 1
        end
        remaining = bits % 8
        if remaining > 0
          mask = (0xff << (8 - remaining)) & 0xff
          return false unless (bytes[full_bytes].to_i & mask) == (network[full_bytes].to_i & mask)
        end
        true
      end

      private def self.format_ip(bytes : Bytes) : String
        if bytes.size == 4
          return "#{bytes[0]}.#{bytes[1]}.#{bytes[2]}.#{bytes[3]}"
        end

        words = uninitialized StaticArray(UInt16, 8)
        count = bytes.size // 2
        count.times do |index|
          words[index] = ((bytes[index * 2].to_u16 << 8) | bytes[index * 2 + 1].to_u16)
        end

        # RFC 5952: compress the longest run of at least two zero words.
        best_start = -1
        best_length = 0
        index = 0
        while index < count
          if words[index] == 0
            run_start = index
            index += 1
            while index < count && words[index] == 0
              index += 1
            end
            run_length = index - run_start
            if run_length >= 2 && run_length > best_length
              best_start = run_start
              best_length = run_length
            end
          else
            index += 1
          end
        end

        String.build do |io|
          index = 0
          while index < count
            if index == best_start
              io << "::"
              index += best_length
              next
            end
            io << ':' if index > 0 && index != best_start + best_length
            io << words[index].to_s(16)
            index += 1
          end
        end
      end
    end
  end
end
