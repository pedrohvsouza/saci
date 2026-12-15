require "spec"
require "file_utils"
require "../src/saci"
require "./support/spec_tmp"

class ShadowController < Saci::Controller
  def show
    render text: "route"
  end
end

describe "Saci::Middleware::Static#shadowed_routes" do
  it "lists parameterless GET routes that a public file answers first" do
    root = File.join(SPEC_TMP, "shadow-public")
    FileUtils.rm_rf(root)
    Dir.mkdir_p(File.join(root, "docs"))
    File.write(File.join(root, "robots.txt"), "User-agent: *")
    File.write(File.join(root, "index.html"), "home")
    File.write(File.join(root, "docs", "index.html"), "docs")

    router = Saci::Router.new.draw do |r|
      r.get "/robots.txt", ShadowController, :show
      r.get "/", ShadowController, :show
      r.get "/docs", ShadowController, :show
      r.get "/about", ShadowController, :show
      r.get "/:slug", ShadowController, :show
      r.post "/robots.txt", ShadowController, :show
    end

    config = Saci::Configuration.new
    config.public_file_server.root = root
    shadowed = Saci::Application.new(router, config).shadowed_routes
    shadowed.should contain({"/robots.txt", File.join(root, "robots.txt")})
    shadowed.should contain({"/", File.join(root, "index.html")})
    shadowed.should contain({"/docs", File.join(root, "docs", "index.html")})
    shadowed.size.should eq(3)

    config.public_file_server.enabled = false
    Saci::Application.new(router, config).shadowed_routes.should be_empty
  ensure
    FileUtils.rm_rf(root.not_nil!) if root
  end
end
