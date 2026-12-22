class Photo < ApplicationRecord
  column id : Int64, primary: true

  has_one_attached :image
end
