module Report
  def self.total_as_text
    total = Saci::Record.select_value("SELECT SUM(cents) FROM products")
    total.as(String)
  end

  def self.total_direct
    Saci::Record.select_value("SELECT SUM(cents) FROM products").as(String)
  end

  def self.total_float
    Saci::Record.select_value("SELECT SUM(cents) FROM products", as: Float64)
  end

  def self.total_typed
    value = Saci::Record.select_value("SELECT SUM(cents) FROM products")
    value.is_a?(String)
  end
end
