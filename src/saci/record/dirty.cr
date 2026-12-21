module Saci
  module Record
    # ActiveModel::Dirty-compatible change tracking for `Record::Base`
    # (G10). Reopened from `base.cr` so the core class stays readable.
    #
    # Snapshot model:
    # * `@__saci_dirty_original` holds the values at load/create/save time.
    # * `@__saci_dirty_changes` holds `{old, new}` for attributes differing
    #   from that snapshot.
    # * `@__saci_previous_changes` holds what the last successful save
    #   persisted; it survives until the next save and is cleared by
    #   `reload` (Rails semantics).
    #
    # Dirty maps are allocated lazily: a freshly loaded record starts with
    # none, and a missing original snapshot entry falls back to the current
    # attribute value (equal until the first write).
    #
    # Failed validations/saves leave both maps untouched (no commit).
    class Base
      # Value at the last load/create/save per column.
      @__saci_dirty_original : Hash(String, Value)? = nil

      # Current changes: name => [old, new].
      @__saci_dirty_changes : Hash(String, Array(Value))? = nil

      # Changes committed by the last successful save.
      @__saci_previous_changes : Hash(String, Array(Value))? = nil

      # Whether `updated_at` was explicitly written since the last load/save.
      # Used by G299 to decide whether it may be auto-bumped on update.
      @__saci_assigned_updated_at : Bool = false

      # `previously_new_record?` state (true after a create, until reload
      # or the next save).
      @__saci_previously_new_record : Bool = false

      # While a row is being decoded, attribute writes skip change tracking
      # and `__saci_mark_persisted!` resets the record afterwards.
      @__saci_loading : Bool = false

      def __saci_begin_load! : Nil
        @__saci_loading = true
      end

      def changed? : Bool
        if changes = @__saci_dirty_changes
          !changes.empty?
        else
          false
        end
      end

      def changed : Array(String)
        @__saci_dirty_changes.try(&.keys) || [] of String
      end

      # Old value per changed attribute (`{"title" => "old"}`).
      def changed_attributes : Hash(String, Value)
        h = {} of String => Value
        if changes = @__saci_dirty_changes
          changes.each { |name, pair| h[name] = pair[0] }
        end
        h
      end

      # `{name => [old, new]}` for the current (unsaved) changes.
      def changes : Hash(String, Array(Value))
        __saci_changes_snapshot
      end

      # Same as `changes` (Rails alias).
      def changes_to_save : Hash(String, Array(Value))
        changes
      end

      def has_changes_to_save? : Bool
        changed?
      end

      # `{name => [old, new]}` persisted by the last successful save.
      def previous_changes : Hash(String, Array(Value))
        h = {} of String => Array(Value)
        if previous = @__saci_previous_changes
          previous.each { |name, pair| h[name] = pair.dup }
        end
        h
      end

      def saved_changes : Hash(String, Array(Value))
        previous_changes
      end

      def saved_changes? : Bool
        if previous = @__saci_previous_changes
          !previous.empty?
        else
          false
        end
      end

      # Value of `name` before the last save (falls back to the current
      # value when the attribute was not part of `previous_changes`).
      def attribute_before_last_save(name : String | Symbol) : Value
        __saci_attribute_previously_was(name.to_s)
      end

      # Rails `attribute_was` / `attribute_previously_was` aliases.
      def attribute_was(name : String | Symbol) : Value
        __saci_attribute_was(name.to_s)
      end

      def attribute_previously_was(name : String | Symbol) : Value
        __saci_attribute_previously_was(name.to_s)
      end

      # `true` when the record was created by the last save (Rails 7).
      def previously_new_record? : Bool
        @__saci_previously_new_record
      end

      # `true` when the record existed before the last save (updated, not
      # created) and is still persisted.
      def previously_persisted? : Bool
        persisted? && !@__saci_previously_new_record
      end

      def __saci_attribute_changed?(name : String) : Bool
        @__saci_dirty_changes.try(&.has_key?(name)) || false
      end

      def __saci_attribute_change(name : String) : Array(Value)?
        if changes = @__saci_dirty_changes
          if pair = changes[name]?
            return pair.dup
          end
        end
        nil
      end

      def __saci_attribute_was(name : String) : Value
        if changes = @__saci_dirty_changes
          if pair = changes[name]?
            return pair[0]
          end
        end
        if original = @__saci_dirty_original
          return original[name] if original.has_key?(name)
        end
        __saci_get_attr(name)
      end

      def __saci_attribute_previously_was(name : String) : Value
        if previous = @__saci_previous_changes
          if pair = previous[name]?
            return pair[0]
          end
        end
        __saci_get_attr(name)
      end

      def __saci_saved_change_to(name : String) : Array(Value)?
        if previous = @__saci_previous_changes
          return previous[name]?.try(&.dup)
        end
        nil
      end

      def __saci_saved_change_to?(name : String) : Bool
        if previous = @__saci_previous_changes
          previous.has_key?(name)
        else
          false
        end
      end

      def __saci_will_save_change_to?(name : String) : Bool
        __saci_attribute_changed?(name)
      end

      # Called by every column setter (and `__saci_set_attr`).
      def __saci_track_write(name : String, old_value : Value, new_value : Value) : Nil
        return if @__saci_loading
        @__saci_assigned_updated_at = true if name == "updated_at"
        original = (@__saci_dirty_original ||= {} of String => Value)
        unless original.has_key?(name)
          # Defensive fallback for objects constructed outside the normal
          # initializer path: the pre-write value becomes the snapshot.
          original[name] = old_value
        end
        original_value = original[name]
        if __saci_values_equal?(original_value, new_value)
          @__saci_dirty_changes.try(&.delete(name))
        else
          changes = (@__saci_dirty_changes ||= {} of String => Array(Value))
          changes[name] = [original_value, new_value] of Value
        end
      end

      def __saci_changes_snapshot : Hash(String, Array(Value))
        h = {} of String => Array(Value)
        if changes = @__saci_dirty_changes
          changes.each { |name, pair| h[name] = pair.dup }
        end
        h
      end

      def __saci_snapshot_values : Hash(String, Value)
        h = {} of String => Value
        self.class.__saci_column_names.each do |(name, _)|
          h[name] = __saci_get_attr(name)
        end
        h
      end

      def __saci_snapshot_values_array : Array(Value)
        cols = self.class.__saci_column_names
        values = Array(Value).new(cols.size)
        cols.each { |(name, _)| values << __saci_get_attr(name) }
        values
      end

      def __saci_changes_reference : Hash(String, Array(Value))?
        if changes = @__saci_dirty_changes
          changes.empty? ? nil : changes.dup
        end
      end

      # Clears dirty state and `previous_changes`.
      # Called after load, `reload`, and from the constructors (with
      # defaults applied, before mass assignment).
      def __saci_dirty_reset! : Nil
        @__saci_dirty_original = nil
        @__saci_dirty_changes = nil
        @__saci_previous_changes = nil
        @__saci_assigned_updated_at = false
        @__saci_previously_new_record = false
        @__saci_loading = false
      end

      # Commits dirty state after a successful insert/update. `pre_values`
      # is a full snapshot taken just before the SQL write; `pre_changes`
      # is the dirty map at the same point (so pre-save mutations are
      # included). Values changed by the database (autoincrement id,
      # timestamps) are added from the diff.
      def __saci_dirty_commit!(pre_values : Array(Value), pre_changes : Hash(String, Array(Value))?, was_new : Bool) : Nil
        previous = pre_changes
        self.class.__saci_column_names.each_with_index do |(name, _), i|
          old = pre_values[i]
          new = __saci_get_attr(name)
          unless __saci_values_equal?(old, new)
            prev = (previous ||= {} of String => Array(Value))
            prev[name] = [old, new] of Value unless prev.has_key?(name)
          end
        end
        @__saci_previous_changes = previous
        @__saci_dirty_original = nil
        @__saci_dirty_changes = nil
        @__saci_assigned_updated_at = false
        @__saci_previously_new_record = was_new
      end

      # Direct writes (`update_column`, `update_columns`, `touch`) leave
      # the in-memory value and the database in sync.
      def __saci_mark_attribute_clean(name : String) : Nil
        original = (@__saci_dirty_original ||= {} of String => Value)
        original[name] = __saci_get_attr(name)
        @__saci_dirty_changes.try(&.delete(name))
        @__saci_assigned_updated_at = false if name == "updated_at"
      end

      private def __saci_values_equal?(a : Value, b : Value) : Bool
        return true if a.nil? && b.nil?
        return false if a.nil? || b.nil?
        a == b
      end
    end
  end
end
