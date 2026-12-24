# frozen_string_literal: true

require 'securerandom'
require_relative 'detect'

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
    NOFOLLOW = defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0
    private_constant :OCTAL_PERMISSION_RE, :NOFOLLOW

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

      if existing_regular_file?(path)
        write_existing(path, contents, permission)
      else
        write_atomically(path, contents, permission)
      end

      warn_permissive_mode(path) if permission.nil?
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

    def warn_permissive_mode(path)
      return if Puma.windows?

      mode = File.stat(path).mode & 0o777
      return if (mode & 0o077).zero?

      warn format(
        "Puma: state file %s has permissions %04o (group- or world-readable/writable). " \
        "In Puma v9, state files will default to 0600 unless `state_permission` is configured.",
        path, mode
      )
    rescue SystemCallError
      # Ignore if the file was removed concurrently
    end

    def existing_regular_file?(path)
      File.lstat(path).file?
    rescue Errno::ENOENT
      false
    end

    # Replacing a regular file would discard its owner, group and ACL entries.
    # Open without O_TRUNC so the configured mode is in force before writing.
    def write_existing(path, contents, permission)
      begin
        file = File.open(path, File::WRONLY | NOFOLLOW)
      rescue Errno::EACCES
        raise unless permission

        # A previous state_permission may have made our own file read-only.
        # Allow owner writes just long enough to obtain a writable descriptor.
        File.open(path, File::RDONLY | NOFOLLOW) do |reader|
          stat = reader.stat
          raise unless stat.owned? && (stat.mode & 0o200).zero?
          mode = stat.mode & 0o7777
          set_permission(reader, mode | 0o200)
          begin
            file = File.open(path, File::WRONLY | NOFOLLOW)
          ensure
            set_permission(reader, mode)
          end
        end
      end

      set_permission(file, permission) if permission && (file.stat.mode & 0o7777) != permission
      file.binmode
      file.set_encoding('UTF-8')
      file.truncate(0)
      file.write(contents)
    ensure
      file&.close
    end

    def set_permission(file, mode)
      file.chmod(mode)
    rescue NotImplementedError
      File.chmod(mode, file.path)
    end

    def write_atomically(path, contents, permission)
      # Let the filesystem apply the umask and directory default ACL when no
      # mode is configured. Tempfile.create always requests 0600.
      tmp_path = File.join(File.dirname(path), ".puma-state-#{SecureRandom.hex(12)}.tmp")
      mode = permission ? 0o600 : 0o666
      flags = File::WRONLY | File::CREAT | File::EXCL
      created = false
      bytes = nil
      File.open(tmp_path, flags, mode, binmode: true, encoding: 'UTF-8') do |file|
        created = true
        bytes = file.write(contents)
        set_permission(file, permission) if permission
      end
      File.rename(tmp_path, path)
      created = false
      bytes
    ensure
      if created
        begin
          File.unlink(tmp_path)
        rescue Errno::ENOENT
        end
      end
    end
  end
end
