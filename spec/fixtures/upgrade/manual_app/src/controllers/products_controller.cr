class ProductsController < Saci::Controller
  def show
    product = Product.find(1)
    @price = product.read_attribute("price")
    @title = product.read_attribute("title")
    @plucked = Product.pluck(:price)
    @names = Product.pluck(:title)
    @change = product.changes["price"]
    @was = product.price_was
    @raw_was = product.attribute_was("price")
    @typed_change = product.price_change
  end
end
