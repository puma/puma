# frozen_string_literal: true

require 'optparse'
require_relative 'const'
require_relative 'detect'
require 'uri'
require 'socket'

module Puma
  class ControlCLI

    # values must be string or nil
    # value of `nil` means command cannot be processed via signal
    # @version 5.0.3
    CMD_PATH_SIG_MAP = {
      'gc'       => nil,
      'gc-stats' => nil,
      'halt'              => 'SIGQUIT',
      'info'              => Puma.backtrace_signal,
      'phased-restart'    => 'SIGUSR1',
      'refork'            => 'SIGURG',
      'reload-worker-directory' => nil,
      'reopen-log'        => 'SIGHUP',
      'restart'           => 'SIGUSR2',
      'start'    => nil,
      'stats'    => nil,
      'status'   => '',
      'stop'              => 'SIGTERM',
      'thread-backtraces' => nil,
      'worker-count-down' => 'SIGTTOU',
      'worker-count-up'   => 'SIGTTIN'
    }.freeze

    # commands that cannot be used in a request
    NO_REQ_COMMANDS = %w[info reopen-log worker-count-down worker-count-up].freeze

    # @version 5.0.0
    PRINTABLE_COMMANDS = %w[gc-stats stats thread-backtraces].freeze

    def initialize(argv, stdout=STDOUT, stderr=STDERR, env: ENV)
      @state = nil
      @quiet = false
      @pidfile = nil
      @pid = nil
      @control_url = nil
      @control_auth_token = nil
      @control_token_header = false
      @control_ca_file = nil
      @config_file = nil
      @config = nil
      @command = nil
      @cli_environment = nil
      @environment = env['APP_ENV'] || env['RACK_ENV'] || env['RAILS_ENV']
      @env = env

      @stdout = stdout
      @stderr = stderr

      opts = OptionParser.new do |o|
        o.banner = "Usage: pumactl (-p PID | -P pidfile | -S status_file | -C url -T token | -F config.rb) (#{CMD_PATH_SIG_MAP.keys.join("|")})"

        o.on "-S", "--state PATH", "Where the state file to use is" do |arg|
          @state = arg
        end

        o.on "-Q", "--quiet", "Do not display messages" do |arg|
          @quiet = true
        end

        o.on "-P", "--pidfile PATH", "Pid file" do |arg|
          @pidfile = arg
        end

        o.on "-p", "--pid PID", "Pid" do |arg|
          @pid = arg.to_i
        end

        o.on "-C", "--control-url URL", "The bind url to use for the control server" do |arg|
          @control_url = arg
        end

        o.on "-T", "--control-token TOKEN", "The token to use as authentication for the control server" do |arg|
          @control_auth_token = arg
        end

        o.on "--[no-]control-token-header", "Send the control token via Authorization header instead of query parameter" do |arg|
          @control_token_header = arg
        end

        o.on "--control-ca-file PATH", "CA certificate bundle for the TLS control server" do |arg|
          @control_ca_file = arg
        end

        o.on "-F", "--config-file PATH", "Puma config script" do |arg|
          @config_file = arg
        end

        o.on "-e", "--environment ENVIRONMENT",
          "The environment to run the Rack app on (default development)" do |arg|
          @cli_environment = arg
          @environment = arg
        end

        o.on_tail("-H", "--help", "Show this message") do
          @stdout.puts o
          exit
        end

        o.on_tail("-V", "--version", "Show version") do
          @stdout.puts Const::PUMA_VERSION
          exit
        end
      end

      opts.order!(argv) { |a| opts.terminate a }
      opts.parse!

      @command = argv.shift

      # check presence of command
      unless @command
        raise "Available commands: #{CMD_PATH_SIG_MAP.keys.join(", ")}"
      end

      unless CMD_PATH_SIG_MAP.key? @command
        raise "Invalid command: #{@command}"
      end

      unless @config_file == '-'
        environment = @environment || 'development'

        if @config_file.nil?
          @config_file = %W(config/puma/#{environment}.rb config/puma.rb).find do |f|
            File.exist?(f)
          end
        end

        if @config_file
          # needed because neither `Puma::CLI` or `Puma::Server` are loaded
          require_relative '../puma'
          require_relative 'cli' if @command == 'start'

          require_relative 'configuration'
          require_relative 'log_writer'

          user_options = @control_auth_token ? { control_auth_token: @control_auth_token } : {}
          @config = Puma::Configuration.new(user_options, {}, env) do |user_config, file_config|
            user_config.state_path @state if @state
            user_config.quiet if @quiet
            user_config.pidfile @pidfile if @pidfile
            user_config.environment @cli_environment if @cli_environment
            file_config.load @config_file
          end
          Puma.cli_config = @config if defined?(Puma.cli_config)
          @config.clamp

          # Resolve the token from -T or the config (including mode hooks)
          # before activate_control_app falls back to generating one.
          if @control_url
            @config.configure do |user_config|
              user_config.activate_control_app @control_url, auth_token: @config.options[:control_auth_token]
            end
          end

          @state              ||= @config.options[:state]
          @control_data_only = @config.options[:control_data_only] unless @control_url
          @control_url        ||= @config.options[:control_url]
          @control_auth_token ||= @config.options[:control_auth_token]
          @pidfile            ||= @config.options[:pidfile]
        end
      end
    rescue => e # rubocop:disable Puma/NoRescueStandardError -- CLI initialization and user config file evaluation boundary
      @stdout.puts e.message
      exit 1
    end

    def message(msg)
      @stdout.puts msg unless @quiet
    end

    def prepare_configuration
      if @state
        unless File.exist? @state
          raise "State file not found: #{@state}"
        end

        require_relative 'state_file'

        sf = Puma::StateFile.new
        sf.load @state

        @control_url = sf.control_url
        @control_auth_token = sf.control_auth_token
        @control_data_only = sf.control_data_only == 1
        @pid = sf.pid
      elsif @pidfile
        # get pid from pid_file
        @pid = File.read(@pidfile, mode: 'rb:UTF-8').to_i
      end
    end

    def send_request
      if @command != 'status'
        url = "/#{@command}"
        headers = +""
        token = @control_auth_token&.to_s

        if token && (token.include?("\r") || token.include?("\n"))
          raise 'Invalid control auth token: must not contain CR or LF'
        end

        if @control_token_header
          if token && !token.empty? && token != 'none'
            headers << "Authorization: Bearer #{token}\r\n" # rubocop:disable Puma/LowercaseResponseHeaders
          end
        elsif token
          url = "#{url}?token=#{token}"
        end

        request = "GET #{url} HTTP/1.0\r\n#{headers}\r\n"
      end

      uri = URI.parse @control_url

      host = uri.host

      # create server object by scheme
      server =
        case uri.scheme
        when 'ssl'
          require 'openssl'
          host = host[1..-2] if host&.start_with? '['
          ctx = OpenSSL::SSL::SSLContext.new
          ctx.ca_file = @control_ca_file if @control_ca_file
          ctx.set_params
          ssl = OpenSSL::SSL::SSLSocket.new(
            TCPSocket.new(host, uri.port),
            ctx)
          ssl.tap { |socket| socket.sync_close = true }
            .tap { |socket| socket.hostname = host }
            .tap(&:connect)
            .tap { |socket| socket.post_connection_check host }
        when 'tcp'
          host = host[1..-2] if host&.start_with? '['
          TCPSocket.new host, uri.port
        when 'unix'
          # check for abstract UNIXSocket
          UNIXSocket.new(@control_url.start_with?('unix://@') ?
            "\0#{host}#{uri.path}" : "#{host}#{uri.path}")
        else
          raise "Invalid scheme: #{uri.scheme}"
        end

      if @command == 'status'
        message 'Puma is started'
      else
        server.syswrite request

        unless response_headers = server.gets("\r\n\r\n")
          raise 'Server closed connection before responding'
        end

        _, code, = response_headers.split(' ', 3)
        length = response_headers[/^content-length:[ \t]*(\d+)[ \t]*\r$/i, 1]&.to_i
        body = server.read(length)
        raise 'Server sent incomplete response' if length && body&.bytesize != length

        if code == '403'
          raise 'Unauthorized access to server (wrong auth token)'
        elsif code == '404'
          raise "Command error: #{body}"
        elsif code != '200'
          raise "Bad response from server: #{code}"
        end

        message "Command #{@command} sent success"
        message body if PRINTABLE_COMMANDS.include?(@command)
      end
    ensure
      server ||= ssl
      if server
        if uri.scheme == 'ssl'
          server.sysclose
        else
          server.close unless server.closed?
        end
      end
    end

    def send_signal
      unless @pid
        raise 'Neither pid nor control url available'
      end

      begin
        sig = CMD_PATH_SIG_MAP[@command]

        if sig.nil?
          @stdout.puts "'#{@command}' not available via pid only"
          @stdout.flush unless @stdout.sync
          return
        elsif sig.start_with? 'SIG'
          if Signal.list.key? sig.delete_prefix('SIG')
            Process.kill sig, @pid
          else
            raise "Signal '#{sig}' not available'"
          end
        elsif @command == 'status'
          begin
            Process.kill 0, @pid
            @stdout.puts 'Puma is started'
            @stdout.flush unless @stdout.sync
          rescue Errno::ESRCH
            raise 'Puma is not running'
          end
          return
        end
      rescue SystemCallError
        if @command == 'restart'
          start
        else
          raise "No pid '#{@pid}' found"
        end
      end

      message "Command #{@command} sent success"
    end

    def run
      return start if @command == 'start'
      prepare_configuration

      if Puma.windows? || (@control_url && !NO_REQ_COMMANDS.include?(@command) && !data_only_signal?)
        send_request
      else
        send_signal
      end

    rescue => e # rubocop:disable Puma/NoRescueStandardError -- Top-level control CLI command boundary
      message e.message
      exit 1
    end

    private
    def data_only_signal?
      @control_data_only && @pid.is_a?(Integer) && @pid.positive? &&
        CMD_PATH_SIG_MAP[@command]&.start_with?('SIG')
    end

    def start
      require_relative 'cli'

      run_args = []

      run_args += ["-S", @state]  if @state
      run_args += ["-q"] if @quiet
      run_args += ["--pidfile", @pidfile] if @pidfile
      run_args += ["--control-url", @control_url] if @control_url
      run_args += ["--control-token", @control_auth_token] if @control_auth_token
      run_args += ["-C", @config_file] if @config_file
      run_args += ["-e", @cli_environment] if @cli_environment

      log_writer = Puma::LogWriter.new(@stdout, @stderr)

      # replace $0 because puma use it to generate restart command
      puma_cmd = $0.gsub(/pumactl$/, 'puma')
      $0 = puma_cmd if File.exist?(puma_cmd)

      if @config
        Puma::Launcher.new(
          @config,
          env: @env,
          log_writer: log_writer,
          events: @config.events,
          argv: run_args
        ).run
      else
        cli = Puma::CLI.new run_args, log_writer, env: @env
        cli.run
      end
    end
  end
end
