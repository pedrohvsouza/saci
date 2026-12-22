require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/cli"
require "./support/spec_tmp"

private def with_vite_app_env(value : String?, &)
  previous = ENV["APP_ENV"]?
  if value
    ENV["APP_ENV"] = value
  else
    ENV.delete("APP_ENV")
  end
  begin
    yield
  ensure
    if previous
      ENV["APP_ENV"] = previous
    else
      ENV.delete("APP_ENV")
    end
  end
end

private def with_vite_csp(server : String?, auto : Bool? = nil, &)
  previous_server = Saci::Vite.dev_server
  previous_auto = Saci::Vite.csp_auto
  Saci::Vite.dev_server = server
  Saci::Vite.csp_auto = auto
  begin
    yield
  ensure
    Saci::Vite.dev_server = previous_server
    Saci::Vite.csp_auto = previous_auto
  end
end

private def vite_csp_directive(header : String, name : String) : String?
  header.split(';').each do |part|
    tokens = part.strip.split(/\s+/).reject(&.empty?)
    return tokens[1..].join(" ") if tokens.first?.try(&.downcase) == name
  end
  nil
end

class ViteCspController < Saci::Controller
  def index
    render html: "<p>ok</p>"
  end
end

class ViteCspCustomController < Saci::Controller
  csp "default-src 'self'; style-src 'self' https://fonts.googleapis.com; script-src 'self' 'nonce'"

  def index
    render html: "<p>custom</p>"
  end
end

class ViteCspManualController < Saci::Controller
  def index
    response.headers["Content-Security-Policy"] = "default-src 'self'; style-src 'self'"
    render html: "<p>manual</p>"
  end
end

private def vite_csp_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/vite-csp", ViteCspController, :index
    r.get "/vite-csp/custom", ViteCspCustomController, :index
    r.get "/vite-csp/manual", ViteCspManualController, :index
  end
end

