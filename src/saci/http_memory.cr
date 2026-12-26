require "http/server"
require "socket"

class IO
  # These read through a 32 KiB buffer on the stack. Inlined into a caller
  # (LLVM does so in the HTTP request loop), every frame below it sits 32 KiB
  # deeper, for each open connection, and the GC scans that whole range.
  @[NoInline]
  def skip(bytes_count : Int) : Nil
    previous_def
  end

  @[NoInline]
  def skip_to_end : Nil
    previous_def
  end
end

module Saci
  # Response bodies are buffered in blocks of `IO::DEFAULT_BUFFER_SIZE`
  # (32 KiB). The stdlib keeps one per connection for as long as it stays
  # open; Saci lends one per response being written instead.
  # :nodoc:
  module ResponseBufferPool
    MAX_IDLE = 8

    @@idle = StaticArray(Pointer(UInt8), MAX_IDLE).new(Pointer(UInt8).null)
    @@size = 0
    @@mutex = Mutex.new(:unchecked)

    def self.checkout : Pointer(UInt8)
      @@mutex.synchronize do
        if @@size > 0
          @@size -= 1
          buffer = @@idle[@@size]
          @@idle[@@size] = Pointer(UInt8).null
          return buffer
        end
      end
      GC.malloc_atomic(IO::DEFAULT_BUFFER_SIZE.to_u32).as(UInt8*)
    end

    def self.release(buffer : Pointer(UInt8)) : Nil
      @@mutex.synchronize do
        if @@size < MAX_IDLE
          @@idle[@@size] = buffer
          @@size += 1
        end
      end
    end
  end
end

class HTTP::Server::Response::Output
  def close : Nil
    previous_def
  ensure
    if (buffer = @out_buffer) && @closed && @buffer_size == IO::DEFAULT_BUFFER_SIZE
      @out_count = 0
      @out_buffer = Pointer(UInt8).null
      Saci::ResponseBufferPool.release(buffer)
    end
  end

  private def out_buffer
    return super unless @buffer_size == IO::DEFAULT_BUFFER_SIZE
    @out_buffer ||= Saci::ResponseBufferPool.checkout
  end
end

class TCPSocket
  # :nodoc:
  property? __saci_gather_writes : Bool = false

  {% if LibC.has_constant?(:Msghdr) %}
    # A response whose head is buffered and whose body does not fit after it
    # leaves in one system call instead of one `write` for each.
    def write(slice : Bytes) : Nil
      if @__saci_gather_writes && @out_count > 0 && slice.size > @buffer_size - @out_count && !closed?
        pending = @out_count
        parts = uninitialized StaticArray(LibC::Iovec, 2)
        parts[0] = LibC::Iovec.new(iov_base: @out_buffer.as(Void*), iov_len: LibC::SizeT.new(pending))
        parts[1] = LibC::Iovec.new(iov_base: slice.to_unsafe.as(Void*), iov_len: LibC::SizeT.new(slice.size))
        message = LibC::Msghdr.new
        message.msg_iov = parts.to_unsafe
        message.msg_iovlen = 2
        written = @fd_lock.write { LibC.sendmsg(fd, pointerof(message), 0) }.to_i64
        if written >= pending
          @out_count = 0
          slice += (written - pending)
          return if slice.empty?
        elsif written > 0
          @out_buffer.move_from(@out_buffer + written, pending - written)
          @out_count = pending - written.to_i32
        end
        # A full socket buffer or an error is left to the regular path.
      end
      super(slice)
    end
  {% end %}
end
