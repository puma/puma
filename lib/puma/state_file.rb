# frozen_string_literal: true

require 'tempfile'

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
    OCTAL_PERMISSION_RE = /\A(?:0[oO])?[0-7]+\z/
    private_constant :OCTAL_PERMISSION_RE

    def self.parse_permission(permission)
      return nil if permission.nil?

      mode =
        case permission
        when Integer
          permission
        when String
          unless OCTAL_PERMISSION_RE.match?(permission)
            raise ArgumentError,
              "Invalid state_permission #{permission.inspect}: expected an octal mode in 0..0o777 (e.g., 0o600, 0640, or \"0640\")"
          end
          Integer(permission, 8)
        else
          raise ArgumentError,
            "Invalid state_permission #{permission.inspect}: expected an octal mode in 0..0o777 (e.g., 0o600, 0640, or \"0640\")"
        end

      unless mode.between?(0, 0o777)
        raise ArgumentError,
          "Invalid state_permission #{permission.inspect}: expected an octal mode in 0..0o777 (e.g., 0o600, 0640, or \"0640\")"
      end

      mode
    end

    def initialize
      @options = {}
    end

    def save(path, permission = nil)
      permission = self.class.parse_permission(permission)

      contents = +"---\n"
      @options.each do |k,v|
        next unless ALLOWED_FIELDS.include? k
        case v
        when Numeric
          contents << "#{k}: #{v}\n"
        when String
          next if v.strip.empty?
          contents << (k == 'running_from' || v.include?(' ') || v.match?(/\A\d+(?:\.\d+)?\z/) ?
            "#{k}: \"#{v}\"\n" : "#{k}: #{v}\n")
        end
      end

      write_atomically(path, contents, permission)
    end

    def load(path)
      File.read(path).lines.each do |line|
        next if line.start_with? '#'
        k,v = line.split ':', 2
        next unless v && ALLOWED_FIELDS.include?(k)
        v = v.strip
        @options[k] =
          case v
          when ''              then nil
          when /\A\d+\z/       then v.to_i
          when /\A\d+\.\d+\z/  then v.to_f
          else                      v.gsub(/\A"|"\z/, '')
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

    private

    def write_atomically(path, contents, permission)
      dir = File.dirname(path)
      base = File.basename(path)
      mode = permission || (0o666 & ~File.umask)

      tmp = Tempfile.create([".#{base}.", '.tmp'], dir)
      tmp_path = tmp.path
      renamed = false
      begin
        tmp.binmode
        tmp.set_encoding('UTF-8')
        tmp.write(contents)

        chmod_applied = false
        begin
          tmp.chmod(mode)
          chmod_applied = true
        rescue NotImplementedError
          # Platforms without fchmod(2) (e.g., Windows) fall back to File.chmod after close
        end

        tmp.close
        File.chmod(mode, tmp_path) unless chmod_applied
        File.rename(tmp_path, path)
        renamed = true
      ensure
        tmp.close unless tmp.closed?
        unless renamed
          begin
            File.unlink(tmp_path)
          rescue Errno::ENOENT
          end
        end
      end
    end
  end
end
