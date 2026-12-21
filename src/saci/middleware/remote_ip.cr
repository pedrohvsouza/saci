module Saci
  module Middleware
    # Trusted-proxy aware client-IP resolution (Rails `ActionDispatch::RemoteIp`).
    #
    # ```
    # Saci.configure do |config|
    #   config.trusted_proxies = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "::1/128"]
    # end
    # ```
    #
    # Only when the direct peer (`context.remote_address`) is a trusted proxy
    # is `X-Forwarded-For` consulted. The header is walked right-to-left: trusted
    # proxy hops are skipped and the first untrusted address becomes the client.
    # Malformed values are ignored as a whole, and for an untrusted peer the
    # header is never consulted — so a client cannot spoof its address by simply
    # sending `X-Forwarded-For`. `context.remote_address` keeps its original
    # value whenever no trusted resolution happens.
    class RemoteIp
      include HTTP::Handler
      include Conditional

      # Loopback and private ranges (where kamal-proxy, Docker networks and
      # most reverse proxies reach the app from). Rails trusts these by
      # default; Saci leaves `trusted_proxies` empty, and generated apps opt
      # in through `config/initializers/trusted_proxies.cr`.
      PRIVATE_NETWORKS = [
        "127.0.0.0/8", "::1/128",
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
        "fc00::/7",
      ]

      @trusted_snapshot : Array(String)? = nil
      @proxy_matcher : Net::ProxyMatcher? = nil

      def initialize(@config : Configuration)
        @trusted_proxies = nil
      end

      def initialize(trusted_proxies : Array(String))
        @config = nil
        @trusted_proxies = trusted_proxies
      end

      def enabled? : Bool
        !trusted_proxies.empty?
      end

      def trusted_proxies : Array(String)
        @trusted_proxies || @config.not_nil!.trusted_proxies
      end

      def call(context : HTTP::Server::Context) : Nil
        return call_next(context) unless enabled?

        peer = context.remote_address
        peer_ip = case peer
                  when Socket::IPAddress then peer.address
                  when Nil               then nil
                  else                        peer.to_s
                  end
        return call_next(context) unless peer_ip
        peer_bytes = Net.ip_bytes(peer_ip)
        return call_next(context) unless peer_bytes
        matcher = proxy_matcher
        return call_next(context) unless matcher.matches?(peer_bytes)

        forwarded = context.request.headers["X-Forwarded-For"]?
        return call_next(context) unless forwarded && !forwarded.strip.empty?

        hops = forwarded.split(',').map(&.strip).reject(&.empty?)
        return call_next(context) if hops.empty?
        client : String? = nil
        leftmost : String? = nil

        hops.reverse_each do |hop|
          parsed = Net.parse_forwarded_ip(hop)
          # One malformed hop makes the whole chain untrustworthy. Falling
          # back to the socket address is safer than guessing.
          return call_next(context) unless parsed
          normalized, bytes = parsed
          leftmost = normalized
          if matcher.matches?(bytes)
            next
          else
            client = normalized
            break
          end
        end

        # Every hop was a trusted proxy: the left-most value is the client.
        client ||= leftmost
        if client
          context.remote_address = Socket::IPAddress.new(client, 0)
        end
        call_next(context)
      end

      private def proxy_matcher : Net::ProxyMatcher
        entries = trusted_proxies
        if (matcher = @proxy_matcher) && @trusted_snapshot == entries
          return matcher
        end
        snapshot = entries.dup
        matcher = Net::ProxyMatcher.new(snapshot)
        @trusted_snapshot = snapshot
        @proxy_matcher = matcher
        matcher
      end
    end
  end
end
