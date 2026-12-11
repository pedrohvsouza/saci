module Saci
  class Controller
    # Sends a Mapbox Vector Tile (`Model.to_mvt`, `Query#to_mvt` or bytes
    # read from a tile store). The body is gzipped when the client accepts
    # it (bytes that are already gzipped are sent as they are, or inflated
    # for clients that do not accept gzip). Sets `Cache-Control` (`max_age:`
    # and `public:`, or a literal `cache_control:`), a weak `ETag` and
    # answers `If-None-Match` with 304. An empty tile is sent as `204 No
    # Content` unless `empty_status:` says otherwise.
    def render_mvt(bytes : Bytes, *, max_age : Time::Span = 1.hour, public : Bool = true, cache_control : String? = nil, etag : Bool = true, empty_status : Int32 | Symbol = 204) : Nil
      response.headers["Cache-Control"] = cache_control || "#{public ? "public" : "private"}, max-age=#{max_age.total_seconds.to_i}"
      Middleware.vary(response, "Accept-Encoding")
      if bytes.empty?
        response.status_code = normalize_status(empty_status)
        response.content_type = Geo::MVT_CONTENT_TYPE
        response.content_length = 0
        @performed = true
        return
      end
      return if etag && !stale?(etag: "mvt:#{bytes.size}:#{Saci.etag_digest(String.new(bytes))}")
      body = bytes
      if Middleware::Compression.accepts_gzip?(request)
        body = Geo.gzip(bytes) unless Geo.gzipped?(bytes)
        response.headers["Content-Encoding"] = "gzip"
      elsif Geo.gzipped?(bytes)
        body = Geo.gunzip(bytes)
      end
      response.status_code = 200
      response.content_type = Geo::MVT_CONTENT_TYPE
      response.content_length = body.size
      response.write(body)
      @performed = true
    end

    # Renders GeoJSON (`application/geo+json`): a `FeatureCollection`,
    # `Feature` or `Geometry` as is, or model records as a
    # FeatureCollection (see `FeatureCollection.from_records` for
    # `geometry:`, `only:`, `except:` and `id:`).
    def render_geojson(data : Geo::FeatureCollection | Geo::Feature | Geo::Geometry, *, status : Int32 | Symbol = 200) : Nil
      respond(plain: data.to_json, content_type: Geo::GEOJSON_CONTENT_TYPE, status: normalize_status(status))
    end

    def render_geojson(records : Enumerable(T), *, geometry : Symbol | String = :geom, only : Array? = nil, except : Array? = nil, id : Bool = true, status : Int32 | Symbol = 200) : Nil forall T
      collection = Geo::FeatureCollection.from_records(records, geometry, only: only, except: except, id: id)
      render_geojson(collection, status: status)
    end
  end
end
