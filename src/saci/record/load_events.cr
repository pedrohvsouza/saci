module Saci::Record
  # Receives association load events. Subclass it and register with
  # `Saci::Record.add_load_listener`; every method defaults to a no-op.
  # With no listener registered, each event costs one Bool check.
  #
  # Events run in the fiber that loads the records.
  abstract class LoadListener
    # A query materialized `records` of `klass` (any size).
    def records_loaded(klass : Base.class, records : Array(Base)) : Nil
    end

    # `owner.assoc` was not cached and is about to run SQL. For `has_many`
    # this fires when the association's query is materialized, not when
    # the reader returns it.
    def lazy_load(owner : Base, assoc : String) : Nil
    end

    # `owner.assoc.size` (or `empty?`/`any?`) is about to run SQL: the
    # association is not loaded and has no counter cache.
    def lazy_count(owner : Base, assoc : String) : Nil
    end

    # `includes` loaded `assoc` for `owners`.
    def preloaded(klass : Base.class, owners : Array(Base), assoc : String) : Nil
    end

    # `owner.assoc` was served from the association cache.
    def preloaded_read(owner : Base, assoc : String) : Nil
    end
  end

  @@load_listeners = [] of LoadListener
  @@load_listeners_mutex = Mutex.new
  @@load_events = false

  def self.add_load_listener(listener : LoadListener) : LoadListener
    @@load_listeners_mutex.synchronize do
      @@load_listeners << listener unless @@load_listeners.includes?(listener)
      @@load_events = true
    end
    listener
  end

  def self.remove_load_listener(listener : LoadListener) : Nil
    @@load_listeners_mutex.synchronize do
      @@load_listeners.delete(listener)
      @@load_events = !@@load_listeners.empty?
    end
  end

  def self.load_events? : Bool
    @@load_events
  end

  private def self.load_listeners : Array(LoadListener)
    @@load_listeners_mutex.synchronize { @@load_listeners.dup }
  end

  def self.notify_records_loaded(klass : Base.class, records : Array) : Nil
    return unless @@load_events
    list = records.map(&.as(Base))
    load_listeners.each(&.records_loaded(klass, list))
  end

  def self.notify_lazy_load(owner : Base, assoc : String) : Nil
    owner.__saci_check_strict_loading!(assoc)
    return unless @@load_events
    load_listeners.each(&.lazy_load(owner, assoc))
  end

  def self.notify_lazy_count(owner : Base, assoc : String) : Nil
    return unless @@load_events
    load_listeners.each(&.lazy_count(owner, assoc))
  end

  def self.notify_preloaded(klass : Base.class, owners : Array(Base), assoc : String) : Nil
    return unless @@load_events
    load_listeners.each(&.preloaded(klass, owners, assoc))
  end

  def self.notify_preloaded_read(owner : Base, assoc : String) : Nil
    return unless @@load_events
    load_listeners.each(&.preloaded_read(owner, assoc))
  end
end
