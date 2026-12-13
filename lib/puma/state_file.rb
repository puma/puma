# frozen_string_literal: true

require_relative 'json_serialization'

module Puma

  # Puma::Launcher uses StateFile to write a yaml file for use with Puma::ControlCLI.
  #
  # In previous versions of Puma, YAML was used to read/write the state file.
  # Since Puma is similar to Bundler/RubyGems in that it may load before one's app
  # does, minimizing the dependencies that may be shared with the app is desired.
  #
  # At present, it only works with numeric and string values.  It is still a valid
  # yaml file, and the CI tests parse it with Psych.
  #
  class StateFile

    ALLOWED_FIELDS = %w!control_url control_auth_token control_data_only pid running_from!

    def initialize
      @options = {}
    end

    def save(path, permission = nil)
      contents = +"---\n"
      @options.each do |k,v|
        next unless ALLOWED_FIELDS.include? k
        case v
        when Numeric
          contents << "#{k}: #{v}\n"
        when String
          next if v.strip.empty?
          contents << "#{k}: #{JSONSerialization.generate(v)}\n"
        end
      end

      if permission
        File.write path, contents, mode: 'wb:UTF-8', perm: permission
      else
        File.write path, contents, mode: 'wb:UTF-8'
      end
    end

    def load(path)
      File.read(path).lines.each do |line|
        next if line.start_with? '#'
        k,v = line.split ':', 2
        next unless v && ALLOWED_FIELDS.include?(k)
        v = v.strip
        @options[k] =
          if v.empty?
            nil
          elsif (k == 'pid' || k == 'control_data_only') && v.match?(/\A\d+\z/)
            v.to_i
          elsif v.start_with?('"') && v.end_with?('"')
            # Decode only the escapes emitted by JSONSerialization.
            v[1...-1].gsub(/\\(["\\]|u00[01][0-9A-F])/) do
              escape = Regexp.last_match(1)
              escape.length == 1 ? escape : escape[1..-1].hex.chr
            end
          else
            v
          end
      end
    end

    ALLOWED_FIELDS.each do |f|
      define_method f.to_sym do
        @options[f]
      end

      define_method :"#{f}=" do |v|
        @options[f] = v
      end
    end
  end
end
