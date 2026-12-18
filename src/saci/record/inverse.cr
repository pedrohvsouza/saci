module Saci::Record
  @@inverse_names = {} of Tuple(String, String, String) => String?
  @@inverse_mutex = Mutex.new

  # Name of the `belongs_to` on `klass` that points back at a record of
  # `owner_table` through `fk`, or nil when there is none or the match is
  # ambiguous. Cached per (class, owner table, foreign key).
  def self.inverse_name(klass : Base.class, owner_table : String, fk : String) : String?
    key = {klass.name, owner_table, fk}
    @@inverse_mutex.synchronize do
      return @@inverse_names[key] if @@inverse_names.has_key?(key)
    end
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
    @@inverse_mutex.synchronize { @@inverse_names[key] = found }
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
  # has_many/has_one.
  def self.set_inverse_after_preload(klass : Base.class, owners : Array(Base), assoc_name : String) : Nil
    return unless meta = klass.__saci_assoc_meta(assoc_name)
    return unless meta.kind == :has_many || meta.kind == :has_one
    return unless fk = meta.foreign_key
    owners.each do |owner|
      case cached = owner.__saci_assoc_cache[assoc_name]?
      when Array(Base)
        cached.each { |child| set_inverse(child, owner, fk) }
      when Base
        set_inverse(cached, owner, fk)
      end
    end
  end
end
