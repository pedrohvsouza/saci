class Photo < ApplicationRecord
  column id : Int64, primary: true
  column title : String

  has_one_attached :image
end
