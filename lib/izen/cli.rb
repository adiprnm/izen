# frozen_string_literal: true

require "fileutils"

require_relative "database"
require_relative "cli/style"
require_relative "cli/inflector"
require_relative "cli/module_generator"
require_relative "cli/project_generator"

# Command line interface. Commands are grouped by concern.
#
#   izen new blog
#   izen dev [--port PORT]
#   izen migration migrate
#   izen migration rollback [STEP]
#   izen migration status
#   izen migration generate create_users
#   izen module new post title:string body:text
#
# The target environment is selected with APP_ENV (development by default):
#
#   APP_ENV=test izen migration migrate
module Izen
  module Cli
    VERSION_FORMAT = "%06d"
    DEFAULT_PORT   = "3000"

    module_function

    def connection
      Database.connection
    end

    # SQLite has no nested transactions; when a caller (e.g. a test) already
    # opened one, just run the block in place.
    def transaction(&block)
      return yield if connection.transaction_active?

      connection.transaction(&block)
    end

    def ensure_schema_migrations!
      connection.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS schema_migrations (
          version    INTEGER NOT NULL PRIMARY KEY,
          applied_at TEXT    NOT NULL DEFAULT (datetime('now'))
        );
      SQL
    end

    def applied_versions
      connection.execute("SELECT version FROM schema_migrations ORDER BY version")
                .map { |row| row["version"].to_i }
    end

    def migration_files(suffix)
      Dir[File.join(migrations_dir, "*#{suffix}")].sort
    end

    def version_of(path)
      File.basename(path).split("_").first.to_i
    end

    def next_version
      (migration_files(".up.sql").map { |file| version_of(file) }.max || 0) + 1
    end

    # Writes a versioned up/down pair and returns the version integer.
    def write_migration(name, up_sql, down_sql)
      version = format(VERSION_FORMAT, next_version)

      { "up" => up_sql, "down" => down_sql }.each do |direction, sql|
        path = File.join(migrations_dir, "#{version}_#{name}.#{direction}.sql")
        File.write(path, sql)
        puts Style.created(relative(path))
      end

      version
    end

    # Creates an empty up/down pair with the next sequential version.
    def generate(name)
      abort Style.error("migration name is required") if name.nil? || name.empty?

      write_migration(name, "-- up migration: #{name}\n", "-- down migration: #{name}\n")
    end

    # Scaffolds a domain module (app files, tests, views, migration, routes).
    def scaffold(name, field_pairs = [], **options)
      ModuleGenerator.new(name, field_pairs, **options).call
    end

    # Runs all pending up migrations in order.
    def migrate
      ensure_schema_migrations!
      applied = applied_versions
      pending = migration_files(".up.sql").reject { |file| applied.include?(version_of(file)) }

      if pending.empty?
        puts Style.nothing("nothing to migrate")
        return
      end

      pending.each do |file|
        transaction do
          connection.execute_batch(File.read(file))
          connection.execute("INSERT INTO schema_migrations (version) VALUES (?)", [ version_of(file) ])
        end
        puts Style.migrated(File.basename(file))
      end
    end

    # Rolls back the most recent +step+ migrations.
    def rollback(step = 1)
      ensure_schema_migrations!
      applied = applied_versions

      targets = migration_files(".down.sql")
                .select { |file| applied.include?(version_of(file)) }
                .sort_by { |file| version_of(file) }
                .reverse
                .first(step)

      if targets.empty?
        puts Style.nothing("nothing to rollback")
        return
      end

      targets.each do |file|
        transaction do
          connection.execute_batch(File.read(file))
          connection.execute("DELETE FROM schema_migrations WHERE version = ?", [ version_of(file) ])
        end
        puts Style.rolled_back(File.basename(file))
      end
    end

    def status
      ensure_schema_migrations!
      applied = applied_versions

      migration_files(".up.sql").each do |file|
        state = applied.include?(version_of(file)) ? "up" : "pending"
        puts Style.migration_status(state, File.basename(file))
      end
    end

    def relative(path)
      path.delete_prefix("#{root}/")
    end

    def root
      Izen.root
    end

    def migrations_dir
      File.join(root, "migrations")
    end

    # Dispatches a CLI invocation. Kept separate from the script body so this
    # module can be required (e.g. from tests) without running the CLI.
    #
    # Commands are grouped by concern: `migration ...` and `module ...`.
    def run(argv)
      group  = argv.shift
      action = argv.shift

      case group
      when "assets"
        run_assets(action, argv)
      when "migration", "db"
        run_migration(action, argv)
      when "module", "modules"
        run_module(action, argv)
      when "native", "spinel", "build"
        run_native(action, argv)
      when "dev", "server", "serve"
        dev([ action, *argv ].compact)
      when "new", "init"
        project_new([ action, *argv ])
      when "-h", "--help", nil
        puts usage
      else
        abort Style.error("unknown command group: #{group} (run with --help)")
      end
    end

    # Handles `migration <command> [args]`.
    def run_migration(action, argv)
      case action
      when "generate", "g"
        generate(argv.shift)
      when "migrate", "m"
        migrate
      when "rollback", "r"
        rollback((argv.shift || 1).to_i)
      when "status", "s"
        status
      when nil, "-h", "--help"
        puts usage
      else
        abort Style.error("unknown migration command: #{action} (run with --help)")
      end
    end

    # Handles `assets <command> [args]`.
    def run_assets(action, argv)
      case action
      when "build", "compile", "b"
        assets_build
      when nil, "-h", "--help"
        puts assets_usage
      else
        abort Style.error("unknown assets command: #{action} (run with --help)")
      end
    end

    # Fingerprints every file under `assets/` into `public/assets/`.
    def assets_build
      manifest = Izen::Assets.build(root: root)
      if manifest.empty?
        puts Style.nothing("no assets to build")
        return manifest
      end

      manifest.each_value { |url| puts Style.created("public#{url}") }
      manifest
    end

    def assets_usage
      [
        "#{Style.heading('Usage:')} #{Style.command('izen assets')} <command>",
        "",
        "Fingerprint files from assets/ into public/assets/ and write the manifest",
        "used by `asset_path` (no transpilation, minification or import map).",
        "",
        Style.heading("Commands:"),
        help_entry("assets build", "build assets/ into public/assets/"),
        "",
        Style.heading("Examples:"),
        "  #{Style.command('izen assets build')}"
      ].join("\n")
    end

    # Handles `module <command> [args]`.
    def run_module(action, argv)
      case action
      when "new", "scaffold", "generate", "g"
        module_new(argv)
      when nil, "-h", "--help"
        puts usage
      else
        abort Style.error("unknown module command: #{action} (run with --help)")
      end
    end

    # Handles `native <command> [args]` — lowering the app to a Spinel `spin`
    # project and building the native binary.
    def run_native(action, argv)
      # Deploying only shells out to Kamal, so it must not require the lowering
      # gems (prism/erubi).
      case action
      when "deploy"
        return native_deploy(argv)
      when "kamal"
        return native_kamal(argv)
      end

      require_native!

      case action
      when "generate", "g"
        native_generate(argv)
      when "build"
        native_build(argv)
      when "pack"
        native_pack(argv)
      when "run", "serve"
        native_run(argv)
      when "clean"
        native_clean(argv)
      when nil, "-h", "--help"
        puts native_usage
      else
        abort Style.error("unknown native command: #{action} (run with --help)")
      end
    end

    def require_native!
      require "izen/native"
    rescue LoadError => error
      abort Style.error(
        "native build needs the prism and erubi gems (#{error.message}).\n" \
        "Add them to your Gemfile: gem \"prism\"; gem \"erubi\""
      )
    end

    # Parses the options shared by the native commands.
    def native_options(argv)
      options = {
        source: root,
        out:    File.join(root, "native"),
        spinel: false
      }

      until argv.empty?
        case (arg                                     = argv.shift)
        when "--source"     then options[:source]     = argv.shift
        when "--out"        then options[:out]        = argv.shift
        when "--name"       then options[:name]       = argv.shift
        when "--spinel-bin" then options[:spinel_bin] = argv.shift
        when "--port"       then options[:port]       = argv.shift
        when "--pack-out"   then options[:pack_out]   = argv.shift
        when "--spinel"     then options[:spinel]     = true
        when "-h", "--help" then puts native_usage; exit 0
        when /\A--/         then abort Style.error("unknown option: #{arg}")
        else abort Style.error("unexpected argument: #{arg}")
        end
      end

      options[:spinel_bin] ||= ENV["SPINEL_BIN"]
      options
    end

    def native_generate(argv)
      options = native_options(argv)
      path    = builder(options).generate(spinel: options[:spinel])
      puts Style.generated(relative(path))
    end

    def native_build(argv)
      options = native_options(argv)
      binary  = builder(options).build
      puts Style.built(relative(binary))
    rescue Native::SpinNotFound => error
      abort Style.error(error.message)
    end

    def native_pack(argv)
      options = native_options(argv)
      path    = builder(options).pack(pack_out: options[:pack_out] || "pack")
      puts Style.packed(relative(path))
    rescue Native::SpinNotFound => error
      abort Style.error(error.message)
    end

    def native_run(argv)
      options = native_options(argv)
      builder(options).run(port: options[:port])
    end

    def native_clean(argv)
      options = native_options(argv)
      builder(options).clean
      puts Style.removed(relative(options[:out]))
    end

    # `izen native deploy [options...]`: deploy the native binary with the
    # native Kamal config. Everything is passed to Kamal's `deploy` command, so
    # the arguments are deploy options:
    #
    #   izen native deploy                  # kamal ... deploy
    #   izen native deploy -d staging       # kamal ... deploy -d staging (staging.adipurnm...)
    #   izen native deploy --skip-push      # kamal ... deploy --skip-push
    #
    # Kamal only runs `deploy` when the subcommand is explicit, so it is always
    # inserted here. Use `izen native kamal` for setup/rollback/logs/...
    def native_deploy(argv)
      native_kamal(native_deploy_args(argv))
    end

    # The Kamal argv `native deploy` drives: always the `deploy` subcommand, with
    # the caller's arguments forwarded as its options.
    def native_deploy_args(argv)
      [ "deploy", *argv ]
    end

    # `izen native kamal <args...>`: raw Kamal escape hatch bound to the native
    # config, for commands `native deploy` does not wrap.
    #
    #   izen native kamal app logs
    #   izen native kamal setup -d staging
    #   izen native kamal config
    def native_kamal(argv)
      config  = "config/deploy.native.yml"
      unless File.file?(File.join(root, config))
        abort Style.error("no #{config} found — run `izen new` or `izen native build` first")
      end

      command = native_kamal_command(argv)
      puts Style.dim("$ #{command.join(' ')}")
      result  = run_kamal(command)

      if result.nil?
        abort Style.error("could not run `kamal` — is it installed and on PATH?")
      elsif !result
        abort Style.error("kamal exited with status #{$?.exitstatus}")
      end
    end

    # The argv `native deploy`/`native kamal` drive. Kept separate so it can be
    # asserted without spawning Kamal. When the app bundles Kamal, run it under
    # `bundle exec` so its pinned version is used; otherwise leave it to the
    # `kamal` on PATH.
    #
    # Kamal (Thor) does not accept the class-level `-c/--config-file` before the
    # command: `kamal -c X deploy` just prints the command's help, while
    # `kamal deploy -c X` runs it. Slot the config in right after the command
    # name (before its own arguments) so both plain and namespaced commands
    # (`deploy`, `app details`, ...) load it.
    def native_kamal_command(argv, config: "config/deploy.native.yml")
      prefix = []
      prefix << "bundle" << "exec" if File.file?(File.join(root, "Gemfile")) && bundled?("kamal")

      command = if argv.empty?
        [ "kamal", "-c", config ]
      else
        [ "kamal", argv.first, "-c", config, *argv.drop(1) ]
      end
      prefix + command
    end

    # Spawns Kamal from the app root. A plain `kamal` binstub inherits
    # `bundle exec izen`'s Bundler environment and refuses to load a gem that
    # isn't in the app's bundle, so run it unbundled when we are not explicitly
    # nesting `bundle exec`.
    def run_kamal(command)
      if command.first == "bundle" || !defined?(Bundler)
        system(*command, chdir: root)
      else
        Bundler.with_unbundled_env { system(*command, chdir: root) }
      end
    end

    def builder(options)
      Native::Builder.new(
        source:     options[:source],
        out:        options[:out],
        spinel_bin: options[:spinel_bin],
        name:       options[:name]
      )
    end

    def native_usage
      [
        "#{Style.heading('Usage:')} #{Style.command('izen native')} <command> [options]",
        "",
        "Lower this Izen app to a Spinel `spin` project and build one native",
        "binary (no interpreter, no Rack, no Puma).",
        "",
        Style.heading("Commands:"),
        help_entry("native generate", "write the spin project (CRuby target)"),
        help_entry("native build", "generate --spinel and run `spin build`"),
        help_entry("native pack", "generate --spinel and run `spin pack`"),
        help_entry("native run", "generate (CRuby) and boot bin/serve.rb"),
        help_entry("native clean", "remove the generated directory"),
        help_entry("native deploy [ARGS]", "deploy the native binary with Kamal"),
        help_entry("native kamal ARGS", "run any Kamal command against the native config"),
        "",
        Style.heading("Options:"),
        help_flag("--source PATH", "app root (default: #{root})"),
        help_flag("--out PATH", "output directory (default: native/)"),
        help_flag("--name NAME", "binary/package name (default: app dir name)"),
        help_flag("--spinel-bin PATH", "directory holding the `spin` executable"),
        help_flag("--spinel", "target the Spinel build (FFI sqlite)"),
        help_flag("--port PORT", "port for `native run`"),
        help_flag("--pack-out PATH", "pack directory for `native pack`"),
        "",
        Style.heading("Environment:"),
        help_flag("SPINEL_BIN", "same as --spinel-bin"),
        "",
        Style.heading("Examples:"),
        "  #{Style.command('izen native generate --spinel')}",
        "  #{Style.command('izen native build --spinel-bin ~/tools/spinel/bin')}",
        "  #{Style.command('izen native run --port 3000')}",
        "  #{Style.command('izen native deploy')}",
        "  #{Style.command('izen native deploy -d staging')}",
        "  #{Style.command('izen native kamal -d staging setup')}"
      ].join("\n")
    end

    # Parses `module new NAME [field:type ...] [options]`.
    def module_new(argv)
      name = argv.shift
      abort Style.error("module name is required") if name.nil? || name.empty?

      options = {}
      fields  = []

      argv.each do |arg|
        case arg
        when "--no-test"      then options[:tests]     = false
        when "--no-views"     then options[:views]     = false
        when "--no-migration" then options[:migration] = false
        when "--no-routes"    then options[:routes]    = false
        when "--force"        then options[:force]     = true
        when /\A--/           then abort Style.error("unknown option: #{arg}")
        else
          fields << (arg.include?(":") ? arg.split(":", 2) : [ arg, "string" ])
        end
      end

      scaffold(name, fields, **options)
    end

    # Scaffolds a new project directory: `izen new NAME [options]`.
    def project_new(argv)
      first = argv.first
      if first.nil? || %w[-h --help].include?(first)
        puts usage
        return
      end

      options = {}
      name    = nil

      argv.each do |arg|
        case arg
        when "--force"   then options[:force] = true
        when "--no-test" then options[:tests] = false
        when /\A--/      then abort Style.error("unknown option: #{arg}")
        else
          abort Style.error("unexpected argument: #{arg}") if name

          name = arg
        end
      end

      ProjectGenerator.new(name, **options).call
    end

    # Boots the development server (`rackup`, backed by Puma when the app's
    # Gemfile ships it):
    #
    #   izen dev [--port PORT] [--host HOST] [--config PATH] [--env ENV]
    #
    # Runs from `Izen.root`, preferring `bundle exec` when the app has a
    # Gemfile so its pinned puma/rackup are used.
    def dev(argv)
      options = dev_options(argv)
      config  = options[:config]

      unless File.file?(File.join(root, config))
        abort Style.error("no #{config} found — run `izen new` or create one")
      end

      Izen::Assets.build(root: root)
      command        = dev_command(config, options)
      env            = {}
      env["APP_ENV"] = options[:env] if options[:env]

      if File.file?(File.join(root, "Gemfile")) && !bundled?("rackup")
        warn Style.warning(
          "rackup isn't in this app's bundle — running outside `bundle exec` " \
          "(add `gem \"rackup\"` and run `bundle install` to pin it)"
        )
      end

      puts Style.dim("$ #{command.join(' ')}")
      result = system(env, *command, chdir: root)

      if result.nil?
        abort Style.error("could not start the dev server — is `rackup` installed and on PATH?")
      elsif !result
        abort Style.error("dev server exited with status #{$?.exitstatus}")
      end
    end

    # Parses `izen dev` options. PORT/HOST default from the environment.
    def dev_options(argv)
      options = {
        config: "config.ru",
        port:   ENV.fetch("PORT", DEFAULT_PORT),
        host:   ENV["HOST"]
      }

      until argv.empty?
        case (arg                                   = argv.shift)
        when "-p", "--port" then options[:port]     = argv.shift
        when "-o", "--host", "--bind"
                              then options[:host]   = argv.shift
        when "-c", "--config" then options[:config] = argv.shift
        when "-e", "--env"    then options[:env]    = argv.shift
        when "-h", "--help"   then puts dev_usage; exit 0
        when /\A-/            then abort Style.error("unknown option: #{arg}")
        else abort Style.error("unexpected argument: #{arg}")
        end
      end

      options
    end

    # Builds the `rackup` invocation, wrapping it in `bundle exec` when the
    # app's bundle actually ships rackup. A Gemfile that omits rackup (such as
    # the gem's own dev Gemfile) would make `bundle exec rackup` fail with an
    # opaque Bundler error, so only bundle when rackup is resolvable there.
    def dev_command(config, options)
      command = []
      command << "bundle" << "exec" if File.file?(File.join(root, "Gemfile")) && bundled?("rackup")
      command << "rackup" << config
      command << "-p" << (options[:port] || DEFAULT_PORT).to_s
      command << "-o" << options[:host].to_s if options[:host]
      command
    end

    # Whether +name+ is provided by the app's bundle, so `bundle exec` will be
    # able to find it. Prefers Gemfile.lock (the resolved source of truth that
    # `bundle exec` actually uses) and falls back to the Gemfile before the
    # first `bundle install`.
    def bundled?(name)
      gemfile  = File.join(root, "Gemfile")
      return false unless File.file?(gemfile)

      lockfile = File.join(root, "Gemfile.lock")
      source   = File.read(File.file?(lockfile) ? lockfile : gemfile)

      # Matches a resolved lock entry (`    rackup (2.3.1)`) or a Gemfile
      # declaration (`gem "rackup", "~> 2.2"`).
      source.match?(/^\s*(?:gem\s+)?["']?#{Regexp.escape(name)}["']?(?:\s*[(,]|\s*$)/)
    end

    def dev_usage
      [
        "#{Style.heading('Usage:')} #{Style.command('izen dev')} [options]",
        "",
        "Boot the development server (Rack + Puma via `rackup`).",
        "",
        Style.heading("Options:"),
        help_flag("-p, --port PORT", "port to bind (default: 3000)"),
        help_flag("-o, --host HOST", "host/interface to bind"),
        help_flag("-c, --config PATH", "Rack config file (default: config.ru)"),
        help_flag("-e, --env ENV", "APP_ENV to run under (default: development)"),
        "",
        Style.heading("Environment:"),
        help_flag("PORT", "same as --port"),
        help_flag("HOST", "same as --host"),
        "",
        Style.heading("Examples:"),
        "  #{Style.command('izen dev')}",
        "  #{Style.command('izen dev --port 3000 --host 0.0.0.0')}"
      ].join("\n")
    end

    def usage
      [
        "#{Style.heading('Usage:')} #{Style.command('izen')} <group> <command> [args]",
        "",
        Style.heading("New project:"),
        help_entry("new NAME", "scaffold a new project in ./NAME"),
        "",
        Style.heading("Development:"),
        help_entry("dev", "boot the development server (`rackup`)"),
        "",
        Style.heading("Migration:"),
        help_entry("migration generate NAME", "create an empty up/down migration pair"),
        help_entry("migration migrate", "run all pending up migrations"),
        help_entry("migration rollback [STEP]", "roll back the last STEP migrations (default 1)"),
        help_entry("migration status", "show applied and pending migrations"),
        "",
        Style.heading("Assets:"),
        help_entry("assets build", "fingerprint assets/ into public/assets/"),
        "",
        Style.heading("Module:"),
        help_entry("module new NAME", "scaffold a domain module (NAME is singular)"),
        help_entry("[field:type ...]", "fields to generate (see field types below)"),
        "",
        Style.heading("Native:"),
        help_entry("native generate", "write a Spinel `spin` project"),
        help_entry("native build", "compile one native binary"),
        help_entry("native pack", "produce the C-only pack directory"),
        help_entry("native run", "boot the generated app on CRuby"),
        help_entry("native clean", "remove the generated directory"),
        help_entry("native deploy", "deploy the native binary with Kamal"),
        "",
        Style.heading("New options:"),
        help_flag("--no-test", "skip test files"),
        help_flag("--force", "scaffold into a non-empty directory"),
        "",
        Style.heading("Module options:"),
        help_flag("--no-test", "skip test files"),
        help_flag("--no-views", "skip view templates"),
        help_flag("--no-migration", "skip the migration pair"),
        help_flag("--no-routes", "skip adding routes to app.rb"),
        help_flag("--force", "overwrite an existing module directory"),
        "",
        Style.heading("Field types:"),
        "  string (default), text, integer, float, boolean, date, datetime, time",
        "",
        Style.heading("Examples:"),
        "  #{Style.command('izen new blog')}",
        "  #{Style.command('izen dev --port 3000')}",
        "  #{Style.command('izen migration generate create_users')}",
        "  #{Style.command('izen migration migrate')}",
        "  #{Style.command('izen migration rollback 2')}",
        "  #{Style.command('izen assets build')}",
        "  #{Style.command('izen module new post title:string body:text')}",
        "",
        "#{Style.heading('Environment:')} APP_ENV=#{Style.path(Database.env)}"
      ].join("\n")
    end

    # A usage row: an aligned command followed by its description. The padding
    # is applied before styling so the description column lines up even when
    # color codes are present.
    def help_entry(name, description, width: 34)
      "  #{Style.command(name)}#{help_gap(name, width)}#{description}"
    end

    # A usage row for an option flag.
    def help_flag(name, description, width: 34)
      "  #{Style.flag(name)}#{help_gap(name, width)}#{description}"
    end

    def help_gap(name, width)
      " " * [ width - name.length, 2 ].max
    end
  end
end
