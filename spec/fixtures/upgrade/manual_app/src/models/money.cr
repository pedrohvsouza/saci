record Money, cents : Int64

class MoneyType < Saci::Record::Type(Money)
  def db_type(adapter : Saci::Record::Adapter) : String
    adapter == :postgres ? "BIGINT" : "INTEGER"
  end

  def to_db(value : Money, adapter : Saci::Record::Adapter) : Saci::Record::Value
    value.cents
  end

  def from_db(raw : Saci::Record::Value) : Money?
    Saci::Record.to_i64(raw).try { |cents| Money.new(cents) }
  end

  def read_value(rs : DB::ResultSet, adapter : Saci::Record::Adapter) : Saci::Record::Value
    Saci::Record.wrap_custom(read(rs, adapter), self)
  end

  def cast_value(raw : Saci::Record::Value) : Saci::Record::Value
    raw
  end
end

class LegacyValue < Saci::Record::CustomValue
  def to_db(adapter : Saci::Record::Adapter) : Saci::Record::Value
    nil
  end

  def as_json : JSON::Any
    JSON::Any.new(nil)
  end
end

Saci::Record.register_type(Money, MoneyType.new)

class Product < Saci::Record::Base
  table "products"
  column id : Int64, primary: true
  column title : String
  column price : Money
end
