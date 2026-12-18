module Saci
  module Record
    # Raised when a record marked for strict loading would load an
    # association lazily (Rails `ActiveRecord::StrictLoadingViolationError`).
    class StrictLoadingViolationError < Exception
    end

    STRICT_LOADING_MODES = {:all, :n_plus_one_only}

    # Strict mode for `records` loaded together under `mode`: `:all` stays
    # `:all`; `:n_plus_one_only` becomes `:all` when there is more than one
    # record (any lazy load there is an N+1) and stays `:n_plus_one_only`
    # for a record loaded alone, so what it loads inherits the mode.
    def self.apply_strict_loading(records : Array, mode : Symbol?) : Nil
      return unless mode
      effective = mode == :n_plus_one_only && records.size > 1 ? :all : mode
      records.each(&.strict_loading!(mode: effective))
    end

    # Marks what `owners` preloaded under `assoc` as strict when its owner is.
    def self.cascade_strict_loading(owners : Array(Base), assoc : String) : Nil
      owners.each do |owner|
        next unless mode = owner.strict_loading_mode
        case cached = owner.__saci_assoc_cache[assoc]?
        when Array(Base) then apply_strict_loading(cached, mode)
        when Base        then apply_strict_loading([cached], mode)
        end
      end
    end

    # A record `owner` loaded lazily inherits its strict mode.
    def self.inherit_strict_loading(owner : Base, loaded : Base?) : Nil
      return unless loaded
      return unless mode = owner.strict_loading_mode
      apply_strict_loading([loaded], mode)
    end

    class Base
      @__saci_strict_loading : Symbol? = nil

      # Every instance of the model starts in strict loading mode:
      # associations must be preloaded (`includes`) or the read raises
      # `StrictLoadingViolationError`.
      #
      # ```
      # class Post < ApplicationRecord
      #   strict_loading_by_default
      # end
      # ```
      macro strict_loading_by_default
        def self.strict_loading_by_default? : Bool
          true
        end
      end

      def self.strict_loading_by_default? : Bool
        false
      end

      def self.strict_loading(value : Bool = true, mode : Symbol = :all) : Query(self)
        all.strict_loading(value, mode: mode)
      end

      def strict_loading? : Bool
        !strict_loading_mode.nil?
      end

      # `:all`, `:n_plus_one_only` or nil.
      def strict_loading_mode : Symbol?
        @__saci_strict_loading || (self.class.strict_loading_by_default? ? :all : nil)
      end

      # `mode: :n_plus_one_only` lets this record load its associations
      # but makes what it loads strict when that is more than one record.
      def strict_loading!(value : Bool = true, mode : Symbol = :all) : self
        Record.check_strict_loading_mode!(mode)
        @__saci_strict_loading = value ? mode : nil
        self
      end

      def __saci_check_strict_loading!(assoc : String) : Nil
        return unless strict_loading_mode == :all
        raise StrictLoadingViolationError.new("#{self.class.name} is marked for strict loading. The #{assoc} association cannot be lazily loaded.")
      end
    end

    def self.check_strict_loading_mode!(mode : Symbol) : Nil
      return if STRICT_LOADING_MODES.includes?(mode)
      raise ArgumentError.new("strict loading mode must be :all or :n_plus_one_only (got #{mode.inspect})")
    end
  end
end
