require "file_utils"
require "../config_file"

module Saci
  module Record
    # How the app connects its databases, for the CLI runners (`saci
    # runner`, `console`, `task`, `initializers`, `db:seed`,
    # `db:seed:replant`). Apps that connect through their own code instead
    # of `config/database.yml` / `DATABASE_URL` register it from an
    # initializer, so those runners use the same databases as the app:
    #
    # ```
    # # config/initializers/databases.cr
    # require "../databases"
    # Saci::Record.connect_with { |env| MyApp::Databases.connect!(env) }
    # ```
    class_property app_connector : Proc(String, Nil)? = nil

    def self.connect_with(&block : String ->) : Nil
      self.app_connector = block
    end

    @@pending_app_connection : {String, String}? = nil
    @@pending_app_connection_flag = Atomic(Bool).new(false)
    @@pending_app_connection_mutex = Mutex.new(:reentrant)

    # Connects the app's databases for `env`. A registered `connect_with`
    # block runs now. Otherwise the connection is deferred to the first
    # database lookup (`connection`, `database`, `configuration_names`):
    # it then runs a `connect_with` block registered in the meantime, or
    # connects primary to `config/database.yml`, else `DATABASE_URL`, else
    # `default_url`. A script that connects primary itself first (a seed
    # file calling the app's own setup) never opens the default, so no
    # stray SQLite file is created.
    def self.connect_app(env : String, default_url : String) : Nil
      if connector = app_connector
        connector.call(env)
      else
        @@pending_app_connection_mutex.synchronize do
          @@pending_app_connection = {env, default_url}
          @@pending_app_connection_flag.set(true)
        end
      end
    end

    private def self.cancel_pending_app_connection : Nil
      return unless @@pending_app_connection_flag.get
      @@pending_app_connection_mutex.synchronize do
        @@pending_app_connection = nil
        @@pending_app_connection_flag.set(false)
      end
    end

    private def self.open_pending_app_connection : Nil
      return unless @@pending_app_connection_flag.get
      @@pending_app_connection_mutex.synchronize do
        pending = @@pending_app_connection
        @@pending_app_connection = nil
        @@pending_app_connection_flag.set(false)
        next unless pending
        env, default_url = pending
        if connector = app_connector
          connector.call(env)
        else
          url = ConfigFile.database_url(env) || ENV["DATABASE_URL"]? || default_url
          create_sqlite_parent_dir(url)
          connect(url)
        end
      end
    end

    private def self.create_sqlite_parent_dir(url : String) : Nil
      return unless adapter_for_url(url) == :sqlite
      path = (url.split("://", 2)[1]? || "").split("?", 2)[0]
      return if path.empty? || path == ":memory:"
      parent = File.dirname(path)
      FileUtils.mkdir_p(parent) unless parent == "."
    end
  end
end
