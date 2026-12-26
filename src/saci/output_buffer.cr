require "./scratch_buffer"

module Saci
  module Views
    # The IO every ECR template, layout and partial writes into.
    #
    # ECR block helpers write their body straight to the buffer, so `capture`
    # redirects writes into a separate sink to return the captured text.
    class OutputBuffer < IO
      @sinks : Array(String::Builder)? = nil

      DEFAULT_CAPACITY = 1024

      def initialize(initial_capacity : Int32 = DEFAULT_CAPACITY)
        @root = IO::Memory.new(initial_capacity)
      end

      def initialize(@root : IO::Memory)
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
      __saci_with_output_buffer { |buffer, memory| yield buffer; memory.to_s }
    end

    # Renders a whole page as the response body, without a String of it.
    def __saci_render_page(status : Int32 | Symbol, & : Views::OutputBuffer ->) : Nil
      __saci_with_output_buffer do |buffer, memory|
        yield buffer
        __saci_respond_page(memory.to_slice, normalize_status(status))
      end
    end

    @[NoInline]
    private def __saci_respond_page(page : Bytes, status : Int32) : Nil
      SecureHeaders.warn_csp_violations(request, response, String.new(page)) if SecureHeaders.csp_warnings?
      response.status_code = status
      response.content_type = "text/html; charset=utf-8"
      response.write(page)
      @performed = true
    end

    private def __saci_with_output_buffer(& : Views::OutputBuffer, IO::Memory -> T) : T forall T
      ScratchBuffer.open do |memory|
        buffer = Views::OutputBuffer.new(memory)
        stack = (@__saci_output_buffers ||= [] of Views::OutputBuffer)
        stack.push(buffer)
        begin
          yield buffer, memory
        ensure
          stack.pop
        end
      end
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
