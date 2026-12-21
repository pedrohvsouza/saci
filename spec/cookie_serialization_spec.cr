require "spec"
require "../src/saci"

describe "Saci::Cookies JSON serialization" do
  it "encodes like to_json and round-trips" do
    ["plain", "", "a b", "quote\"d", "back\\slash", "tab\tx", "del\u007fx", "ção", "</script>", "\u2028"].each do |value|
      encoded = Saci::Cookies.serialize(value, :json)
      encoded.should eq(value.to_json)
      Saci::Cookies.deserialize(encoded, :json).should eq(value)
    end
  end
end
