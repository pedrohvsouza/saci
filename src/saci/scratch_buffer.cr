module Saci
  # Growable buffers reused to build response bodies. A page or JSON document
  # built in a fresh buffer leaves every size it grew through as garbage.
  # :nodoc:
  module ScratchBuffer
    MAX_IDLE     = 4
    MAX_CAPACITY = 128 * 1024

    @@idle = [] of IO::Memory
    @@mutex = Mutex.new(:unchecked)

    def self.checkout : IO::Memory
      @@mutex.synchronize { @@idle.pop? } || IO::Memory.new(4096)
    end

    # The caller must not keep a slice of the buffer.
    def self.release(buffer : IO::Memory) : Nil
      return if buffer.@capacity > MAX_CAPACITY
      buffer.clear
      @@mutex.synchronize { @@idle << buffer if @@idle.size < MAX_IDLE }
    end

    def self.open(& : IO::Memory -> T) : T forall T
      buffer = checkout
      begin
        yield buffer
      ensure
        release(buffer)
      end
    end
  end
end
