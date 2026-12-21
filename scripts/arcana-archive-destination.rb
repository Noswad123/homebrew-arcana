# frozen_string_literal: true

require_relative "arcana-watch"

module ArcanaArchive
  class Error < StandardError; end unless const_defined?(:Error, false)
  class UsageError < Error; end unless const_defined?(:UsageError, false)

  module Destination
    def self.resolve(registry:, store:, env: ENV, home: File.expand_path("~"))
      configured = true
      value = if env.key?("ARCANA_CHANGELOG_DIR")
                env["ARCANA_CHANGELOG_DIR"]
              elsif !registry.archive_directory.nil?
                registry.archive_directory
              else
                configured = false
                File.join(File.dirname(store.path), "changelogs")
              end
      ArcanaWatch.archive_directory!(value) if configured
      root = if value == "~" || value.start_with?("~/")
               absolute_path!(home)
               value == "~" ? home.dup : File.join(home, value[2..-1])
             elsif value.start_with?('${NOTES_DIR}/')
               notes = env["NOTES_DIR"]
               absolute_path!(notes)
               unless File.directory?(notes)
                 raise UsageError, "archive NOTES_DIR must be an existing normalized absolute directory"
               end
               File.join(notes, value['${NOTES_DIR}/'.length..-1])
             else
               value.dup
             end
      absolute_path!(root)
      { "root" => root, "configured" => configured }
    rescue ArcanaWatch::Error, ArgumentError, EncodingError, SystemCallError, IOError
      # Never echo authored paths or environment values in diagnostics.
      raise UsageError, "invalid archive destination; use a normalized absolute path or a supported portable prefix with an available base"
    end

    def self.absolute_path!(value)
      unless value.is_a?(String) && value.valid_encoding? && value.start_with?("/") &&
             value.length <= 4096 && !value.match?(/[\p{Cc}\p{Cf}]/) && File.expand_path(value) == value
        raise UsageError, "archive base must be a normalized absolute path"
      end
      value
    end
    private_class_method :absolute_path!
  end
end
