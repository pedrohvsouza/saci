require "base64"
require "http/server"
require "http/web_socket/protocol"
require "./crypto_primitives"
require "./http_memory"

# Avoid pulling `OpenSSL::Digest` (`EVP_Digest*`) into binaries solely for the
# RFC 6455 WebSocket `Sec-WebSocket-Accept` handshake.
class HTTP::WebSocket::Protocol
  def self.key_challenge(key : String) : String
    digest = uninitialized StaticArray(UInt8, 20)
    ctx = Saci::CryptoPrimitives::SHA1::Context.new
    ctx.update(key.to_slice)
    ctx.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11".to_slice)
    ctx.final_into(digest.to_slice)
    Base64.strict_encode(digest.to_slice)
  end
end

# Avoid pulling `String::Formatter` and `Float::Printer::RyuPrintf` (~300 KB
# of `.text`) into every Saci binary solely through stdlib `HTTP::LogHandler`'s
# `Float#humanize` call (which is compiled into `HTTP::Handler+` dispatch even
# when `HTTP::LogHandler` is unused).
class HTTP::LogHandler
  private def elapsed_text(elapsed) : String
    total_ns = elapsed.total_nanoseconds.to_i64
    if total_ns >= 60_000_000_000_i64
      hundredths = (total_ns * 100 // 60_000_000_000_i64)
      "#{hundredths // 100}.#{(hundredths % 100).to_s.rjust(2, '0')}m"
    elsif total_ns >= 1_000_000_000_i64
      hundredths = (total_ns * 100 // 1_000_000_000_i64)
      "#{hundredths // 100}.#{(hundredths % 100).to_s.rjust(2, '0')}s"
    elsif total_ns >= 1_000_000_i64
      hundredths = (total_ns * 100 // 1_000_000_i64)
      "#{hundredths // 100}.#{(hundredths % 100).to_s.rjust(2, '0')}ms"
    elsif total_ns >= 1_000_i64
      hundredths = (total_ns * 100 // 1_000_i64)
      "#{hundredths // 100}.#{(hundredths % 100).to_s.rjust(2, '0')}µs"
    else
      "#{total_ns}ns"
    end
  end
end

# The stdlib allocates a fixed 4096-byte read buffer per WebSocket. Saci makes
# it configurable (`Saci.config.websocket_buffer_size`): with thousands of
# idle sockets that buffer is a large share of each connection's memory.
class HTTP::WebSocket
  class_property read_buffer_size : Int32 = 4096

  def initialize(@ws : Protocol)
    @buffer = Bytes.new(HTTP::WebSocket.read_buffer_size)
    @current_message = IO::Memory.new
  end
end

module Saci
  # `HTTP::Server` with per-connection memory tuned for many idle sockets.
  #
  # Crystal's stdlib gives every accepted socket two 32 KiB I/O buffers (read
  # and write). That is generous for bulk HTTP but dominates the footprint of
  # long-lived WebSocket connections, which mostly carry small frames.
  # `socket_buffer_size` (`Saci.config.socket_buffer_size`, 4000 bytes by default)
  # is applied before the first read, so a request never allocates the big
  # buffers. `nil` keeps the stdlib default.
  #
  # `request_timeout` is the longest a request in progress (line, headers or
  # body) may go without sending data, so slow large uploads still finish, and
  # `keep_alive_timeout` bounds an idle keep-alive connection waiting for the
  # next request. Both are off when `nil`. They only apply to request reads,
  # never to response writes or upgraded connections (WebSocket, SSE,
  # streaming, `send_file`).
  #
  # Accepted TCP sockets get `TCP_NODELAY`. A response larger than the
  # socket buffer leaves in several writes, and with Nagle on, the last one
  # waits for the client's delayed ACK (~40ms on Linux) on every keep-alive
  # request. Writes are already coalesced by the buffer, so Nagle adds
  # nothing but that stall.
  class HTTPServer < ::HTTP::Server
    property socket_buffer_size : Int32?
    property request_timeout : Time::Span?
    property keep_alive_timeout : Time::Span?

    def initialize(handler : ::HTTP::Handler | ::HTTP::Handler::HandlerProc, @socket_buffer_size : Int32? = nil, *,
                   @request_timeout : Time::Span? = nil, @keep_alive_timeout : Time::Span? = nil)
      super(handler)
    end

    private def handle_client(io : IO)
      if io.is_a?(TCPSocket)
        begin
          io.tcp_nodelay = true
          io.__saci_gather_writes = true
        rescue Socket::Error
          # The client already hung up; the stdlib handles the closed socket.
        end
      end
      if (size = @socket_buffer_size) && io.is_a?(IO::Buffered)
        begin
          io.buffer_size = size
        rescue ArgumentError
          # Buffers already allocated (e.g. TLS socket after handshake).
        end
      end
      io.sync = false if io.is_a?(IO::Buffered)
      {% unless flag?(:without_openssl) %}
        if io.is_a?(OpenSSL::SSL::Socket::Server)
          begin
            io.accept
          rescue ex
            Saci.logger.debug { "TLS handshake failed: #{ex.message}" }
            return
          end
        end
      {% end %}
      timed : IO = if @request_timeout || @keep_alive_timeout
        TimeoutIO.new(io, @request_timeout, @keep_alive_timeout)
      else
        io
      end
      @processor.process(timed)
    rescue ex : ::HTTP::Server::ClientError
      # The stdlib flushes and closes the response outside its own handler
      # rescue, so a client that hangs up at that moment ("Broken pipe")
      # escapes as an unhandled fiber exception. It is a routine disconnect.
      Saci.logger.debug { "client gone: #{ex.message}" }
    ensure
      begin
        io.close
      rescue IO::Error
      end
    end
  end

  # Wraps an accepted connection so request reads obey the server timeouts.
  # Reads after the first response settle into keep-alive idle mode; writes
  # and upgraded connections are never timed.
  class TimeoutIO < IO
    @idle : Bool
    @disabled : Bool

    # The socket's own read timeout restarts on every read, so switching it
    # only when the connection goes idle or busy costs nothing per read.
    def initialize(@io : IO, @request_timeout : Time::Span?, @keep_alive_timeout : Time::Span?)
      @idle = false
      @disabled = false
      set_socket_read_timeout(@request_timeout)
    end

    def disable_timeouts : Nil
      @disabled = true
      @idle = false
      set_socket_read_timeout(nil)
    end

    def read(slice : Bytes) : Int32
      timed_read { @io.read(slice) }
    end

    def read_byte : UInt8?
      timed_read { @io.read_byte }
    end

    # Keeps the stdlib's peek-based request parsing fast path.
    def peek : Bytes?
      timed_read { @io.peek }
    end

    def write(slice : Bytes) : Nil
      @io.write(slice)
    end

    def write_byte(byte : UInt8) : Nil
      @io.write_byte(byte)
    end

    def flush : Nil
      @io.flush
      enter_idle
    end

    def close : Nil
      @io.close
    end

    def closed? : Bool
      @io.closed?
    end

    def remote_address : Socket::Address?
      io = @io
      {% if flag?(:without_openssl) %}
        case io
        when TCPSocket
          io.remote_address
        when UNIXSocket
          io.remote_address
        else
          nil
        end
      {% else %}
        case io
        when TCPSocket
          io.remote_address
        when UNIXSocket
          io.remote_address
        when OpenSSL::SSL::Socket::Server
          io.remote_address
        else
          nil
        end
      {% end %}
    end

    def local_address : Socket::Address?
      io = @io
      {% if flag?(:without_openssl) %}
        case io
        when TCPSocket
          io.local_address
        when UNIXSocket
          io.local_address
        else
          nil
        end
      {% else %}
        case io
        when TCPSocket
          io.local_address
        when UNIXSocket
          io.local_address
        when OpenSSL::SSL::Socket::Server
          io.local_address
        else
          nil
        end
      {% end %}
    end

    private def timed_read(& : -> T) : T forall T
      result = yield
      if @idle && progressed?(result)
        @idle = false
        set_socket_read_timeout(@request_timeout)
      end
      result
    end

    private def progressed?(value : Int32) : Bool
      value > 0
    end

    private def progressed?(value : UInt8?) : Bool
      !value.nil?
    end

    private def progressed?(value : Bytes?) : Bool
      !value.nil? && !value.empty?
    end

    private def enter_idle : Nil
      return if @disabled || @idle
      @idle = true
      set_socket_read_timeout(@keep_alive_timeout)
    end

    private def set_socket_read_timeout(value : Time::Span?) : Nil
      io = @io
      {% if flag?(:without_openssl) %}
        if io.is_a?(Socket)
          io.read_timeout = value
        end
      {% else %}
        case io
        when Socket
          io.read_timeout = value
        when OpenSSL::SSL::Socket
          io.read_timeout = value
        end
      {% end %}
    end
  end

  # `HTTP::WebSocketHandler` that does not keep the HTTP response's own
  # 32 KiB output buffer alive for the lifetime of the socket: the 101 reply
  # is written unbuffered (`sync`), so that buffer is never allocated. Frames
  # go through the socket's own (smaller) buffer.
  class WebSocketHandler < ::HTTP::WebSocketHandler
    def call(context) : Nil
      if websocket_upgrade_request?(context.request)
        if output = context.response.output.as?(IO::Buffered)
          output.sync = true
        end
      end
      super
      if handler = context.response.upgrade_handler
        context.response.upgrade_handler = ->(io : IO) do
          if timed = io.as?(Saci::TimeoutIO)
            timed.disable_timeouts
          end
          handler.call(io)
          nil
        end
      end
    end
  end
end
