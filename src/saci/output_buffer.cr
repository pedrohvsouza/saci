module Saci
  module Views
    # The IO every ECR template, layout and partial writes into.
    #
    # ECR block helpers write their body straight to the buffer, so `capture`
    # redirects writes into a separate sink to return the captured text.
    class OutputBuffer < IO
      DEFAULT_CAPACITY = 1024

      @sinks : Array(String::Builder)? = nil

      def initialize(initial_capacity : Int32 = DEFAULT_CAPACITY)
        @root = IO::Memory.new(initial_capacity)
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("Saci::Views::OutputBuffer is write-only")
      end

      def write(slice : Bytes) : Nil
        if sinks = @sinks
          if sink = sinks.last?
            sink.write(slice)
            return
          end
        end
        @root.write(slice)
      end

      # Runs the block with every write redirected, and returns what was
      # written in the meantime. Nested captures stack.
      def capture(& : ->) : String
        sink = String::Builder.new
        sinks = (@sinks ||= [] of String::Builder)
        sinks.push(sink)
        begin
          yield
        ensure
          sinks.pop
        end
        sink.to_s
      end

      def contents : String
        @root.to_s
      end
    end
  end

  class Controller
    @__saci_output_buffers : Array(Views::OutputBuffer)? = nil

    def __saci_buffered(& : Views::OutputBuffer ->) : String
      buffer = Views::OutputBuffer.new
      stack = (@__saci_output_buffers ||= [] of Views::OutputBuffer)
      stack.push(buffer)
      begin
        yield buffer
      ensure
        stack.pop
      end
      buffer.contents
    end

    # The markup a block produced: what it wrote to the current buffer
    # (ECR block helpers), or else its String value.
    def __saci_capture(& : -> _) : String
      result = nil
      captured = if buffer = @__saci_output_buffers.try(&.last?)
                   buffer.capture { result = yield }
                 else
                   result = yield
                   ""
                 end
      return captured unless captured.empty?
      value = result
      value.is_a?(String) ? value : ""
    end
  end
end
