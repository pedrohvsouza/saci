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
    @@mutex = Mutex.new

    def self.around(hook : Hook) : Hook
      @@mutex.synchronize { @@hooks << hook }
      hook
    end

    def self.remove(hook : Hook) : Nil
      @@mutex.synchronize { @@hooks.delete(hook) }
    end

    def self.clear! : Nil
      @@mutex.synchronize { @@hooks.clear }
    end

    def self.hooks? : Bool
      @@mutex.synchronize { !@@hooks.empty? }
    end

    def self.run(kind : Symbol, name : String, &work : -> Nil) : Nil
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
  end

  def self.around_unit_of_work(&block : Symbol, String, Proc(Nil) -> Nil) : UnitOfWork::Hook
    UnitOfWork.around(block)
  end
end
