# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "zlib"

module Izen
  # A small asset pipeline: copy every file under `assets/` into
  # `public/assets/` with a content digest before its extension, and record the
  # mapping in `public/assets/manifest.json`.
  #
  #   assets/application.css -> public/assets/application-1a2b3c4d.css
  #   manifest["application.css"] == "/assets/application-1a2b3c4d.css"
  #
  # CSS `url(...)`/`@import` and relative JS `import` specifiers are rewritten
  # to the fingerprinted targets. There is no transpilation, minification or
  # import map: the pipeline is just hashing, copying and a manifest for
  # `asset_path`.
  module Assets
    SOURCE_DIR    = "assets"
    OUTPUT_DIR    = "public/assets"
    MANIFEST_NAME = "manifest.json"
    URL_PREFIX    = "/assets"
    DIGEST_LENGTH = 8

    # Text assets that also get a precompressed `.gz` sibling next to the
    # fingerprinted file so the native server can answer gzip without
    # re-compressing on every request (see StaticFile).
    COMPRESSIBLE_EXTENSIONS = %w[.css .js .mjs .svg .json .txt].freeze

    class MissingAsset < StandardError; end

    module_function

    # Builds `assets/` into `public/assets/` under +root+ and returns the
    # manifest hash (logical path => public URL). A missing source directory is
    # a no-op so existing projects that manage `public/` by hand are untouched.
    def build(root: Izen.root)
      source = File.join(root, SOURCE_DIR)
      output = File.join(root, OUTPUT_DIR)
      return {} unless File.directory?(source)

      entries  = source_files(source)
      targets  = {}
      manifest = {}

      entries.each do |relative|
        content            = File.binread(File.join(source, relative))
        digest             = Digest::SHA256.hexdigest(content)[0, DIGEST_LENGTH]
        target             = fingerprinted_path(relative, digest)
        targets[relative]  = target
        manifest[relative] = "#{URL_PREFIX}/#{target}"
      end

      FileUtils.rm_rf(output)
      FileUtils.mkdir_p(output)

      entries.each do |relative|
        content = File.binread(File.join(source, relative))
        content = rewrite_references(relative, content, targets)
        target  = File.join(output, targets[relative])
        FileUtils.mkdir_p(File.dirname(target))
        File.binwrite(target, content)
        if COMPRESSIBLE_EXTENSIONS.include?(File.extname(relative).downcase)
          File.binwrite("#{target}.gz", Zlib.gzip(content, level: 6))
        end
      end

      File.write(File.join(output, MANIFEST_NAME), "#{JSON.pretty_generate(manifest)}\n")
      manifest
    end

    # Resolves a logical asset name (e.g. "application.css") through the built
    # manifest to its public URL. Raises MissingAsset with a hint when the
    # manifest or the entry is absent.
    def path(name, root: Izen.root)
      logical = normalize_name(name)
      file    = File.join(root, OUTPUT_DIR, MANIFEST_NAME)

      unless File.file?(file)
        raise MissingAsset, "asset manifest not found at #{file} — run `izen assets build`"
      end

      manifest = JSON.parse(File.read(file))
      url      = manifest[logical]
      raise MissingAsset, "asset not found: #{logical} — run `izen assets build`" unless url

      url
    end

    def source_files(source)
      Dir.glob(File.join(source, "**", "*"))
         .select { |file| File.file?(file) }
         .map { |file| file.delete_prefix("#{source}/").tr(File::SEPARATOR, "/") }
         .sort
    end

    def fingerprinted_path(relative, digest)
      directory = File.dirname(relative)
      base      = File.basename(relative)
      extension = File.extname(base)
      stem      = extension.empty? ? base : base[0, base.length - extension.length]
      name      = "#{stem}-#{digest}#{extension}"
      directory == "." ? name : "#{directory}/#{name}"
    end

    def rewrite_references(relative, content, targets)
      case File.extname(relative).downcase
      when ".css"
        rewrite_css(relative, content, targets)
      when ".js", ".mjs"
        rewrite_js(relative, content, targets)
      else
        content
      end
    end

    def rewrite_css(relative, content, targets)
      content = content.gsub(/url\(\s*(?:(['"])(.*?)\1|([^)'"\s]+))\s*\)/m) do
        quote     = Regexp.last_match(1)
        value     = quote ? Regexp.last_match(2) : Regexp.last_match(3)
        rewritten = rewrite_reference(value, relative, targets)
        piece     = quote ? "#{quote}#{rewritten}#{quote}" : rewritten
        "url(#{piece})"
      end

      content.gsub(/(@import\s+)(['"])([^'"]+)\2/) do
        prefix    = Regexp.last_match(1)
        quote     = Regexp.last_match(2)
        value     = Regexp.last_match(3)
        rewritten = rewrite_reference(value, relative, targets)
        "#{prefix}#{quote}#{rewritten}#{quote}"
      end
    end

    def rewrite_js(relative, content, targets)
      content.gsub(/(\b(?:from|import)\s*\(?\s*)(["'])(\.\.?\/[^"']+)\2/) do
        prefix    = Regexp.last_match(1)
        quote     = Regexp.last_match(2)
        value     = Regexp.last_match(3)
        rewritten = rewrite_reference(value, relative, targets)
        "#{prefix}#{quote}#{rewritten}#{quote}"
      end
    end

    def rewrite_reference(reference, from_relative, targets)
      return reference if reference.empty?
      return reference if reference.start_with?("/", "#")
      return reference if reference.match?(/\A[a-z][a-z0-9+.-]*:/i)

      path   = reference
      suffix = ""
      index  = reference.index(/[?#]/)
      if index
        path   = reference[0, index]
        suffix = reference[index..]
      end
      return reference if path.empty?

      logical = resolve_logical(File.dirname(from_relative), path)
      target  = targets[logical]
      return reference unless target

      "#{URL_PREFIX}/#{target}#{suffix}"
    end

    def resolve_logical(from_dir, path)
      parts = from_dir == "." ? [] : from_dir.split("/")
      path.split("/").each do |segment|
        next if segment.empty? || segment == "."

        if segment == ".."
          parts.pop
        else
          parts << segment
        end
      end
      parts.join("/")
    end

    def normalize_name(name)
      logical = name.to_s.tr("\\", "/").sub(%r{\A/+}, "")
      raise MissingAsset, "asset name is required" if logical.empty?

      logical
    end
  end
end
