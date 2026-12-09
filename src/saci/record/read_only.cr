module Saci
  module Record
    # Raised when a read-only record (a `read_only` model, or one loaded
    # through `Query#readonly` / marked with `readonly!`) is saved,
    # updated, touched or destroyed (Rails `ActiveRecord::ReadOnlyRecord`).
    class ReadOnlyRecord < Exception
    end

    class Base
      @__saci_readonly : Bool = false

      # Marks a model as read-only, typically one backed by a view or a
      # materialized view: every instance raises `ReadOnlyRecord` on
      # `save`, `update`, `update_columns`, `touch` and `destroy`. Queries,
      # `find_by_sql` and `refresh_materialized_view` work as usual.
      #
      # ```
      # class SectorIndicator < ApplicationRecord
      #   table "sector_indicators"
      #   read_only
      #   column sector_id : Int64, primary: true
      #   column enrolled : Int64
      # end
      # ```
      macro read_only
        def self.read_only? : Bool
          true
        end
      end

      def self.read_only? : Bool
        false
      end

      def readonly? : Bool
        @__saci_readonly || self.class.read_only?
      end

      def readonly! : self
        @__saci_readonly = true
        self
      end

      def __saci_check_writable! : Nil
        if readonly?
          raise ReadOnlyRecord.new("#{self.class.name} is marked as read-only")
        end
      end
    end
  end
end
