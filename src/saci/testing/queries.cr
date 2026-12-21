class Fiber
  @__saci_query_count : Int32? = nil

  @[AlwaysInline]
  def __saci_query_count : Int32?
    @__saci_query_count
  end

  @[AlwaysInline]
  def __saci_query_count=(count : Int32?) : Int32?
    @__saci_query_count = count
  end
end

module Saci
  module Testing
    # :nodoc:
    # Fiber-local SQL statement counter used by `assert_queries` /
    # `assert_no_queries`.
    #
    # Every ORM statement flows through `Record.exec_compat`,
    # `Record.query_compat` or `Record.scalar_compat`; those are wrapped
    # below (see `record_hooks.cr`) so the counter sees the same SQL a
    # driver would receive. Counter state is keyed by fiber, matching the
    # rest of Saci's per-fiber transaction handling: a query issued in a
    # spawned fiber does not pollute the example that spawned it.
    module Queries
      # Starts a fresh count for the current fiber (nesting is supported by
      # starting from zero each time; the outer count is restored below).
      def self.start : Int32
        Fiber.current.__saci_query_count = 0
      end

      def self.finish : Int32
        fiber = Fiber.current
        count = fiber.__saci_query_count || 0
        fiber.__saci_query_count = nil
        count
      end

      def self.record(sql : String) : Nil
        fiber = Fiber.current
        if count = fiber.__saci_query_count
          fiber.__saci_query_count = count + 1
        end
      end

      # Records a statement and returns whether any assertion is currently
      # counting in this fiber (lets the hot path stay cheap).
      def self.counting? : Bool
        !Fiber.current.__saci_query_count.nil?
      end

      # Runs the block with a fresh counter, returning `{value, count}`.
      def self.measure(& : -> T) : Tuple(T, Int32) forall T
        # Save and restore the outer counter so nested helper calls do not
        # steal statements from an enclosing `assert_queries`.
        fiber = Fiber.current
        previous = fiber.__saci_query_count
        fiber.__saci_query_count = 0
        begin
          value = yield
          count = fiber.__saci_query_count || 0
          {value, count}
        ensure
          fiber.__saci_query_count = previous
        end
      end

      def self.reset! : Nil
        Fiber.current.__saci_query_count = nil
      end
    end
  end
end
