module Saci
  # One around hook for every unit of work the framework runs: HTTP
  # requests (`:request`), jobs (`:job`), Cable channel subscriptions and
  # messages (`:channel`) and tasks (`:task`). Tools that need a session
  # per unit (query tracking, N+1 detection) register here once.
  #
  # ```
  # Saci.around_unit_of_work do |kind, name, work|
  #   started = Time.instant
  #   work.call
  #   Log.info { "#{kind} #{name} took #{Time.instant - started}" }
  # end
  # ```
  #
  # Hooks run outermost first, in registration order, and must call `work`
  # exactly once.
  module UnitOfWork
    alias Hook = Proc(Symbol, String, Proc(Nil), Nil)

    @@hooks = [] of Hook
    @@hooks_count = Atomic(Int32).new(0)
    @@mutex = Mutex.new

    def self.around(hook : Hook) : Hook
      @@mutex.synchronize do
        @@hooks << hook
        @@hooks_count.set(@@hooks.size)
      end
      hook
    end

    def self.remove(hook : Hook) : Nil
      @@mutex.synchronize do
        before = @@hooks.size
        @@hooks.delete(hook)
        @@hooks_count.set(@@hooks.size) if @@hooks.size != before
      end
    end

    def self.clear! : Nil
      @@mutex.synchronize do
        @@hooks.clear
        @@hooks_count.set(0)
      end
    end

    def self.hooks? : Bool
      @@mutex.synchronize { !@@hooks.empty? }
    end

    def self.active? : Bool
      @@hooks_count.get > 0
    end

    def self.run(kind : Symbol, name : String, &work : -> Nil) : Nil
      return work.call unless active?
      hooks = @@mutex.synchronize { @@hooks.dup }
      if hooks.empty?
        work.call
        return
      end
      chain = hooks.reverse.reduce(work) do |inner, hook|
        -> { hook.call(kind, name, inner); nil }
      end
      chain.call
    end

    # Controller request variant: builds `"Controller#action"` only when a
    # hook is registered (the common no-hook path allocates nothing).
    def self.run_request(controller_name : String, action : Symbol, &work : -> Nil) : Nil
      return work.call unless active?
      run(:request, "#{controller_name}##{action}") { work.call }
    end
  end

  def self.around_unit_of_work(&block : Symbol, String, Proc(Nil) -> Nil) : UnitOfWork::Hook
    UnitOfWork.around(block)
  end
end
