require "../exceptions"

module Saci
  module Middleware
    # Applies `config.exceptions_app` (and, in production, the built-in error
    # pages) to 400/404/422/500 responses produced by an exception or router
    # error.
    #
    # The router handles its own exceptions and writes a response, so a plain
    # rescue wrapper would never see an unhandled error. A deferred output
    # decides on the first write whether the response needs to be held for
    # replacement (framework/exceptions errors); successful, streaming,
    # controller-rendered error and large file responses pass straight through
    # with no buffering or extra copy. It is disabled in development unless an
    # explicit `exceptions_app` is configured, preserving the detailed router
    # error page.
    class ShowExceptions
      include HTTP::Handler
      include Conditional

      STATUSES = {400, 404, 422, 500}

      # Response output that buffers only responses ShowExceptions may replace.
      # On the first write it checks the current status and router/exception
      # flags: framework error responses are held in a small buffer, every
      # other response streams through to the original output.
      class DeferredOutput < IO
        @buffer : IO::Memory? = nil
        @decided = false
        @wrote = false
        @closed = false

        def initialize(@context : HTTP::Server::Context, @response : HTTP::Server::Response, @inner : IO)
        end

        def buffered : IO::Memory?
          @buffer
        end

        # True when bytes were already sent to the wrapped output.
        def wrote_through? : Bool
          @decided && @buffer.nil? && @wrote
        end

        def read(slice : Bytes) : Int32
          raise IO::Error.new("response body is write-only")
        end

        def write(slice : Bytes) : Nil
          return if slice.empty?
          decide
          if buffer = @buffer
            buffer.write(slice)
          else
            @wrote = true
            @inner.write(slice)
          end
        end

        def flush : Nil
          @inner.flush unless @buffer
        end

        def closed? : Bool
          @closed
        end

        def close : Nil
          return if @closed
          decide
          @closed = true
          @inner.close unless @buffer
        end

        private def decide : Nil
          return if @decided
          @decided = true
          if STATUSES.includes?(@response.status_code) &&
             (@context.saci_exception || @context.saci_error_response)
            @buffer = IO::Memory.new
          end
        end
      end

      def initialize(@config : Configuration)
      end

      def enabled? : Bool
        !@config.exceptions_app.nil? || (@config.default_error_pages && (Saci.production? || Saci.staging?))
      end

      def call(context : HTTP::Server::Context) : Nil
        return call_next(context) unless enabled?

        app = @config.exceptions_app
        if app.nil?
          # Built-in production pages only; the local development error page
          # keeps precedence when detailed exceptions are enabled.
          if Saci.show_detailed_exceptions? && Middleware.local_request?(context.request) && Middleware.wants_html?(context.request)
            return call_next(context)
          end
          app = Saci::Exceptions.default_app
        end

        response = context.response
        original_output = response.output
        output = DeferredOutput.new(context, response, original_output)
        response.output = output

        downstream_exception : Exception? = nil
        begin
          call_next(context)
        rescue ex
          downstream_exception = ex
        ensure
          response.output = original_output
        end

        if exception = downstream_exception
          if output.wrote_through? && !discard_written_response(response, original_output)
            clear_error_state(context)
            return
          end
          response.status_code = 500
          context.saci_exception = exception
          clear_error_headers(response)
          begin
            app.call(context, 500, exception)
          rescue
            Saci::Exceptions.render_default(context, 500)
          ensure
            clear_error_state(context)
          end
          return
        end

        status = response.status_code
        exception = context.saci_exception
        framework_error = context.saci_error_response
        unless STATUSES.includes?(status) && (exception || framework_error)
          if buffer = output.buffered
            original_output.write(buffer.to_slice)
          end
          clear_error_state(context)
          return
        end

        if output.wrote_through? && !discard_written_response(response, original_output)
          # Headers are already on the wire (the response was streaming);
          # there is no way to replace it with an error page now.
          clear_error_state(context)
          return
        end

        clear_error_headers(response)
        begin
          app.call(context, status, exception)
        rescue
          Saci::Exceptions.render_default(context, status)
        ensure
          clear_error_state(context)
        end
      end

      private def clear_error_state(context : HTTP::Server::Context) : Nil
        context.saci_exception = nil
        context.saci_error_response = false
      end

      private def clear_error_headers(response : HTTP::Server::Response) : Nil
        response.headers.delete("Content-Encoding")
        response.headers.delete("Content-Length")
        response.headers.delete("ETag")
        response.headers.delete("Last-Modified")
      end

      # Discards a partially written body that is still buffered by the
      # server response so the error page can replace it. Returns false when
      # headers have already been flushed to the client.
      private def discard_written_response(response : HTTP::Server::Response, original_output : IO) : Bool
        return false if response.@wrote_headers || original_output.closed?

        headers = response.headers.dup
        cookies = response.@cookies
        response.reset
        if cookies
          target = response.cookies
          cookies.each { |cookie| target << cookie }
        end
        response.output = original_output
        headers.each do |name, values|
          values.each { |value| response.headers.add(name, value) }
        end
        true
      end
    end
  end
end