describe "Vite development CSP" do
  after_each do
    Saci::SecureHeaders.reset!
    Saci::Vite.csp_auto = nil
    Saci::Vite.dev_server = nil
  end

  it "adds the dev server origin and websocket origin in development" do
    with_vite_app_env("development") do
      with_vite_csp("http://localhost:5173/") do
        Saci::TestSession.serve(vite_csp_router) do |app|
          header = app.get("/vite-csp").headers["Content-Security-Policy"]
          vite_csp_directive(header, "script-src").not_nil!.should contain("http://localhost:5173")
          vite_csp_directive(header, "connect-src").not_nil!.should contain("http://localhost:5173")
          vite_csp_directive(header, "connect-src").not_nil!.should contain("ws://localhost:5173")
          vite_csp_directive(header, "style-src").should be_nil
          vite_csp_directive(header, "default-src").not_nil!.should contain("http://localhost:5173")
          vite_csp_directive(header, "connect-src").not_nil!.should_not contain("ws://localhost:5173/")
        end
      end
    end
  end

  it "leaves the default policy alone without a dev server" do
    with_vite_app_env("development") do
      with_vite_csp(nil) do
        Saci::TestSession.serve(vite_csp_router) do |app|
          app.get("/vite-csp").headers["Content-Security-Policy"].should eq("default-src 'self'")
        end
      end
    end
  end

  it "preserves custom style-src, nonce interpolation and existing sources" do
    with_vite_app_env("development") do
      with_vite_csp("http://localhost:5173") do
        Saci::TestSession.serve(vite_csp_router) do |app|
          header = app.get("/vite-csp/custom").headers["Content-Security-Policy"]
          header.should match(/'nonce-[A-Za-z0-9_-]+'/)
          style = vite_csp_directive(header, "style-src").not_nil!
          style.should contain("https://fonts.googleapis.com")
          style.should contain("http://localhost:5173")
          script = vite_csp_directive(header, "script-src").not_nil!
          script.should match(/'nonce-[A-Za-z0-9_-]+'/)
          script.should contain("http://localhost:5173")
          connect = vite_csp_directive(header, "connect-src").not_nil!
          connect.should contain("'self'")
          connect.should contain("http://localhost:5173")
          connect.should contain("ws://localhost:5173")
        end
      end
    end
  end

  it "patches directly assigned action policies too" do
    with_vite_app_env("development") do
      with_vite_csp("http://localhost:5173") do
        Saci::TestSession.serve(vite_csp_router) do |app|
          header = app.get("/vite-csp/manual").headers["Content-Security-Policy"]
          vite_csp_directive(header, "style-src").not_nil!.should contain("http://localhost:5173")
          vite_csp_directive(header, "script-src").not_nil!.should contain("http://localhost:5173")
          vite_csp_directive(header, "connect-src").not_nil!.should contain("ws://localhost:5173")
        end
      end
    end
  end

  it "uses wss for an https dev server" do
    with_vite_app_env("development") do
      with_vite_csp("https://vite.test:8443/islands/") do
        Saci::TestSession.serve(vite_csp_router) do |app|
          header = app.get("/vite-csp").headers["Content-Security-Policy"]
          header.should contain("https://vite.test:8443")
          header.should contain("wss://vite.test:8443")
          header.should_not contain("ws://vite.test:8443")
        end
      end
    end
  end

  it "is disabled in production and test unless explicitly enabled" do
    with_vite_app_env("production") do
      with_vite_csp("http://localhost:5173") do
        Saci::TestSession.serve(vite_csp_router) do |app|
          app.get("/vite-csp").headers["Content-Security-Policy"].should eq("default-src 'self'")
        end
      end
    end
    with_vite_app_env("test") do
      with_vite_csp("http://localhost:5173") do
        Saci::TestSession.serve(vite_csp_router) do |app|
          app.get("/vite-csp").headers["Content-Security-Policy"].should eq("default-src 'self'")
        end
        with_vite_csp("http://localhost:5173", auto: true) do
          Saci::TestSession.serve(vite_csp_router) do |app|
            app.get("/vite-csp").headers["Content-Security-Policy"].should contain("http://localhost:5173")
          end
        end
      end
    end
  end

  it "can be opted out in development" do
    with_vite_app_env("development") do
      with_vite_csp("http://localhost:5173", auto: false) do
        Saci::TestSession.serve(vite_csp_router) do |app|
          app.get("/vite-csp").headers["Content-Security-Policy"].should eq("default-src 'self'")
        end
      end
    end
  end

  it "extracts origins without path or trailing slash" do
    Saci::Vite.dev_origin("http://localhost:5173/islands/").should eq("http://localhost:5173")
    Saci::Vite.dev_origin("https://example.test:443/").should eq("https://example.test")
    Saci::Vite.dev_origin("localhost:4000").should eq("http://localhost:4000")
    Saci::Vite.dev_ws_origin("https://example.test:8443").should eq("wss://example.test:8443")
    Saci::Vite.dev_ws_origin("http://localhost:5173").should eq("ws://localhost:5173")
  end
end

private def with_vite_fake_bins(& : String, String, String ->) : Nil
  root = File.join(SPEC_TMP, "vite-dev-#{Random.rand(1_000_000)}")
  bin = File.join(root, "bin")
  Dir.mkdir_p(bin)
  npm = File.join(bin, "npm")
  crystal = File.join(bin, "crystal")
  previous_path = ENV["PATH"]?
  previous_no_lld = ENV["SACI_NO_LLD"]?
  previous_spinner = ENV["SACI_SPINNER"]?
  previous_cache = ENV["SACI_BUILD_CACHE"]?
  ENV["PATH"] = "#{bin}:#{previous_path}"
  ENV["SACI_NO_LLD"] = "1"
  ENV["SACI_SPINNER"] = "0"
  ENV["SACI_BUILD_CACHE"] = "0"
  begin
    yield root, npm, crystal
  ensure
    previous_path ? (ENV["PATH"] = previous_path) : ENV.delete("PATH")
    previous_no_lld ? (ENV["SACI_NO_LLD"] = previous_no_lld) : ENV.delete("SACI_NO_LLD")
    previous_spinner ? (ENV["SACI_SPINNER"] = previous_spinner) : ENV.delete("SACI_SPINNER")
    previous_cache ? (ENV["SACI_BUILD_CACHE"] = previous_cache) : ENV.delete("SACI_BUILD_CACHE")
    FileUtils.rm_rf(root)
  end
end

