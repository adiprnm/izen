# frozen_string_literal: true

require "erb"
require "fileutils"

require_relative "style"
require_relative "kamal"
require_relative "native_assets"
require_relative "../assets"

module Izen
  module Cli
    # Scaffolds a brand new Izen project: an application, routes file, database
    # config, the app/migrations/storage directories and the usual project
    # files.
    #
    #   Cli::ProjectGenerator.new("blog").call
    #
    # File templates live in lib/izen/cli/templates/project/*.tt and are rendered
    # with ERB in the context of this generator (so they can use @name, @title
    # and the helper methods below).
    class ProjectGenerator
      TEMPLATES_DIR = File.expand_path("templates/project", __dir__)

      # Every generated file, relative to the project root.
      FILES = {
        "Gemfile"                                       => "Gemfile.tt",
        "Dockerfile"                                    => "Dockerfile.tt",
        ".dockerignore"                                 => "dockerignore.tt",
        "app.rb"                                        => "app.rb.tt",
        "routes.rb"                                     => "routes.rb.tt",
        "config.ru"                                     => "config.ru.tt",
        "Rakefile"                                      => "Rakefile.tt",
        "README.md"                                     => "README.md.tt",
        "AGENTS.md"                                     => "AGENTS.md.tt",
        ".env.example"                                  => "env.example.tt",
        ".gitignore"                                    => "gitignore.tt",
        "config/database.yaml"                          => "database.yaml.tt",
        "config/puma.rb"                                => "puma.rb.tt",
        "config/storage.yml"                            => "storage.yaml.tt",
        "migrations/000001_create_rate_limits.up.sql"   => "migrations/create_rate_limits.up.sql.tt",
        "migrations/000001_create_rate_limits.down.sql" => "migrations/create_rate_limits.down.sql.tt",
        "app/layout.erb"                                => "layout.erb.tt",
        "assets/application.css"                        => "assets/application.css.tt",
        "assets/application.js"                         => "assets/application.js.tt",
        "test/test_helper.rb"                           => "test_helper.rb.tt",
        "test/app_test.rb"                              => "app_test.rb.tt",
        "test/native_scenarios.rb"                      => "native_scenarios.rb.tt"
      }.freeze

      # Directories that hold user code/artifacts and must exist up front.
      DIRECTORIES = %w[app migrations storage storage/uploads public].freeze

      def initialize(name, force: false, tests: true)
        @target        = target_path(name)
        @name          = File.basename(@target)
        @title         = @name.split(/[-_]/).map(&:capitalize).join(" ")
        @ruby_version  = RUBY_VERSION[/\d+\.\d+/]
        @force         = force
        @tests         = tests
      end

      def call
        ensure_target!

        DIRECTORIES.each do |dir|
          path = File.join(@target, dir)
          FileUtils.mkdir_p(path)
          FileUtils.touch(File.join(path, ".gitkeep"))
        end

        FILES.each do |path, template|
          next if !@tests && path.start_with?("test/")

          write(path, render(template))
        end

        write("config/deploy.yml", Kamal.deploy_yml(@name))
        write("config/deploy.native.yml", Kamal.deploy_native_yml(@name))
        write("Dockerfile.native", NativeAssets.dockerfile)
        write(".kamal/secrets-common", Kamal.secrets(@name))
        Izen::Assets.build(root: @target)

        summary
      end

      private

      # Resolves NAME against the CLI root. "." and absolute paths are kept.
      def target_path(name)
        abort Style.error("project name is required") if name.nil? || name.empty?

        File.expand_path(name, Cli.root)
      end

      def write(relative_path, content)
        path = File.join(@target, relative_path)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
        puts Style.created(File.join(@name, relative_path))
      end

      def ensure_target!
        return unless Dir.exist?(@target)
        return if @force || Dir.empty?(@target)

        abort Style.error("#{@name} already exists and is not empty (use --force to scaffold into it)")
      end

      # Renders a .tt template in this generator's binding.
      def render(template)
        source = File.read(File.join(TEMPLATES_DIR, template))
        ERB.new(source, trim_mode: "-").result(binding)
      end

      # ZJIT is available from Ruby 4.1; older target images scaffold without it.
      def zjit_enabled?
        major, minor = @ruby_version.to_s.split(".").map(&:to_i)
        major > 4 || (major == 4 && minor >= 1)
      end

      def summary
        puts
        puts "#{Style.heading("Project #{@title}")} created in #{Style.path(@name)}."
        puts
        puts Style.heading("Next steps:")
        puts "  #{Style.step("cd #{@name}")}"
        puts "  #{Style.step('bundle install')}"
        puts "  #{Style.step('bundle exec izen migration migrate')}"
        puts "  #{Style.step('bundle exec izen dev')}"
        puts
        puts "Kamal deploy config written to #{Style.path('config/deploy.yml')} (CRuby) " \
             "and #{Style.path('config/deploy.native.yml')} (native), " \
             "with secrets in #{Style.path('.kamal/secrets-common')}."
        puts "CRuby image builds from #{Style.path('Dockerfile')}; native from #{Style.path('Dockerfile.native')}."
      end
    end
  end
end
