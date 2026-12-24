# frozen_string_literal: true

require_relative 'const'
require_relative 'util'

module Puma
  # The methods that are available for use inside the configuration file.
  # These same methods are used in Puma CLI and the Rack handler
  # internally.
  #
  # Used manually (via CLI class):
  #
  #   config = Configuration.new({}) do |user_config|
  #     user_config.port 3001
  #   end
  #   config.clamp
  #
  #   puts config.options[:binds] # => "tcp://127.0.0.1:3001"
  #
  # Used to load file:
  #
  #   $ cat puma_config.rb
  #   port 3002
  #
  # Resulting configuration:
  #
  #   config = Configuration.new(config_file: "puma_config.rb")
  #   config.clamp
  #
  #   puts config.options[:binds] # => "tcp://127.0.0.1:3002"
  #
  # You can also find many examples being used by the test suite in
  # +test/config+.
  #
  # Puma v6 adds the option to specify a key name (String or Symbol) to the
  # hooks that run inside the forked workers. All the hooks run inside the
  # {Puma::Cluster::Worker#run} method.
  #
  # Previously, the worker index and the LogWriter instance were passed to the
  # hook blocks/procs. If a key name is specified, a hash is passed as the last
  # parameter. This allows storage of data, typically objects that are created
  # before the worker that need to be passed to the hook when the worker is shutdown.
  #
  # The following hooks have been updated:
  #
  #     | DSL Method             |  Options Key            | Fork Block Location |
  #     | before_worker_boot     | :before_worker_boot     | inside, before      |
  #     | before_worker_shutdown | :before_worker_shutdown | inside, after       |
  #     | before_refork          | :before_refork          | inside              |
  #     | after_refork           | :after_refork           | inside              |
  #     | after_mold_promotion   | :after_mold_promotion   | inside              |
  #     | before_mold_shutdown   | :before_mold_shutdown   | inside              |
  #
  class DSL
    ON_WORKER_KEY = [String, Symbol].freeze

    # Convenience method so logic can be used in CI.
    #
    # @see ssl_bind
    #
    def self.ssl_bind_str(host, port, opts)
      verify = opts.fetch(:verify_mode, 'none').to_s

      tls_str =
        if opts[:no_tlsv1_1]  then '&no_tlsv1_1=true'
        elsif opts[:no_tlsv1] then '&no_tlsv1=true'
        else ''
        end

      ca_additions = "&ca=#{Puma::Util.escape(opts[:ca])}" if ['peer', 'force_peer'].include?(verify)

      low_latency_str = opts.key?(:low_latency) ? "&low_latency=#{opts[:low_latency]}" : ''
      backlog_str = opts[:backlog] ? "&backlog=#{Integer(opts[:backlog])}" : ''

      if defined?(JRUBY_VERSION)
        cipher_suites = opts[:ssl_cipher_list] ? "&ssl_cipher_list=#{opts[:ssl_cipher_list]}" : nil # old name
        cipher_suites = "#{cipher_suites}&cipher_suites=#{opts[:cipher_suites]}" if opts[:cipher_suites]
        protocols = opts[:protocols] ? "&protocols=#{opts[:protocols]}" : nil

        keystore_additions = "keystore=#{opts[:keystore]}&keystore-pass=#{opts[:keystore_pass]}"
        keystore_additions = "#{keystore_additions}&keystore-type=#{opts[:keystore_type]}" if opts[:keystore_type]
        if opts[:truststore]
          truststore_additions = "&truststore=#{opts[:truststore]}"
          truststore_additions = "#{truststore_additions}&truststore-pass=#{opts[:truststore_pass]}" if opts[:truststore_pass]
          truststore_additions = "#{truststore_additions}&truststore-type=#{opts[:truststore_type]}" if opts[:truststore_type]
        end

        "ssl://#{host}:#{port}?#{keystore_additions}#{truststore_additions}#{cipher_suites}#{protocols}" \
          "&verify_mode=#{verify}#{tls_str}#{ca_additions}#{backlog_str}"
      else
        ssl_cipher_filter = opts[:ssl_cipher_filter] ? "&ssl_cipher_filter=#{opts[:ssl_cipher_filter]}" : nil
        ssl_ciphersuites = opts[:ssl_ciphersuites] ? "&ssl_ciphersuites=#{opts[:ssl_ciphersuites]}" : nil
        ssl_groups =
          if (groups = opts[:ssl_groups])
            groups_str = groups.is_a?(Array) ? groups.map(&:to_s).join(':') : groups.to_s
            "&ssl_groups=#{Puma::Util.escape(groups_str)}"
          end
        v_flags = (ary = opts[:verification_flags]) ? "&verification_flags=#{Array(ary).join ','}" : nil

        cert_flags = (cert = opts[:cert]) ? "cert=#{Puma::Util.escape(cert)}" : nil
        key_flags = (key = opts[:key]) ? "&key=#{Puma::Util.escape(key)}" : nil
        password_flags = (password_command = opts[:key_password_command]) ? "&key_password_command=#{Puma::Util.escape(password_command)}" : nil

        reuse_flag =
          if (reuse = opts[:reuse])
            if reuse == true
              '&reuse=dflt'
            elsif reuse.is_a?(Hash) && (reuse.key?(:size) || reuse.key?(:timeout))
              val = +''
              if (size = reuse[:size]) && Integer === size
                val << size.to_s
              end
              if (timeout = reuse[:timeout]) && Integer === timeout
                val << ",#{timeout}"
              end
              if val.empty?
                nil
              else
                "&reuse=#{val}"
              end
            else
              nil
            end
          else
            nil
          end

        "ssl://#{host}:#{port}?#{cert_flags}#{key_flags}#{password_flags}#{ssl_cipher_filter}#{ssl_ciphersuites}#{ssl_groups}" \
          "#{reuse_flag}&verify_mode=#{verify}#{tls_str}#{ca_additions}#{v_flags}#{backlog_str}#{low_latency_str}"
      end
    end

    def initialize(options, config)
      @config  = config
      @options = options

      @plugins = []
    end

    def _load_from(path)
      if path
        instance_eval(File.read(path), path, 1)
      end
    ensure
      _offer_plugins
    end

    def _offer_plugins
      @plugins.each do |o|
        if o.respond_to? :config
          o.config self
        end
      end

      @plugins.clear
    end

    def set_default_host(host)
      @options[:default_host] = host
    end

    def default_host
      @options[:default_host] || Configuration.default_tcp_host
    end

    def inject(&blk)
      instance_eval(&blk)
    end

    def get(key,default=nil)
      @options[key.to_sym] || default
    end

    # Load the named plugin for use by this configuration.
    #
    # @example
    #   plugin :tmp_restart
    #
    def plugin(name)
      @plugins << @config.load_plugin(name)
    end

    # Use an object or block as the rack application. This allows the
    # configuration file to be the application itself.
    #
    # @example
    #   app do |env|
    #     body = 'Hello, World!'
    #
    #     [
    #       200,
    #       {
    #         'Content-Type' => 'text/plain',
    #         'Content-Length' => body.length.to_s
    #       },
    #       [body]
    #     ]
    #   end
    #
    # @see Puma::Configuration#app
    #
    def app(obj=nil, &block)
      obj ||= block

      raise "Provide either a #call'able or a block" unless obj

      @options[:app] = obj
    end

    # Start the Puma control rack application on +url+. This application can
    # be communicated with to control the main server. Additionally, you can
    # provide an authentication token, so all requests to the control server
    # will need to include that token as a query parameter. This allows for
    # simple authentication.
    #
    # With `data_only: true`, the control app only serves `stats` and `gc-stats`.
    # On Unix, `pumactl -S` and `pumactl -F` use signals for commands such as
    # `stop` and `phased-restart` when the server PID is available.
    #
    # Check out {Puma::App::Status} to see what the app has available.
    #
    # @example
    #   activate_control_app 'unix:///var/run/pumactl.sock'
    # @example
    #   activate_control_app 'unix:///var/run/pumactl.sock', { auth_token: '12345' }
    # @example
    #   activate_control_app 'unix:///var/run/pumactl.sock', { no_token: true }
    # @example
    #   activate_control_app 'unix:///var/run/pumactl.sock', { no_token: true, data_only: true }
    # @example
    #   activate_control_app 'unix:///var/run/pumactl.sock', { auth_token: '12345', data_token: '67890' }
    # @example
    #   activate_control_app 'unix:///var/run/pumactl.sock', { auth_token: '12345', data_token: 'none' }
    # @example
    #   activate_control_app 'unix:///var/run/pumactl.sock', { auth_token: '12345', data_token: :none }
    #
    def activate_control_app(url="auto", opts={})
      if url == "auto"
        path = Configuration.temp_path
        @options[:control_url] = "unix://#{path}"
        @options[:control_url_temp] = path
      else
        @options[:control_url] = url
      end

      if opts[:no_token]
        # We need to use 'none' rather than :none because this value will be
        # passed on to an instance of OptionParser, which doesn't support
        # symbols as option values.
        #
        # See: https://github.com/puma/puma/issues/1193#issuecomment-305995488
        auth_token = 'none'
      else
        auth_token = opts[:auth_token]
        auth_token ||= Configuration.random_token
      end

      @options[:control_auth_token] = auth_token
      @options[:control_data_token] = opts[:data_token] if opts[:data_token]
      @options[:control_url_umask] = opts[:umask] if opts[:umask]
      @options[:control_data_only] = opts[:data_only] if opts[:data_only]
    end

    # Load additional configuration from a file.
    # Files get loaded later via Configuration#load.
    #
    # @example
    #   load 'config/puma/production.rb'
    #
    def load(file)
      @options[:config_files] ||= []
      @options[:config_files] << file
    end

    # Bind the server to +url+. "tcp://", "unix://" and "ssl://" are the only
    # accepted protocols. Multiple urls can be bound to, calling +bind+ does
    # not overwrite previous bindings. "unix://" is not supported on Windows.
    #
    # The default is "tcp://[::]:9292" when IPv6 interfaces are available,
    # otherwise "tcp://0.0.0.0:9292".
    #
    # You can use query parameters within the url to specify options:
    #
    # * Set the socket backlog depth with +backlog+, default is 1024.
    # * Set up an SSL certificate with +key+ & +cert+.
    # * Set up an SSL certificate for mTLS with +key+, +cert+, +ca+ and +verify_mode+.
    # * Set whether to optimize for low latency instead of throughput with
    #   +low_latency+, default is to not optimize for low latency. This is done
    #   via +Socket::TCP_NODELAY+.
    # * Set socket permissions with +umask+.
    #
    # @example Backlog depth
    #   bind 'unix:///var/run/puma.sock?backlog=512'
    # @example SSL cert
    #   bind 'ssl://127.0.0.1:9292?key=key.key&cert=cert.pem'
    # @example SSL cert for mutual TLS (mTLS)
    #   bind 'ssl://127.0.0.1:9292?key=key.key&cert=cert.pem&ca=ca.pem&verify_mode=force_peer'
    # @example Disable optimization for low latency
    #   bind 'tcp://[::]:9292?low_latency=false'
    # @example Socket permissions
    #   bind 'unix:///var/run/puma.sock?umask=0111'
    #
    # @see Puma::Runner#load_and_bind
    # @see Puma::Cluster#run
    #
    def bind(url)
      @options[:binds] ||= []
      @options[:binds] << url
    end

    def clear_binds!
      @options[:binds] = []
    end

    # Bind to (systemd) activated sockets, regardless of configured binds.
    #
    # Systemd can present sockets as file descriptors that are already opened.
    # By default Puma only uses these if it was explicitly told to bind to
    # the socket, otherwise it closes them. Since only SSL config on a bind
    # is relevant for activated sockets (unix and TCP socket options are
    # ignored), this often means duplicating configuration for no benefit.
    #
    # This method tells the launcher to bind to all activated sockets,
    # regardless of existing binds. Passing `'only'` also clears any
    # configured binds so that only activated sockets are used.
    #
    # The default is +nil+.
    #
    # @example Use any systemd activated sockets as well as configured binds
    #   bind_to_activated_sockets
    #
    # @example Only bind to systemd activated sockets, ignoring other binds
    #   bind_to_activated_sockets 'only'
    #
    def bind_to_activated_sockets(bind=true)
      @options[:bind_to_activated_sockets] = bind
    end

    # Define the TCP port to bind to. Use `bind` for more advanced options.
    #
    # The default is +9292+.
    #
    # @example
    #   port 3000
    #
    def port(port, host=nil)
      host ||= default_host
      bind URI::Generic.build(scheme: 'tcp', host: host, port: Integer(port)).to_s
    end

    # Define how long the TCP socket stays open when no data has been received.
    #
    # This is also the maximum time a client may take to send its request line
    # and headers (and PROXY protocol line, if enabled), even if it keeps
    # sending data. The deadline starts when Puma begins reading each request.
    # While reading the request body, this timeout restarts whenever data is
    # received.
    #
    # The default is 30 seconds.
    #
    # @example
    #   first_data_timeout 40
    #
    # @see Puma::Server.new
    #
    def first_data_timeout(seconds)
      @options[:first_data_timeout] = Integer(seconds)
    end

    # Define how long persistent connections can be idle before Puma closes them.
    #
    # The default is 65 seconds.
    #
    # @example
    #   persistent_timeout 30
    #
    # @see Puma::Server.new
    #
    def persistent_timeout(seconds)
      @options[:persistent_timeout] = Integer(seconds)
    end

    # If a new request is not received within this number of seconds and no
    # requests are currently running or queued in the thread pool, begin
    # shutting down.
    #
    # Note that a request that never finishes will prevent the server from
    # reaching the idle timeout; consider pairing +idle_timeout+ with an
    # application-level request timeout such as Rack::Timeout.
    #
    # The default is +nil+.
    #
    # @example
    #   idle_timeout 60
    #
    # @see Puma::Server.new
    #
    def idle_timeout(seconds)
      @options[:idle_timeout] = Integer(seconds)
    end

    # Use a clean fiber per request which ensures a clean slate for fiber
    # locals and fiber storage. Also provides a cleaner backtrace with less
    # Puma internal stack frames.
    #
    # The default is +false+.
    #
    # @example
    #   fiber_per_request
    #
    def fiber_per_request(which=true)
      @options[:fiber_per_request] = which
    end

    alias clean_thread_locals fiber_per_request

    # When shutting down, drain the accept socket of pending connections and
    # process them before waiting for in-flight requests to finish.
    #
    # The default is +nil+.
    #
    # @example
    #   drain_on_shutdown
    #
    # @see Puma::Server#graceful_shutdown
    #
    def drain_on_shutdown(which=true)
      @options[:drain_on_shutdown] = which
    end

    # Define how long an incomplete request may continue to be read during shutdown.
    #
    # The default is 25 seconds.
    #
    # @example
    #   shutdown_body_timeout 10
    #
    # @see Puma::Server#graceful_shutdown
    #
    def shutdown_body_timeout(seconds)
      @options[:shutdown_body_timeout] = Float(seconds)
    end

    # Set the environment in which the Rack app will run. The value must be
    # a string.
    #
    # The default is "development".
    #
    # @example
    #   environment 'production'
    #
    def environment(environment)
      @options[:environment] = environment
    end

    # How long to wait for threads to stop when shutting them down.
    # Specifying `:immediately` will cause Puma to kill the threads immediately.
    # Otherwise the value is the number of seconds to wait.
    #
    # Puma always waits a few seconds after killing a thread for it to try
    # to finish up its work, even in `:immediately` mode.
    #
    # The default is +:forever+.
    #
    # @example
    #   force_shutdown_after 30
    #
    # @see Puma::Server#graceful_shutdown
    #
    def force_shutdown_after(val=:forever)
      i = case val
          when :forever
            -1
          when :immediately
            0
          else
            Float(val)
          end

      @options[:force_shutdown_after] = i
    end

    # Code to run before doing a restart. This code should
    # close log files, database connections, etc.
    #
    # This can be called multiple times to add code each time.
    #
    # @example
    #   before_restart do
    #     puts 'On restart...'
    #   end
    #
    def before_restart(&block)
      Puma.deprecate_method_change :on_restart, __callee__, __method__

      process_hook :before_restart, nil, block
    end

    alias_method :on_restart, :before_restart

    # Command to use to restart Puma. This should be just how to
    # load Puma itself (i.e. `ruby -Ilib bin/puma`), not the arguments
    # to Puma, as those are the same as the original process.
    #
    # @example
    #   restart_command '/u/app/lolcat/bin/restart_puma'
    #
    def restart_command(cmd)
      @options[:restart_cmd] = cmd.to_s
    end

    # Store the PID of the server in the file at +path+.
    #
    # @example
    #   pidfile '/u/apps/lolcat/tmp/pids/puma.pid'
    #
    def pidfile(path)
      @options[:pidfile] = path.to_s
    end

    # Disable request logging, the inverse of `log_requests`.
    #
    # The default is +false+.
    #
    # @example
    #   quiet
    #
    # @see log_requests
    #
    def quiet(which=true)
      @options[:log_requests] = !which
    end

    # Enable request logging, the inverse of `quiet`.
    #
    # The default is +false+.
    #
    # @example
    #   log_requests
    #
    # @see quiet
    #
    def log_requests(which=true)
      @options[:log_requests] = which
    end

    # Pass in a custom logging class instance.
    #
    # @example
    #   custom_logger Logger.new('t.log')
    #
    def custom_logger(custom_logger)
      @options[:custom_logger] = custom_logger
    end

    # Show debugging info.
    #
    # The default is +false+.
    #
    # @example
    #   debug
    #
    def debug
      @options[:debug] = true
    end

    # Load +path+ as a rackup file.
    #
    # The default is "config.ru".
    #
    # @example
    #   rackup '/u/apps/lolcat/config.ru'
    #
    def rackup(path)
      @options[:rackup] ||= path.to_s
    end

    # Set `env['rack.url_scheme']`. Only necessary if `X-Forwarded-Proto`
    # is not being set by your proxy. Normal values are `'http'` or
    # `'https'`.
    #
    # The default is +nil+.
    #
    # @example
    #   rack_url_scheme 'https'
    #
    def rack_url_scheme(scheme=nil)
      @options[:rack_url_scheme] = scheme
    end

    # Enable HTTP 103 Early Hints responses.
    #
    # The default is +nil+.
    #
    # @example
    #   early_hints
    #
    def early_hints(answer=true)
      @options[:early_hints] = answer
    end

    # Redirect +STDOUT+ and +STDERR+ to files specified. The +append+ parameter
    # specifies whether the output is appended, and defaults to +false+.
    #
    # @example
    #   stdout_redirect '/app/lolcat/log/stdout', '/app/lolcat/log/stderr'
    # @example
    #   stdout_redirect '/app/lolcat/log/stdout', '/app/lolcat/log/stderr', true
    #
    def stdout_redirect(stdout=nil, stderr=nil, append=false)
      @options[:redirect_stdout] = stdout
      @options[:redirect_stderr] = stderr
      @options[:redirect_append] = append
    end

    # Provide a block to format log messages. The block receives the message
    # string and should return the formatted string.
    #
    # @example
    #   log_formatter do |str|
    #     "[#{Time.now}] #{str}"
    #   end
    #
    # @see Puma::LogWriter
    #
    def log_formatter(&block)
      @options[:log_formatter] = block
    end

    # Configure the number of threads to use to answer requests.
    #
    # It can be a single fixed number, or a +min+ and a +max+.
    #
    # The default is taken from the +PUMA_MIN_THREADS+ / +PUMA_MAX_THREADS+
    # environment variables (or +MIN_THREADS+ / +MAX_THREADS+ if the +PUMA_+
    # variables are not set). If those environment variables are also unset,
    # the default is `0, 5` in MRI or `0, 16` for other interpreters.
    #
    # @example
    #   threads 5
    # @example
    #   threads 0, 16
    # @example
    #   threads 5, 5
    #
    def threads(min, max = min)
      min = Integer(min)
      max = Integer(max)
      if min > max
        raise "The minimum (#{min}) number of threads must be less than or equal to the max (#{max})"
      end

      if max < 1
        raise "The maximum number of threads (#{max}) must be greater than 0"
      end

      @options[:min_threads] = min
      @options[:max_threads] = max
    end

    # Configure the max number of IO threads.
    #
    # When request handlers know the current requests will no longer use a significant amount
    # of CPU, they can mark the current request as IO bound using <tt>env["puma.mark_as_io_bound"]</tt>.
    #
    # Threads marked as IO bound are allowed to go over the max thread limit. Any IO thread
    # over the limit is counted as a regular thread, so a configuration of 5 regular threads
    # and 5 IO threads may also allow, for example, 3 regular threads and 7 IO threads to
    # process requests concurrently.
    #
    # The default is +0+.
    #
    # @example
    #   threads 5
    #   max_io_threads 5
    #
    def max_io_threads(max)
      max = Integer(max)
      if max < 0
        raise "The maximum number of IO threads (#{max}) must be a positive number"
      end

      @options[:max_io_threads] = max
    end

    # Instead of using +bind+ and manually constructing a URI like:
    #
    #    bind 'ssl://127.0.0.1:9292?key=key_path&cert=cert_path'
    #
    # you can use this method.
    #
    # When binding on localhost you don't need to specify +cert+ and +key+,
    # Puma will assume you are using the +localhost+ gem and try to load the
    # appropriate files.
    #
    # When using the options hash parameter, the `reuse:` value is either
    # `true`, which sets reuse 'on' with default values, or a hash, with `:size`
    # and/or `:timeout` keys, each with integer values.
    #
    # The `cert:` options hash parameter can be the path to a certificate
    # file including all intermediate certificates in PEM format.
    #
    # The `cert_pem:` options hash parameter can be a String containing the
    # certificate and all intermediate certificates in PEM format.
    #
    # @example
    #   ssl_bind '127.0.0.1', '9292', {
    #     cert: path_to_cert,
    #     key: path_to_key,
    #     ssl_cipher_filter: cipher_filter, # optional
    #     ssl_ciphersuites: ciphersuites,   # optional
    #     ssl_groups: groups,               # optional, String or Array of Strings
    #     verify_mode: verify_mode,         # default 'none'
    #     verification_flags: flags,        # optional, not supported by JRuby
    #     reuse: true                       # optional
    #   }
    #
    # @example Using self-signed certificate with the +localhost+ gem:
    #   ssl_bind '127.0.0.1', '9292'
    #
    # @example Alternatively, you can provide +cert_pem+ and +key_pem+:
    #   ssl_bind '127.0.0.1', '9292', {
    #     cert_pem: File.read(path_to_cert),
    #     key_pem: File.read(path_to_key),
    #     reuse: {size: 2_000, timeout: 20} # optional
    #   }
    #
    # @example For JRuby, two keys are required: +keystore+ & +keystore_pass+
    #   ssl_bind '127.0.0.1', '9292', {
    #     keystore: path_to_keystore,
    #     keystore_pass: password,
    #     ssl_cipher_list: cipher_list,     # optional
    #     verify_mode: verify_mode          # default 'none'
    #   }
    #
    def ssl_bind(host, port, opts = {})
      add_pem_values_to_options_store(opts)
      bind self.class.ssl_bind_str(host, port, opts)
    end

    # Use +path+ as the file to store the server info state. This is
    # used by +pumactl+ to query and control the server.
    #
    # @example
    #   state_path '/u/apps/lolcat/tmp/pids/puma.state'
    #
    def state_path(path)
      @options[:state] = path.to_s
    end

    # Use +permission+ to restrict permissions for the state file. Accepts an
    # octal Integer in `0..0o777` (e.g. `0640` or `0o640`), an octal String
    # (e.g. `'0640'` or `'640'`), or `nil`. When unset or `nil`, existing files
    # retain their permissions and new files use the filesystem defaults.
    #
    # @example
    #   state_permission 0600
    #
    def state_permission(permission)
      require_relative 'state_file'
      @options[:state_permission] = StateFile.parse_permission(permission)
    end

    # How many worker processes to run. Typically this is set to the number of
    # available cores.
    #
    # The default is the value of the environment variable +WEB_CONCURRENCY+ if
    # set, otherwise 0. Passing +:auto+ will set the value to
    # +Concurrent.available_processor_count+ (requires the concurrent-ruby gem).
    # On some platforms (e.g. under CPU quotas) this may be fractional, and Puma
    # will round down. If it rounds down to 0, Puma will run in single mode and
    # cluster-only hooks like +before_worker_boot+ will not execute.
    # If you rely on cluster-only hooks, set an explicit worker count.
    #
    # A value of 0 or nil means run in single mode.
    #
    # @example
    #   workers 2
    #   workers :auto
    #
    # @see Puma::Cluster
    #
    def workers(count)
      @options[:workers] = count.nil? ? 0 : @config.send(:parse_workers, count)
    end

    # Disable warning message when running in cluster mode with a single worker.
    #
    # Cluster mode has some overhead of running an additional 'control' process
    # in order to manage the cluster. If only running a single worker it is
    # likely not worth paying that overhead vs running in single mode with
    # additional threads instead.
    #
    # There are some scenarios where running cluster mode with a single worker
    # may still be warranted and valid under certain deployment scenarios, see
    # https://github.com/puma/puma/issues/2534
    #
    # Moving from workers = 1 to workers = 0 will save 10-30% of memory use.
    #
    # The default is +false+.
    #
    # @note Cluster mode only.
    #
    # @example
    #   silence_single_worker_warning
    #
    def silence_single_worker_warning
      @options[:silence_single_worker_warning] = true
    end

    # Disable the warning when running in single mode with a cluster-only callback hook defined.
    #
    # The default is +false+.
    #
    # @example
    #   silence_fork_callback_warning
    #
    def silence_fork_callback_warning
      @options[:silence_fork_callback_warning] = true
    end

    # Code to run only in single mode.
    # Runs after all config files are loaded.
    #
    # This can be called multiple times.
    #
    # @note Single mode only.
    #
    # @example
    #   single do
    #     silence_fork_callback_warning
    #   end
    #
    def single(&block)
      raise ArgumentError, "A block must be provided to `single`" unless block

      @options[:single] ||= []
      @options[:single] << block
    end

    # Code to run only in cluster mode.
    # Runs after all config files are loaded.
    #
    # This can be called multiple times.
    #
    # @note Cluster mode only.
    #
    # @example
    #   cluster do
    #     prune_bundler
    #   end
    #
    def cluster(&block)
      raise ArgumentError, "A block must be provided to `cluster`" unless block

      @options[:cluster] ||= []
      @options[:cluster] << block
    end

    # Code to run immediately before master process
    # forks workers (once on boot). These hooks can block if necessary
    # to wait for background operations unknown to Puma to finish before
    # the process terminates.
    # This can be used to close any connections to remote servers (database,
    # Redis, ...) that were opened when preloading the code.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode only.
    #
    # @example
    #   before_fork do
    #     puts "Starting workers..."
    #   end
    #
    def before_fork(&block)
      process_hook :before_fork, nil, block, cluster_only: true
    end

    # Code to run in a worker on boot to set up the process before
    # the app is loaded. The worker's index is passed as an argument.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode only.
    #
    # @example
    #   before_worker_boot do
    #     puts 'Before worker boot...'
    #   end
    #
    def before_worker_boot(key = nil, &block)
      Puma.deprecate_method_change :on_worker_boot, __callee__, __method__

      process_hook :before_worker_boot, key, block, cluster_only: true
    end

    alias_method :on_worker_boot, :before_worker_boot

    # Code to run immediately before a worker shuts
    # down (after it has finished processing HTTP requests). The worker's
    # index is passed as an argument. These hooks
    # can block if necessary to wait for background operations unknown
    # to Puma to finish before the process terminates.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode only.
    #
    # @example
    #   before_worker_shutdown do
    #     puts 'On worker shutdown...'
    #   end
    #
    def before_worker_shutdown(key = nil, &block)
      Puma.deprecate_method_change :on_worker_shutdown, __callee__, __method__

      process_hook :before_worker_shutdown, key, block, cluster_only: true
    end

    alias_method :on_worker_shutdown, :before_worker_shutdown

    # Code to run in the master right before a worker is started. The worker's
    # index is passed as an argument.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode only.
    #
    # @example
    #   before_worker_fork do
    #     puts 'Before worker fork...'
    #   end
    #
    def before_worker_fork(&block)
      Puma.deprecate_method_change :on_worker_fork, __callee__, __method__

      process_hook :before_worker_fork, nil, block, cluster_only: true
    end

    alias_method :on_worker_fork, :before_worker_fork

    # Code to run in the master after a worker has been started. The worker's
    # index is passed as an argument.
    #
    # This is called every time a worker is to be started.
    #
    # @note Cluster mode only.
    #
    # @example
    #   after_worker_fork do
    #     puts 'After worker fork...'
    #   end
    #
    def after_worker_fork(&block)
      Puma.deprecate_method_change :after_worker_boot, __callee__, __method__

      process_hook :after_worker_fork, nil, block, cluster_only: true
    end

    alias_method :after_worker_boot, :after_worker_fork

    # Code to run in the master right after a worker has stopped. A
    # `Puma::Cluster::WorkerHandle` is passed as an argument.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode only.
    #
    # @example
    #   after_worker_shutdown do |worker_handle|
    #     puts 'Worker crashed' unless worker_handle.process_status.success?
    #   end
    #
    def after_worker_shutdown(&block)
      process_hook :after_worker_shutdown, nil, block, cluster_only: true
    end

    # Code to run after Puma is booted (works for both single and cluster modes).
    #
    # @example
    #   after_booted do
    #     puts 'After booting...'
    #   end
    #
    def after_booted(&block)
      Puma.deprecate_method_change :on_booted, __callee__, __method__

      @config.events.after_booted(&block)
    end

    alias_method :on_booted, :after_booted

    # Code to run after Puma is stopped (works for both single and cluster modes).
    #
    # @example
    #   after_stopped do
    #     puts 'After stopping...'
    #   end
    #
    def after_stopped(&block)
      Puma.deprecate_method_change :on_stopped, __callee__, __method__

      @config.events.after_stopped(&block)
    end
    alias_method :on_stopped, :after_stopped

    # When `fork_worker` is enabled, code to run in Worker 0
    # before all other workers are re-forked from this process,
    # after the server has temporarily stopped serving requests
    # (once per complete refork cycle).
    #
    # This can be used to trigger extra garbage-collection to maximize
    # copy-on-write efficiency, or close any connections to remote servers
    # (database, Redis, ...) that were opened while the server was running.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode with `fork_worker` enabled only.
    #
    # @example
    #   before_refork do
    #     3.times {GC.start}
    #   end
    #
    # @version 5.0.0
    #
    # @deprecated Use {#after_mold_promotion} instead. Will be removed in Puma v9.
    def before_refork(key = nil, &block)
      Puma.deprecate_method_change __callee__, __callee__, :after_mold_promotion

      process_hook :before_refork, key, block, cluster_only: true
    end

    alias_method :on_refork, :before_refork

    # When `fork_worker` is enabled, code to run in Worker 0
    # after all other workers are re-forked from this process,
    # after the server has temporarily stopped serving requests
    # (once per complete refork cycle).
    #
    # This can be used to re-open any connections to remote servers
    # (database, Redis, ...) that were closed via before_refork.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode with `fork_worker` enabled only.
    #
    # @example
    #   after_refork do
    #     puts 'After refork...'
    #   end
    #
    # @deprecated Use {#before_worker_boot} instead. Will be removed in Puma v9.
    def after_refork(key = nil, &block)
      Puma.deprecate_method_change :after_refork, __callee__, :before_worker_boot

      process_hook :after_refork, key, block
    end

    # When `mold_worker` is enabled, code to run in a worker after it stops
    # serving requests and becomes a mold, before any workers are forked from it.
    # The worker's index is passed as an argument.
    #
    # This can be used to close any connections to remote servers (database,
    # Redis, ...) or to run garbage collection to maximize copy-on-write
    # efficiency.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode with `mold_worker` enabled only.
    #
    # @example
    #   after_mold_promotion do
    #     3.times { GC.start }
    #   end
    #
    def after_mold_promotion(key = nil, &block)
      process_hook :after_mold_promotion, key, block, cluster_only: true
    end

    # When `mold_worker` is enabled, code to run in a mold before it exits.
    # The mold's index is passed as an argument.
    #
    # This can be called multiple times to add several hooks.
    #
    # @note Cluster mode with `mold_worker` enabled only.
    #
    # @example
    #   before_mold_shutdown do
    #     puts 'Mold shutting down...'
    #   end
    #
    def before_mold_shutdown(key = nil, &block)
      process_hook :before_mold_shutdown, key, block, cluster_only: true
    end

    # Provide a block to be executed just before a thread is added to the thread
    # pool. Note that while the block executes, thread creation is delayed, and
    # a request may have to wait. The new thread will not be added to the
    # threadpool until the provided block returns.
    #
    # Return values are ignored.
    # Raising an exception will log a warning.
    #
    # This hook is useful for doing something when the thread pool grows.
    #
    # This can be called multiple times to add several hooks.
    #
    # @example
    #   before_thread_start do
    #     puts 'On thread start...'
    #   end
    #
    def before_thread_start(&block)
      Puma.deprecate_method_change :on_thread_start, __callee__, __method__

      process_hook :before_thread_start, nil, block
    end

    alias_method :on_thread_start, :before_thread_start

    # Provide a block to be executed after a thread is trimmed from the thread
    # pool. Note that while this block executes, Puma's main loop is blocked,
    # so no new requests will be picked up.
    #
    # This hook only runs when a thread in the threadpool is trimmed by Puma.
    # It does not run when a thread dies due to exceptions or any other cause.
    #
    # Return values are ignored.
    # Raising an exception will log a warning.
    #
    # This hook is useful for cleaning up thread local resources when a thread
    # is trimmed.
    #
    # This can be called multiple times to add several hooks.
    #
    # @example
    #   before_thread_exit do
    #     puts 'On thread exit...'
    #   end
    #
    def before_thread_exit(&block)
      Puma.deprecate_method_change :on_thread_exit, __callee__, __method__

      process_hook :before_thread_exit, nil, block
    end

    alias_method :on_thread_exit, :before_thread_exit

    # Code to run out-of-band when the worker is idle.
    # These hooks run immediately after a request has finished
    # processing and there are no busy threads on the worker.
    # The worker doesn't accept new requests until this code finishes.
    #
    # This hook is useful for running out-of-band garbage collection
    # or scheduling asynchronous tasks to execute after a response.
    #
    # This can be called multiple times to add several hooks.
    #
    # @example
    #   out_of_band do
    #     GC.start
    #   end
    #
    def out_of_band(&block)
      process_hook :out_of_band, nil, block
    end

    # The directory to operate out of.
    #
    # The default is the current directory.
    #
    # @example
    #   directory '/u/apps/lolcat'
    #
    def directory(dir)
      @options[:directory] = dir.to_s
    end

    # Preload the application before forking the workers; this conflicts with
    # the phased restart feature.
    #
    # The default is +true+ if your app uses more than 1 worker.
    #
    # @note Cluster mode only.
    # @note When using `fork_worker`, this only applies to worker 0.
    #
    # @example
    #   preload_app!
    #
    def preload_app!(answer=true)
      @options[:preload_app] = answer
    end

    # Use +obj+ or +block+ as the low level error handler. This allows the
    # configuration file to change the default error on the server.
    #
    # @example
    #   lowlevel_error_handler do |err|
    #     [200, {}, ["error page"]]
    #   end
    #
    def lowlevel_error_handler(obj=nil, &block)
      obj ||= block
      raise "Provide either a #call'able or a block" unless obj
      @options[:lowlevel_error_handler] = obj
    end

    # Use +obj+ or +block+ to handle exceptions raised by +before_fork+,
    # +before_worker_fork+, +after_worker_fork+, +before_worker_boot+,
    # +before_worker_shutdown+, +after_worker_shutdown+, +before_refork+,
    # +after_refork+, +after_mold_promotion+, +before_mold_shutdown+, and
    # +before_restart+ hooks.
    #
    # @example Crash workers instead of booting them half-configured
    #   master_pid = Process.pid
    #   hook_error_handler do |err, hook|
    #     raise err unless Process.pid == master_pid
    #   end
    #
    def hook_error_handler(obj=nil, &block)
      obj ||= block
      raise "Provide either a #call'able or a block" unless obj
      @options[:hook_error_handler] = obj
    end

    # Use +obj+ or +block+ to answer a request that sends
    # <tt>Expect: 100-continue</tt> before Puma replies +100 Continue+ and reads
    # the body. It receives the Rack env (headers, no body) and can run on the
    # reactor thread, so it must return quickly.
    #
    # Return +false+ to carry on as usual, or a Rack response to send instead:
    # the app is not called and the connection is closed afterwards.
    #
    # @example Refuse oversized uploads without receiving them
    #   continue_callback do |env|
    #     env['CONTENT_LENGTH'].to_i > 10_000_000 ? [413, {}, []] : false
    #   end
    #
    def continue_callback(obj=nil, &block)
      obj ||= block
      raise "Provide either a #call'able or a block" unless obj
      @options[:continue_callback] = obj
    end

    # This option is used to allow your app and its gems to be
    # properly reloaded when not using preload.
    #
    # When set, if Puma detects that it's been invoked in the
    # context of Bundler, it will cleanup the environment and
    # re-run itself outside the Bundler environment, but directly
    # using the files that Bundler has setup.
    #
    # This means that Puma is now decoupled from your Bundler
    # context and when each worker loads, it will be loading a
    # new Bundler context and thus can float around as the release
    # dictates.
    #
    # The default is +false+.
    #
    # @note Cluster mode only.
    # @note This is incompatible with +preload_app!+.
    #
    # @example
    #   prune_bundler
    #
    # @see extra_runtime_dependencies
    #
    def prune_bundler(answer=true)
      @options[:prune_bundler] = answer
    end

    # Raises a SignalException when SIGTERM is received. In environments where
    # SIGTERM is something expected, you can suppress these with this option.
    #
    # This can be useful for example in Kubernetes, where rolling restart is
    # guaranteed usually on the infrastructure level.
    #
    # The default is +true+.
    #
    # @example
    #   raise_exception_on_sigterm false
    #
    # @see Puma::Launcher#setup_signals
    # @see Puma::Cluster#setup_signals
    #
    def raise_exception_on_sigterm(answer=true)
      @options[:raise_exception_on_sigterm] = answer
    end

    # When using prune_bundler, if extra runtime dependencies need to be loaded to
    # initialize your app, then this setting can be used. This includes any Puma plugins.
    #
    # Before bundler is pruned, the gem names supplied will be looked up in the bundler
    # context and then loaded again after bundler is pruned.
    # Only applies if prune_bundler is used.
    #
    # @example
    #   extra_runtime_dependencies ['gem_name_1', 'gem_name_2']
    # @example
    #   extra_runtime_dependencies ['puma_worker_killer', 'puma-heroku']
    #
    # @see Puma::Launcher::BundlePruner#extra_runtime_deps_paths
    #
    def extra_runtime_dependencies(answer = [])
      @options[:extra_runtime_dependencies] = Array(answer)
    end

    # Additional text to display in process listing.
    #
    # If you do not specify a tag, Puma will infer it. If you do not want Puma
    # to add a tag, use an empty string.
    #
    # The default is the current file or directory base name.
    #
    # @example
    #   tag 'app name'
    # @example
    #   tag ''
    #
    def tag(string)
      @options[:tag] = string.to_s
    end

    # Set the interval for checking workers.
    #
    # The default is 5 seconds.
    #
    # @note Cluster mode only.
    #
    # @example
    #   worker_check_interval 10
    #
    # @see Puma::Cluster#check_workers
    #
    def worker_check_interval(interval)
      @options[:worker_check_interval] = Float(interval)
    end

    # Verifies that all workers have checked in to the master process within
    # the given timeout. If not, the worker process will be restarted. This
    # is not a request timeout, it is to protect against a hung or dead
    # process. Setting this value will not protect against slow requests.
    #
    # This value must be greater than worker_check_interval.
    #
    # The default is 60 seconds.
    #
    # @note Cluster mode only.
    #
    # @example
    #   worker_timeout 60
    #
    # @see Puma::Cluster::WorkerHandle#ping_timeout
    #
    def worker_timeout(timeout)
      timeout = Integer(timeout)
      min = @options.fetch(:worker_check_interval, Configuration::DEFAULTS[:worker_check_interval])

      if timeout <= min
        raise "The minimum worker_timeout must be greater than the worker reporting interval (#{min})"
      end

      @options[:worker_timeout] = timeout
    end

    # Set the worker timeout for booting.
    #
    # The default is 60 seconds.
    #
    # @note Cluster mode only.
    #
    # @example
    #   worker_boot_timeout 60
    #
    # @see Puma::Cluster::WorkerHandle#ping_timeout
    #
    def worker_boot_timeout(timeout)
      @options[:worker_boot_timeout] = Integer(timeout)
    end

    # Set the timeout for worker shutdown.
    #
    # The default is 30 seconds.
    #
    # @note Cluster mode only.
    #
    # @example
    #   worker_shutdown_timeout 90
    #
    # @see Puma::Cluster::WorkerHandle#term
    #
    def worker_shutdown_timeout(timeout)
      @options[:worker_shutdown_timeout] = Integer(timeout)
    end

    # Set the strategy for worker culling.
    #
    # There are two possible values:
    #
    # 1. **:youngest** - the youngest workers (i.e. the workers that were
    #    the most recently started) will be culled.
    # 2. **:oldest** - the oldest workers (i.e. the workers that were started
    #    the longest time ago) will be culled.
    #
    # The default is +:youngest+.
    #
    # @note Cluster mode only.
    #
    # @example
    #   worker_culling_strategy :oldest
    #
    # @see Puma::Cluster#cull_workers
    #
    def worker_culling_strategy(strategy)
      strategy = strategy.to_sym

      if ![:youngest, :oldest].include?(strategy)
        raise "Invalid value for worker_culling_strategy - #{strategy}"
      end

      @options[:worker_culling_strategy] = strategy
    end

    # When `true`, a thread that receives a client with an
    # incomplete request body hands the client to the Reactor thread
    # and returns to the pool. The Reactor re-enqueues the client
    # once the body has been received. This frees threads from
    # blocking on slow client sends and enables HTTP keep-alive. A
    # thread must still receive each client first, so this does
    # not queue new connections when the pool is saturated.
    #
    # When `false`, no Reactor runs. A thread reads each
    # request synchronously and remains occupied for the duration
    # of the client's request send, and HTTP keep-alive is
    # disabled. Consider running Puma behind a reverse proxy such
    # as nginx that can buffer requests and protect Puma from slow
    # clients.
    #
    # The default is +true+.
    #
    # @example
    #   queue_requests false
    #
    # @see Puma::Server
    # @see Puma::Reactor
    #
    def queue_requests(answer=true)
      @options[:queue_requests] = answer
    end

    # When a shutdown is requested, the backtraces of all the
    # threads will be written to $stdout. This can help figure
    # out why shutdown is hanging.
    #
    # If `on_force` is true, the backtraces will be written only
    # when the shutdown is forced i.e. not graceful.
    #
    # The default is +nil+.
    #
    # @example
    #   shutdown_debug
    #
    # @see force_shutdown_after
    #
    def shutdown_debug(val = true, on_force: false)
      @options[:shutdown_debug] = val && on_force ? :on_force : val
    end

    # Maximum delay of worker accept loop.
    #
    # Attempts to route traffic to less-busy workers by causing a busy worker to delay
    # listening on the socket, allowing workers which are not processing as many
    # requests to pick up new requests first.
    #
    # The default is 0.005 seconds.
    #
    # To turn off this feature, set the value to 0.
    #
    # @note Cluster mode with >= 2 workers only.
    #
    # @note Interpreters with forking support only.
    #
    # @see Puma::Server#handle_servers
    # @see Puma::ClusterAcceptLoopDelay
    #
    def wait_for_less_busy_worker(val=0.005)
      @options[:wait_for_less_busy_worker] = val.to_f
    end

    # Control how the remote address of the connection is set. This
    # is configurable because to calculate the true socket peer address
    # a kernel syscall is required which for very fast rack handlers
    # slows down the handling significantly.
    #
    # There are 5 possible values:
    #
    # 1. **:socket** - read the peername from the socket using the
    #    syscall. This is the normal behavior. If this fails for any reason (e.g.,
    #    if the peer disconnects between the connection being accepted and the getpeername
    #    system call), Puma will return "0.0.0.0"
    # 2. **:localhost** - set the remote address to "127.0.0.1"
    # 3. **header: <http_header>**- set the remote address to the value of the
    #    provided http header. For instance:
    #    `set_remote_address header: "X-Real-IP"`.
    #    Only the first word (as separated by spaces or comma) is used, allowing
    #    headers such as X-Forwarded-For to be used as well. If this header is absent,
    #    Puma will fall back to the behavior of :socket
    # 4. **proxy_protocol: :v1**- set the remote address to the value read from the
    #    HAproxy PROXY protocol, version 1. If the request does not have the PROXY
    #    protocol attached to it, will fall back to :socket
    # 5. **\<Any string\>** - this allows you to hardcode remote address to any value
    #    you wish. Because Puma never uses this field anyway, its format is
    #    entirely in your hands.
    #
    # The default is +:socket+.
    #
    # @example
    #   set_remote_address :localhost
    #
    def set_remote_address(val=:socket)
      case val
      when :socket
        @options[:remote_address] = val
      when :localhost
        @options[:remote_address] = :value
        @options[:remote_address_value] = "127.0.0.1".freeze
      when String
        @options[:remote_address] = :value
        @options[:remote_address_value] = val
      when Hash
        if hdr = val[:header]
          warn "Puma: `set_remote_address header:` is deprecated and will be removed in Puma v9. " \
               "Use `Rack::Request#ip` or `ActionDispatch::RemoteIp` for X-Forwarded-For / Forwarded, " \
               "or a `Rack::Config` middleware for single-value headers like X-Real-IP."
          @options[:remote_address] = :header
          @options[:remote_address_header] = "HTTP_" + hdr.upcase.tr("-", "_")
        elsif protocol_version = val[:proxy_protocol]
          warn "Puma: `set_remote_address proxy_protocol: :v1` is deprecated and will be removed in Puma v9. " \
               "Configure PROXY protocol per listener via `bind`, e.g. `bind \"tcp://0.0.0.0:3000?proxy_protocol=v1\"`."
          @options[:remote_address] = :proxy_protocol
          protocol_version = protocol_version.downcase.to_sym
          unless [:v1].include?(protocol_version)
            raise "Invalid value for proxy_protocol - #{protocol_version.inspect}"
          end
          @options[:remote_address_proxy_protocol] = protocol_version
        else
          raise "Invalid value for set_remote_address - #{val.inspect}"
        end
      else
        raise "Invalid value for set_remote_address - #{val}"
      end
    end

    # When enabled, workers will be forked from worker 0 instead of from the master process.
    # This option is similar to `preload_app` because the app is preloaded before forking,
    # but it is compatible with phased restart when `preload_app!` is disabled.
    #
    # This option also enables the `refork` command (SIGURG), which optimizes copy-on-write performance
    # in a running app.
    #
    # A refork will automatically trigger once after the specified number of requests
    # (default 1000), or pass 0 to disable auto refork.
    #
    # The default is +nil+.
    #
    # @note This is experimental.
    # @note Cluster mode only.
    #
    # @example
    #   fork_worker
    #
    # @deprecated Use {#mold_worker} instead. Will be removed in Puma v9.
    def fork_worker(after_requests=1000)
      warn "Puma: `fork_worker` (`-f` / `--fork-worker`) is deprecated and will be removed in Puma v9. " \
           "Use `mold_worker` (`--mold-worker`) instead."
      @options[:fork_worker] = Integer(after_requests)
    end

    # When enabled, a worker that reaches the given request count stops serving
    # requests and becomes a "mold", a template process that every new worker
    # is forked from. Each threshold promotes a new mold and reforks all workers
    # from it. Thresholds are per worker, counted from when that worker booted.
    #
    # This option also enables the `refork` command (SIGURG), which promotes
    # the busiest worker to a new mold at any time.
    #
    # Incompatible with `fork_worker`.
    #
    # The default is +nil+.
    #
    # @note This is experimental.
    # @note Cluster mode only.
    #
    # @example
    #   mold_worker 1000, 2000, 4000
    #
    def mold_worker(*thresholds)
      thresholds = [1000] if thresholds.empty?
      @options[:mold_worker] = thresholds.map { |t| Integer(t) }
    end

    # @deprecated Use {#max_keep_alive} instead.
    #
    def max_fast_inline(num_of_requests)
      Puma.deprecate_method_change :max_fast_inline, __method__, :max_keep_alive
      @options[:max_keep_alive] ||= Float(num_of_requests) unless num_of_requests.nil?
    end

    # The number of requests a keep-alive client can submit before being closed.
    # Note that some applications (server to server) may benefit from a very high
    # number or +Float::INFINITY+.
    #
    # The default is +999+.
    #
    # @example
    #   max_keep_alive 20
    #
    # @see enable_keep_alives
    #
    def max_keep_alive(num_of_requests)
      @options[:max_keep_alive] = Float(num_of_requests) unless num_of_requests.nil?
    end

    # When `true`, keep-alive connections are maintained on inbound requests.
    # Enabling this setting reduces the number of TCP operations, reducing response
    # times for connections that can send multiple requests in a single connection.
    #
    # When Puma receives more incoming connections than available Puma threads,
    # enabling the keep-alive behavior may result in processing requests out-of-order,
    # increasing overall response time variance. Increased response time variance
    # means that the overall average of response times might not change, but more
    # outliers will exist. Those long-tail outliers may significantly affect response
    # times for some processed requests.
    #
    # When `false`, Puma closes the connection after each request, requiring the
    # client to open a new request. Disabling this setting guarantees that requests
    # will be processed in the order they are fully received, decreasing response
    # variance and eliminating long-tail outliers caused by keep-alive behavior.
    # The trade-off is that the number of TCP operations required will increase.
    #
    # The default is +true+.
    #
    # @example
    #   enable_keep_alives false
    #
    def enable_keep_alives(enabled=true)
      @options[:enable_keep_alives] = enabled
    end

    # When +false+, request headers with underscores in their names are discarded.
    # When such headers are present, their names are exposed in
    # +env["puma.underscore_headers"]+ for auditing. This value is
    # client-triggerable, so rate-limit or sample external reporting.
    #
    # Requests containing +Content_Length+ or +Transfer_Encoding+ are always
    # rejected with 400 and the connection is closed, regardless of this option.
    # Clients must use the standard +Content-Length+ and +Transfer-Encoding+ names.
    #
    # The default is +true+, but will change to +false+ in a future major
    # version, when this env metadata will be removed.
    #
    # @example
    #   allow_underscore_headers false
    #
    def allow_underscore_headers(allowed=true)
      @options[:allow_underscore_headers] = allowed
    end

    # Add a +Date+ response header (RFC 9110 §6.6.1) when the application
    # does not set one.
    #
    # The default is +true+.
    #
    # @example
    #   date_header false
    #
    def date_header(enabled = true)
      @options[:date_header] = enabled
    end

    # Specify the backend for the IO selector.
    #
    # Provided values will be passed directly to +NIO::Selector.new+, with the
    # exception of +:auto+ which will let nio4r choose the backend.
    #
    # Check the documentation of +NIO::Selector.backends+ for the list of valid
    # options. Note that the available options on your system will depend on the
    # operating system. If you want to use the pure Ruby backend (not
    # recommended due to its comparatively low performance), set environment
    # variable +NIO4R_PURE+ to +true+.
    #
    # The default is +:auto+.
    #
    # @example
    #   io_selector_backend :epoll
    #
    # @see https://github.com/socketry/nio4r/blob/main/lib/nio/selector.rb
    #
    def io_selector_backend(backend)
      @options[:io_selector_backend] = backend.to_sym
    end

    # Ensures +STDOUT+ and +STDERR+ are immediately flushed to the underlying
    # operating system and are not buffered internally.
    #
    # The default is +true+.
    #
    # @example
    #   mutate_stdout_and_stderr_to_sync_on_write false
    #
    def mutate_stdout_and_stderr_to_sync_on_write(enabled=true)
      @options[:mutate_stdout_and_stderr_to_sync_on_write] = enabled
    end

    # Specify the maximum request payload size, in bytes. If the value of
    # the +Content-Length+ header exceeds this limit, an HTTP 413 status
    # code is returned.
    #
    # This limit is only applicable when the client sends a `Content-Length`
    # header, or `Transfer-Encoding` is `chunked`. Otherwise there is no
    # request body.
    #
    # The default is +nil+.
    #
    # @example
    #   http_content_length_limit 2_000_000_000
    #
    def http_content_length_limit(limit)
      @options[:http_content_length_limit] = limit
    end

    # Leave +rack.input+ unset for requests with no body, as Rack 3.1 allows,
    # instead of setting it to an empty stream. Apps then need to check for
    # +nil+ before reading it. Without this, an app that reads the empty stream
    # (+read+, +gets+, or +each+) under Rack 3.1 or later gets a deprecation
    # warning once per process, since leaving it unset will become the default
    # in a future major version. Has no effect with Rack before 3.1, which
    # requires +rack.input+.
    #
    # The default is +false+.
    #
    # @example
    #   nil_rack_input_on_empty_body
    #
    def nil_rack_input_on_empty_body(enabled = true)
      @options[:nil_rack_input_on_empty_body] = enabled
    end

    # The class or callable factory used to parse HTTP requests, instead of the
    # default `Puma::HttpParser` from Puma's `puma_http11` extension.
    #
    # Pass a class (instantiated with +new+ per connection), a callable object
    # responding to +call+, or a block that returns a new parser instance.
    # The parser instance must follow the same interface as `Puma::HttpParser`.
    #
    # The default is +nil+, which uses `Puma::HttpParser`.
    #
    # @example With a parser class
    #   require "puma/http1"
    #   http_parser Puma::HTTP1::Parser
    #
    # @example With a block factory
    #   http_parser { MyParser.new(max_header_size: 8192) }
    #
    def http_parser(parser = nil, &block)
      @options[:http_parser] = parser || block
    end

    # Supported http methods, which will replace `Puma::Const::SUPPORTED_HTTP_METHODS`.
    # The value of `:any` will allow all methods, otherwise, the value must be
    # an array of strings. Note that methods are all uppercase.
    #
    # `Puma::Const::SUPPORTED_HTTP_METHODS` is conservative, if you want a
    # complete set of methods, the methods defined by the
    # [IANA Method Registry](https://www.iana.org/assignments/http-methods/http-methods.xhtml)
    # are pre-defined as the constant `Puma::Const::IANA_HTTP_METHODS`.
    #
    # @note If the `methods` value is `:any`, no method check will be performed,
    #   similar to Puma v5 and earlier.
    #
    # @example Adds 'PROPFIND' to existing supported methods
    #   supported_http_methods(Puma::Const::SUPPORTED_HTTP_METHODS + ['PROPFIND'])
    # @example Restricts methods to the array elements
    #   supported_http_methods %w[HEAD GET POST PUT DELETE OPTIONS PROPFIND]
    # @example Restricts methods to the methods in the IANA Registry
    #   supported_http_methods Puma::Const::IANA_HTTP_METHODS
    # @example Allows any method
    #   supported_http_methods :any
    #
    def supported_http_methods(methods)
      if methods == :any
        @options[:supported_http_methods] = :any
      elsif Array === methods && methods == (ary = methods.grep(String).uniq) &&
        !ary.empty?
        @options[:supported_http_methods] = ary
      else
        raise "supported_http_methods must be ':any' or a unique array of strings"
      end
    end

    private

    # To avoid adding cert_pem and key_pem as URI params, we store them on the
    # options[:store] from where Puma binder knows how to find and extract them.
    #
    def add_pem_values_to_options_store(opts)
      return if defined?(JRUBY_VERSION)

      @options[:store] ||= []

      # Store cert_pem and key_pem to options[:store] if present
      [:cert, :key].each do |v|
        opt_key = :"#{v}_pem"
        if opts[opt_key]
          index = @options[:store].length
          @options[:store] << opts[opt_key]
          opts[v] = "store:#{index}"
        end
      end
    end

    def process_hook(options_key, key, block, cluster_only: false)
      raise ArgumentError, "expected #{options_key} to be given a block" unless block

      @config.hooks[options_key] = true

      @options[options_key] ||= []
      hook_options = { block: block, cluster_only: cluster_only }
      hook_options[:id] = if ON_WORKER_KEY.include?(key.class)
        key.to_sym
      elsif key.nil?
        nil
      else
        raise "'#{options_key}' key must be String or Symbol"
      end
      @options[options_key] << hook_options
    end
  end
end
