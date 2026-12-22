class CustomPin < Saci::Importmap::Pin
end

class RoutesLookup
  def self.mutate(router : Saci::Router)
    router.find("GET", "/posts").not_nil![1]["extra"] = "1"
  end
end

Saci::Cookies.serializer = :hybrid
