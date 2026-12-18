module Saci
  module Record
    # Raised when a record marked for strict loading would load an
    # association lazily (Rails `ActiveRecord::StrictLoadingViolationError`).
    class StrictLoadingViolationError < Exception
    end

    # Marks what `owners` preloaded under `assoc` as strict when its owner is.
    def self.cascade_strict_loading(owners : Array(Base), assoc : String) : Nil
      owners.each do |owner|
        next unless owner.strict_loading?
        case cached = owner.__saci_assoc_cache[assoc]?
        when Array(Base) then cached.each(&.strict_loading!)
        when Base        then cached.strict_loading!
        end
      end
    end

    class Base
      @__saci_strict_loading : Bool = false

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

      def self.strict_loading(value : Bool = true) : Query(self)
        all.strict_loading(value)
      end

      def strict_loading? : Bool
        @__saci_strict_loading || self.class.strict_loading_by_default?
      end

      def strict_loading!(value : Bool = true) : self
        @__saci_strict_loading = value
        self
      end

      def __saci_check_strict_loading!(assoc : String) : Nil
        return unless strict_loading?
        raise StrictLoadingViolationError.new("#{self.class.name} is marked for strict loading. The #{assoc} association cannot be lazily loaded.")
      end
    end
  end
end
