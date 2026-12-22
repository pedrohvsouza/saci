module Saci::Record
  @@inverse_names = Atomic(Hash(Tuple(String, String, String), String?)).new({} of Tuple(String, String, String) => String?)
  @@inverse_mutex = Mutex.new

  # Name of the `belongs_to` on `klass` that points back at a record of
  # `owner_table` through `fk`, or nil when there is none or the match is
  # ambiguous. Cached per (class, owner table, foreign key).
  def self.inverse_name(klass : Base.class, owner_table : String, fk : String) : String?
    key = {klass.name, owner_table, fk}
    snapshot = @@inverse_names.get(:acquire)
    return snapshot[key]? if snapshot.has_key?(key)
    found = nil
    ambiguous = false
    klass.__saci_assoc_kinds.each do |name, kind|
      next unless kind == :belongs_to
      next unless meta = klass.__saci_assoc_meta(name)
      next unless meta.foreign_key == fk
      next unless meta.kind == :belongs_to_polymorphic || meta.table == owner_table
      ambiguous = true if found
      found = name
    end
    found = nil if ambiguous
    @@inverse_mutex.synchronize do
      updated = @@inverse_names.get(:relaxed).dup
      updated[key] = found
      @@inverse_names.set(updated, :release)
    end
    found
  end

  # Fills the inverse `belongs_to` of a child loaded through `owner`'s
  # has_many/has_one (foreign key `fk`), so `post.comments.each(&.post)`
  # runs no query per comment.
  def self.set_inverse(child : Base, owner : Base, fk : String) : Nil
    return unless name = inverse_name(child.class, owner.class.table_name, fk)
    return if child.__saci_assoc_cache.has_key?(name)
    child.__saci_set_assoc(name, owner)
  end

  # Applies `set_inverse` to every child that `preload_assoc` stored under
  # `assoc_name` on `owners`, when that association is a plain
  # has_many/has_one. A preloaded `belongs_to` fills nothing on its targets:
  # the loaded batch is not the target's whole collection.
  def self.set_inverse_after_preload(klass : Base.class, owners : Array(Base), assoc_name : String) : Nil
    return unless meta = klass.__saci_assoc_meta(assoc_name)
    return unless meta.kind == :has_many || meta.kind == :has_one
    return unless fk = meta.foreign_key
    last_class = nil
    last_table = nil
    last_name = nil
    owners.each do |owner|
      owner_table = owner.class.table_name
      case cached = owner.__saci_assoc_cache[assoc_name]?
      when Array(Base)
        cached.each do |child|
          child_class = child.class
          unless child_class == last_class && owner_table == last_table
            last_class = child_class
            last_table = owner_table
            last_name = inverse_name(child_class, owner_table, fk)
          end
          if name = last_name
            unless child.__saci_assoc_cache.has_key?(name)
              child.__saci_set_assoc(name, owner)
            end
          end
        end
      when Base
        if name = inverse_name(cached.class, owner_table, fk)
          unless cached.__saci_assoc_cache.has_key?(name)
            cached.__saci_set_assoc(name, owner)
          end
        end
      end
    end
  end
end
