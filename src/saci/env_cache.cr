# Settings Saci reads from ENV on every request stay live (specs and boot code
# change them) without a `getenv` and a String each time: a write through `ENV`
# starts a new generation, and cached values are read again.
module ENV
  @@__saci_generation = Atomic(UInt32).new(1_u32)

  # :nodoc:
  def self.__saci_generation : UInt32
    @@__saci_generation.get(:acquire)
  end

  def self.[]=(key : String, value : String?)
    previous_def
  ensure
    @@__saci_generation.add(1_u32, :release)
  end

  def self.delete(key : String) : String?
    previous_def
  ensure
    @@__saci_generation.add(1_u32, :release)
  end
end

module Saci
  # :nodoc:
  class EnvValue
    private class Snapshot
      getter generation : UInt32
      getter value : String?

      def initialize(@generation : UInt32, @value : String?)
      end
    end

    @snapshot : Snapshot? = nil

    def initialize(@key : String)
    end

    def get : String?
      generation = ENV.__saci_generation
      if (snapshot = @snapshot) && snapshot.generation == generation
        return snapshot.value
      end
      value = ENV[@key]?
      @snapshot = Snapshot.new(generation, value)
      value
    end
  end
end
