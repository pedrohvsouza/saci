module Saci
  # User task registry backing `lib/tasks/*.cr`.
  #
  # ```
  # # lib/tasks/reports/daily.cr
  # task "reports:daily", "Send the daily report" do
  #   puts "Sending report..."
  # end
  # ```
  #
  # There is no runtime file loading (Crystal has no runtime require/eval):
  # the CLI builds a temporary runner that requires every `lib/tasks/**/*.cr`
  # at compile time. Descriptions can also use `desc "..."` before `task`.
  module Task
    # Raised by `run` when no such task was defined/loaded.
    class NotFound < Exception
    end

    # One registered task. `block` is compiled into the runner binary.
    record Definition, name : String, description : String, block : Proc(Nil)

    @@tasks = {} of String => Definition
    @@pending_description : String = ""
    @@mutex = Mutex.new

    # Registers a task; re-defining the same name replaces it (later require
    # wins).
    def self.define(name : String, description : String = "", &block : -> Nil) : Nil
      desc = description
      if desc.empty?
        stored = @@mutex.synchronize { @@pending_description }
        desc = stored
        @@mutex.synchronize { @@pending_description = "" }
      end
      definition = Definition.new(name, desc, block)
      @@mutex.synchronize { @@tasks[name] = definition }
    end

    # Explicit variant for callers that already have a `Proc(Nil)`.
    def self.register(name : String, description : String = "", block : Proc(Nil) = -> { }) : Nil
      @@mutex.synchronize { @@tasks[name] = Definition.new(name, description, block) }
    end

    # Stores the description used by the next `task`/`define` call that
    # omits one (`desc "..." ; task "..."`).
    def self.desc(description : String) : Nil
      @@mutex.synchronize { @@pending_description = description }
    end

    def self.tasks : Array(Definition)
      @@mutex.synchronize { @@tasks.values.sort_by(&.name) }
    end

    def self.names : Array(String)
      tasks.map(&.name)
    end

    def self.find?(name : String) : Definition?
      @@mutex.synchronize { @@tasks[name]? }
    end

    # Runs a registered task. Raises `NotFound` with the available names
    # when the task was not loaded into this binary.
    def self.run(name : String) : Nil
      definition = find?(name)
      unless definition
        available = names
        hint = available.empty? ? "No tasks were loaded (expected lib/tasks/**/*.cr)." : "Available: #{available.join(", ")}."
        raise NotFound.new("Unknown task '#{name}'. #{hint}")
      end
      Saci::UnitOfWork.run(:task, name) { definition.block.call }
    end

    # Clears the registry (spec isolation).
    def self.reset! : Nil
      @@mutex.synchronize do
        @@tasks.clear
        @@pending_description = ""
      end
    end

    def self.clear! : Nil
      reset!
    end
  end
end

# Top-level DSL used by `lib/tasks/**/*.cr`: private Object methods so task
# files can call them without a namespace.
def task(name : String, description : String = "", &block : -> Nil) : Nil
  Saci::Task.define(name, description, &block)
end

def desc(description : String) : Nil
  Saci::Task.desc(description)
end