private def write_vite_fake_npm(path : String, log : String, stopped : String) : Nil
  File.write(path, <<-SH)
    #!/bin/sh
    echo "$@" >> "#{log}"
    if [ "$1" = "run" ] && [ "$2" = "dev" ]; then
      trap 'touch "#{stopped}"; exit 0' TERM
      echo "  VITE v8.4.1  ready in 50 ms"
      echo "  ➜  Local:   http://localhost:5173/"
      while :; do /bin/sleep 0.05; done
    fi
    exit 0
    SH
  File.chmod(path, 0o755)
end

describe Saci::CLI::Frontend do
  it "parses the dev server URL from Vite output lines" do
    Saci::CLI::Frontend.parse_dev_url("  VITE v8.4.1  ready in 123 ms").should be_nil
    Saci::CLI::Frontend.parse_dev_url("  ➜  Local:   http://localhost:5173/").should eq("http://localhost:5173")
    Saci::CLI::Frontend.parse_dev_url("  ➜  Local:   \e[36mhttp://localhost:5173/islands/\e[39m").should eq("http://localhost:5173")
    Saci::CLI::Frontend.parse_dev_url("  ➜  Network: https://dev.example.test:8443/").should eq("https://dev.example.test:8443")
    Saci::CLI::Frontend.parse_dev_url("  ➜  Local: http://[::1]:5173/").should eq("http://[::1]:5173")
    Saci::CLI::Frontend.detect_dev_url("ready on http://127.0.0.1:4000/app/").should eq("http://127.0.0.1:4000")
  end

  it "detects dev scripts and starts/stops the dev server" do
    with_vite_fake_bins do |root, npm, _|
      dir = File.join(root, "frontend")
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "package.json"), %({"scripts": {"dev": "vite"}}))
      log = File.join(root, "npm.log")
      stopped = File.join(root, "stopped")
      write_vite_fake_npm(npm, log, stopped)

      Saci::CLI::Frontend.dev?(dir).should be_true
      server = Saci::CLI::Frontend.spawn_dev(dir, output: IO::Memory.new, url_timeout: 2.0).not_nil!
      server.url.should eq("http://localhost:5173")
      File.read(log).lines.should eq(["install", "run dev"])
      server.process.terminated?.should be_false

      server.stop
      File.exists?(stopped).should be_true
      server.process.terminated?.should be_true
    end
  end

  it "falls back to the configured port and passes it when not the default" do
    with_vite_fake_bins do |root, npm, _|
      dir = File.join(root, "frontend")
      Dir.mkdir_p(File.join(dir, "node_modules"))
      File.write(File.join(dir, "package.json"), %({"scripts": {"dev": "vite"}}))
      log = File.join(root, "npm.log")
      stopped = File.join(root, "stopped")
      File.write(npm, <<-SH)
        #!/bin/sh
        echo "$@" >> "#{log}"
        if [ "$1" = "run" ]; then
          trap 'touch "#{stopped}"; exit 0' TERM
          while :; do /bin/sleep 0.05; done
        fi
        exit 0
        SH
      File.chmod(npm, 0o755)

      server = Saci::CLI::Frontend.spawn_dev(dir, port: 5180, output: IO::Memory.new, url_timeout: 0.1).not_nil!
      server.url.should eq("http://localhost:5180")
      File.read(log).strip.should eq("run dev -- --port 5180")
      server.stop
      File.exists?(stopped).should be_true
    end
  end

  it "returns nil and does not run npm without a dev script" do
    with_vite_fake_bins do |root, npm, _|
      dir = File.join(root, "frontend")
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "package.json"), %({"scripts": {"build": "vite build"}}))
      log = File.join(root, "npm.log")
      File.write(npm, "#!/bin/sh\necho \"$@\" >> \"#{log}\"\nexit 0\n")
      File.chmod(npm, 0o755)

      Saci::CLI::Frontend.dev?(dir).should be_false
      Saci::CLI::Frontend.spawn_dev(dir, output: IO::Memory.new).should be_nil
      File.exists?(log).should be_false
    end
  end
end

describe Saci::CLI::Serve do
  it "parses vite options" do
    opts = Saci::CLI::Serve.parse([] of String)
    opts[:vite].should be_false
    opts[:no_vite].should be_false
    opts[:vite_port].should eq(5173)

    opts = Saci::CLI::Serve.parse(["--vite"])
    opts[:vite].should be_true

    opts = Saci::CLI::Serve.parse(["--watch", "--vite", "--vite-port=5180"])
    opts[:watch].should be_true
    opts[:vite].should be_true
    opts[:vite_port].should eq(5180)

    opts = Saci::CLI::Serve.parse(["--vite-port", "5190", "--no-vite"])
    opts[:vite_port].should eq(5190)
    opts[:no_vite].should be_true

    expect_raises(Saci::CLI::Error) { Saci::CLI::Serve.parse(["--vite-port", "no"]) }
    expect_raises(Saci::CLI::Error) { Saci::CLI::Serve.parse(["--vite-port"]) }
    Saci::CLI.help_text("serve").should contain("--vite")
  end

  it "starts Vite for --vite and automatically for --watch with a dev script" do
    with_vite_fake_bins do |root, npm, _|
      app = File.join(root, "app")
      frontend = File.join(app, "frontend")
      Dir.mkdir_p(frontend)
      File.write(File.join(frontend, "package.json"), %({"scripts": {"dev": "vite", "watch": "vite build --watch"}}))
      log = File.join(root, "npm.log")
      stopped = File.join(root, "stopped")
      write_vite_fake_npm(npm, log, stopped)

      Dir.cd(app) do
        output = IO::Memory.new
        server = Saci::CLI::Serve.start_vite_if_requested(Saci::CLI::Serve.parse(["--vite"]), output).not_nil!
        server.url.should eq("http://localhost:5173")

        auto = Saci::CLI::Serve.start_vite_if_requested(Saci::CLI::Serve.parse(["--watch"]), IO::Memory.new).not_nil!
        auto.url.should eq("http://localhost:5173")
        Saci::CLI::Serve.start_vite_if_requested(Saci::CLI::Serve.parse(["--watch", "--no-vite"]), IO::Memory.new).should be_nil
        output.to_s.should contain("npm run dev")
        server.stop
        auto.stop
      end
    end
  end

  it "prints a fallback message when frontend has no dev script" do
    with_vite_fake_bins do |root, npm, _|
      app = File.join(root, "app")
      Dir.mkdir_p(File.join(app, "frontend"))
      File.write(File.join(app, "frontend", "package.json"), %({"scripts": {"build": "vite build"}}))
      output = IO::Memory.new
      Dir.cd(app) do
        Saci::CLI::Serve.start_vite_if_requested(Saci::CLI::Serve.parse(["--vite"]), output).should be_nil
      end
      output.to_s.should contain("no \"dev\" script")
      output.to_s.should contain("falling back")
    end
  end

  it "exports the dev server URL to the app and stops Vite when the app exits" do
    with_vite_fake_bins do |root, npm, crystal|
      app = File.join(root, "app")
      Dir.mkdir_p(File.join(app, "src"))
      Dir.mkdir_p(File.join(app, "frontend", "node_modules"))
      File.write(File.join(app, "shard.yml"), "name: vite_serve\n")
      File.write(File.join(app, "src", "vite_serve.cr"), "puts 1\n")
      File.write(File.join(app, "frontend", "package.json"), %({"scripts": {"dev": "vite"}}))
      log = File.join(root, "npm.log")
      stopped = File.join(root, "stopped")
      env_file = File.join(root, "app-env")
      write_vite_fake_npm(npm, log, stopped)
      File.write(crystal, <<-SH)
        #!/bin/sh
        out=""
        while [ $# -gt 0 ]; do
          if [ "$1" = "-o" ]; then shift; out="$1"; fi
          shift
        done
        if [ -n "$out" ]; then
          cat > "$out" <<EOF
        #!/bin/sh
        echo "\\$SACI_VITE_DEV_SERVER" > "#{env_file}"
        exit 0
        EOF
          chmod +x "$out"
        fi
        exit 0
        SH
      File.chmod(crystal, 0o755)

      Dir.cd(app) do
        Saci::CLI::Serve.run(["--vite", "--port", "0"]).should eq(0)
      end
      File.read(env_file).strip.should eq("http://localhost:5173")
      File.exists?(stopped).should be_true
    end
  end
end
