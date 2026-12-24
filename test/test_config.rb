# frozen_string_literal: true

require_relative "helper"

require "puma/configuration"
require 'puma/log_writer'
require 'rack'

class TestConfigFile < PumaTest
  parallelize_me!

  def test_default_mode
    conf = Puma::Configuration.new
    conf.clamp
    assert_equal :http, conf.options[:mode]
  end

  def test_default_max_threads
    max_threads = 16
    max_threads = 5 if RUBY_ENGINE.nil? || RUBY_ENGINE == 'ruby'
    conf = Puma::Configuration.new
    conf.clamp
    assert_equal max_threads, conf.options.default_options[:max_threads]
    assert_equal 25, conf.options.default_options[:shutdown_body_timeout]
  end

  def test_app_from_rackup
    if Rack.release >= '3'
      fn = "test/rackup/hello-bind_rack3.ru"
      bind = Puma::Configuration.default_tcp_bind
    else
      fn = "test/rackup/hello-bind.ru"
      bind = "tcp://127.0.0.1:9292"
    end

    conf = Puma::Configuration.new do |c|
      c.rackup fn
    end
    conf.clamp

    # suppress deprecation warning of Rack (>= 2.2.0)
    # > Parsing options from the first comment line is deprecated!\n
    assert_output(nil, nil) do
      conf.app
    end

    assert_equal [200, {"Content-Type"=>"text/plain"}, ["Hello World"]], conf.app.call({})

    assert_equal [bind], conf.options[:binds]
  end

  def test_app_from_app_DSL
    conf = Puma::Configuration.new do |c|
      c.load "test/config/app.rb"
    end
    conf.clamp

    app = conf.app

    assert_equal [200, {}, ["embedded app"]], app.call({})
  end

  def test_ssl_configuration_from_DSL
    skip_unless :ssl

    conf = Puma::Configuration.new do |config|
      config.load "test/config/ssl_config.rb"
    end

    conf.clamp

    bind_configuration = conf.options.file_options[:binds].first
    app = conf.app

    assert bind_configuration =~ %r{ca=.*ca.crt}
    assert bind_configuration&.include?('verify_mode=peer')

    assert_equal [200, {}, ["embedded app"]], app.call({})
  end

  def test_ssl_self_signed_configuration_from_DSL
    skip_if :jruby
    skip_unless :ssl

    conf = Puma::Configuration.new do |config|
      config.load "test/config/ssl_self_signed_config.rb"
    end

    conf.clamp

    ssl_binding = "ssl://0.0.0.0:9292?&verify_mode=none"
    assert_equal [ssl_binding], conf.options[:binds]
  end

  def test_ssl_bind
    skip_if :jruby
    skip_unless :ssl

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "/path/to/cert",
        key: "/path/to/key",
        verify_mode: "the_verify_mode",
      }
    end

    conf.clamp

    ssl_binding = "ssl://0.0.0.0:9292?cert=%2Fpath%2Fto%2Fcert&key=%2Fpath%2Fto%2Fkey&verify_mode=the_verify_mode"
    assert_equal [ssl_binding], conf.options[:binds]
  end

  def test_ssl_bind_with_escaped_filenames
    skip_if :jruby
    skip_unless :ssl

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "/path/to/cert+1",
        ca: "/path/to/ca+1",
        key: "/path/to/key+1",
        verify_mode: :peer
      }
    end

    conf.clamp

    ssl_binding = "ssl://0.0.0.0:9292?cert=%2Fpath%2Fto%2Fcert%2B1&key=%2Fpath%2Fto%2Fkey%2B1&verify_mode=peer&ca=%2Fpath%2Fto%2Fca%2B1"
    assert_equal [ssl_binding], conf.options[:binds]
  end

  def test_ssl_bind_with_cert_and_key_pem
    skip_if :jruby
    skip_unless :ssl

    cert_path = File.expand_path "ssl/client_certs", __dir__
    cert_pem = File.read("#{cert_path}/server.crt")
    key_pem = File.read("#{cert_path}/server.key")

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert_pem: cert_pem,
        key_pem: key_pem,
        verify_mode: "the_verify_mode",
      }
    end

    conf.clamp

    ssl_binding = "ssl://0.0.0.0:9292?cert=store%3A0&key=store%3A1&verify_mode=the_verify_mode"
    assert_equal [ssl_binding], conf.options[:binds]
  end

  def test_ssl_bind_with_backlog
    skip_unless :ssl

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        backlog: "2048",
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert ssl_binding.include?('&backlog=2048')
  end

  def test_ssl_bind_with_low_latency_true
    skip_unless :ssl
    skip_if :jruby

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        low_latency: true
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert ssl_binding.include?('&low_latency=true')
  end

  def test_ssl_bind_with_low_latency_false
    skip_unless :ssl
    skip_if :jruby

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        low_latency: false
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert ssl_binding.include?('&low_latency=false')
  end

  def test_ssl_bind_jruby
    skip_unless :jruby
    skip_unless :ssl

    ciphers = "TLS_DHE_RSA_WITH_AES_128_CBC_SHA,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
          keystore: "/path/to/keystore",
          keystore_pass: "password",
          cipher_suites: ciphers,
          protocols: 'TLSv1.2',
          verify_mode: "the_verify_mode"
      }
    end

    conf.clamp

    ssl_binding = "ssl://0.0.0.0:9292?keystore=/path/to/keystore" \
      "&keystore-pass=password&cipher_suites=#{ciphers}&protocols=TLSv1.2" \
      "&verify_mode=the_verify_mode"
    assert_equal [ssl_binding], conf.options[:binds]
  end

  def test_ssl_bind_jruby_with_ssl_cipher_list
    skip_unless :jruby
    skip_unless :ssl

    cipher_list = "TLS_DHE_RSA_WITH_AES_128_CBC_SHA,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        keystore: "/path/to/keystore",
        keystore_pass: "password",
        ssl_cipher_list: cipher_list,
        verify_mode: "the_verify_mode"
      }
    end

    conf.clamp

    ssl_binding = "ssl://0.0.0.0:9292?keystore=/path/to/keystore" \
      "&keystore-pass=password&ssl_cipher_list=#{cipher_list}" \
      "&verify_mode=the_verify_mode"
    assert_equal [ssl_binding], conf.options[:binds]
  end

  def test_ssl_bind_jruby_with_truststore
    skip_unless :jruby
    skip_unless :ssl

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
          keystore: "/path/to/keystore",
          keystore_type: "pkcs12",
          keystore_pass: "password",
          truststore: "default",
          truststore_type: "jks",
          verify_mode: "none"
      }
    end

    conf.clamp

    ssl_binding = "ssl://0.0.0.0:9292?keystore=/path/to/keystore" \
      "&keystore-pass=password&keystore-type=pkcs12" \
      "&truststore=default&truststore-type=jks" \
      "&verify_mode=none"
    assert_equal [ssl_binding], conf.options[:binds]
  end

  def test_ssl_bind_no_tlsv1_1
    skip_if :jruby
    skip_unless :ssl

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "/path/to/cert",
        key: "/path/to/key",
        verify_mode: "the_verify_mode",
        no_tlsv1_1: true
      }
    end

    conf.clamp

    ssl_binding = "ssl://0.0.0.0:9292?cert=%2Fpath%2Fto%2Fcert&key=%2Fpath%2Fto%2Fkey&verify_mode=the_verify_mode&no_tlsv1_1=true"
    assert_equal [ssl_binding], conf.options[:binds]
  end

  def test_ssl_bind_with_cipher_filter
    skip_if :jruby
    skip_unless :ssl

    cipher_filter = "!aNULL:AES+SHA"
    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "cert",
        key: "key",
        ssl_cipher_filter: cipher_filter,
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert ssl_binding.include?("&ssl_cipher_filter=#{cipher_filter}")
  end

  def test_ssl_bind_with_ciphersuites
    skip_if :jruby
    skip_unless :ssl
    skip('Requires TLSv1.3') unless Puma::MiniSSL::HAS_TLS1_3

    ciphersuites = "TLS_AES_256_GCM_SHA384:TLS_AES_128_GCM_SHA256"
    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "cert",
        key: "key",
        ssl_ciphersuites: ciphersuites,
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert ssl_binding.include?("&ssl_ciphersuites=#{ciphersuites}")
  end

  def test_ssl_bind_with_ssl_groups
    skip_if :jruby
    skip_unless :ssl

    groups = "X25519MLKEM768:X25519:prime256v1"
    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "cert",
        key: "key",
        ssl_groups: groups,
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert ssl_binding.include?("&ssl_groups=#{Puma::Util.escape(groups)}")
  end

  def test_ssl_bind_with_ssl_groups_array
    skip_if :jruby
    skip_unless :ssl

    groups = %w[X25519MLKEM768 X25519 prime256v1]
    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "cert",
        key: "key",
        ssl_groups: groups,
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert ssl_binding.include?("&ssl_groups=#{Puma::Util.escape(groups.join(':'))}")
  end

  def test_ssl_bind_with_verification_flags
    skip_if :jruby
    skip_unless :ssl

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "cert",
        key: "key",
        verification_flags: ["TRUSTED_FIRST", "NO_CHECK_TIME"]
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert ssl_binding.include?("&verification_flags=TRUSTED_FIRST,NO_CHECK_TIME")
  end

  def test_ssl_bind_with_ca
    skip_unless :ssl

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "9292", {
        cert: "/path/to/cert",
        ca: "/path/to/ca",
        key: "/path/to/key",
        verify_mode: :peer,
      }
    end

    conf.clamp

    ssl_binding = conf.options[:binds].first
    assert_includes ssl_binding, Puma::Util.escape("/path/to/ca")
    assert_includes ssl_binding, "verify_mode=peer"
  end

  def test_lowlevel_error_handler_DSL
    conf = Puma::Configuration.new do |c|
      c.load "test/config/app.rb"
    end
    conf.clamp

    app = conf.options[:lowlevel_error_handler]

    assert_equal [200, {}, ["error page"]], app.call({})
  end

  def test_continue_callback_DSL
    conf = Puma::Configuration.new do |c|
      c.continue_callback { |env| env['PATH_INFO'] == '/upload' ? [307, {}, []] : false }
    end
    conf.clamp

    callback = conf.options[:continue_callback]

    assert_equal [307, {}, []], callback.call('PATH_INFO' => '/upload')
    assert_equal false, callback.call('PATH_INFO' => '/')
  end

  def test_continue_callback_DSL_requires_a_callable
    error = assert_raises(RuntimeError) do
      Puma::Configuration.new { |c| c.continue_callback }.clamp
    end
    assert_match "#call'able", error.message
  end

  def test_allow_users_to_override_default_options
    conf = Puma::Configuration.new(restart_cmd: 'bin/rails server')
    conf.clamp

    assert_equal 'bin/rails server', conf.options[:restart_cmd]
  end

  def test_overwrite_options
    conf = Puma::Configuration.new do |c|
      c.workers 3
    end
    conf.clamp

    assert_equal conf.options[:workers], 3
    conf.options[:workers] += 1
    assert_equal conf.options[:workers], 4
  end

  def test_explicit_config_files
    conf = Puma::Configuration.new(config_files: ['test/config/settings.rb'])
    conf.clamp
    assert_match(/:3000$/, conf.options[:binds].first)
  end

  def test_plugin_with_config_keeps_the_files_settings
    Puma::Plugins.register 'test_config_hook', Class.new(Puma::Plugin) {
      def config(dsl)
        dsl.workers 2
      end
    }

    conf = Puma::Configuration.new(config_files: ['test/config/plugin_with_config.rb'])
    conf.clamp

    assert_equal 5, conf.options[:min_threads]
    assert_equal 5, conf.options[:max_threads]
    assert_match(/:3001$/, conf.options[:binds].first)
    assert_equal 2, conf.options[:workers]
  end

  def test_parameters_overwrite_files
    conf = Puma::Configuration.new(config_files: ['test/config/settings.rb']) do |c|
      c.port 3030
    end
    conf.clamp

    assert_match(/:3030$/, conf.options[:binds].first)
    assert_equal 3, conf.options[:min_threads]
    assert_equal 5, conf.options[:max_threads]
  end

  def test_config_files_default
    conf = Puma::Configuration.new
    conf.clamp

    assert_equal [nil], conf.config_files
  end

  def test_config_files_with_dash
    conf = Puma::Configuration.new(config_files: ['-'])
    conf.clamp

    assert_equal [], conf.config_files
  end

  def test_config_files_with_existing_path
    conf = Puma::Configuration.new(config_files: ['test/config/settings.rb'])
    conf.clamp

    assert_equal ['test/config/settings.rb'], conf.config_files
  end

  def test_config_files_with_non_existing_path
    conf = Puma::Configuration.new(config_files: ['test/config/typo/settings.rb'])
    assert_raises Errno::ENOENT do
      conf.clamp
    end
  end

  def test_config_files_with_integer_convert
    conf = Puma::Configuration.new(config_files: ['test/config/with_integer_convert.rb'])
    conf.clamp

    assert_equal 6, conf.options[:persistent_timeout]
    assert_equal 3, conf.options[:first_data_timeout]
    assert_equal 7.0, conf.options[:shutdown_body_timeout]
    assert_equal 2, conf.options[:workers]
    assert_equal 4, conf.options[:min_threads]
    assert_equal 8, conf.options[:max_threads]
    assert_equal 90, conf.options[:worker_timeout]
    assert_equal 120, conf.options[:worker_boot_timeout]
    assert_equal 150, conf.options[:worker_shutdown_timeout]
  end

  def test_worker_check_interval_accepts_float
    conf = Puma::Configuration.new { |c| c.worker_check_interval 0.1 }
    conf.clamp
    assert_equal 0.1, conf.options[:worker_check_interval]
  end

  def test_worker_check_interval_accepts_float_string
    conf = Puma::Configuration.new { |c| c.worker_check_interval "0.5" }
    conf.clamp
    assert_equal 0.5, conf.options[:worker_check_interval]
  end

  def test_config_files_max_keep_alive_infinity
    conf = Puma::Configuration.new(config_files: ['test/config/max_keep_alive_infinity.rb']) do
    end
    conf.clamp

    assert_equal Float::INFINITY, conf.options[:max_keep_alive]
  end

  def test_config_max_keep_alive_infinity
    conf = Puma::Configuration.new(config_files: ['test/config/max_keep_alive_infinity.rb']) do
    end
    conf.clamp

    assert_equal Float::INFINITY, conf.options[:max_keep_alive]
  end

  def test_config_files_with_symbol_convert
    conf = Puma::Configuration.new(config_files: ['test/config/with_symbol_convert.rb'])
    conf.clamp

    assert_equal :ruby, conf.options[:io_selector_backend]
  end

  def test_config_raise_exception_on_sigterm
    conf = Puma::Configuration.new do |c|
      c.raise_exception_on_sigterm false
    end
    conf.clamp

    assert_equal conf.options[:raise_exception_on_sigterm], false
    conf.options[:raise_exception_on_sigterm] = true
    assert_equal conf.options[:raise_exception_on_sigterm], true
  end

  def test_mold_worker_and_fork_worker_from_separate_sources_raise
    conf = Puma::Configuration.new(config_files: ["test/config/fork_worker.rb"], mold_worker: [1000])

    error = assert_raises(RuntimeError) { conf.clamp }
    assert_equal "fork_worker and mold_worker cannot be used together", error.message
  end

  def test_mold_worker_and_fork_worker_from_cluster_hook_raise
    conf = Puma::Configuration.new do |c|
      c.workers 2
      c.mold_worker
      c.cluster { c.fork_worker }
    end

    error = assert_raises(RuntimeError) { conf.clamp }
    assert_equal "fork_worker and mold_worker cannot be used together", error.message
  end

  def test_single_without_block_raises_error
    conf = Puma::Configuration.new do |c|
      assert_raises(ArgumentError, "`single` must be called with a block") do
        c.single
      end
    end
    conf.clamp
  end

  def test_cluster_without_block_raises_error
    conf = Puma::Configuration.new do |c|
      assert_raises(ArgumentError, "`cluster` must be called with a block") do
        c.cluster
      end
    end
    conf.clamp
  end

  def test_run_mode_hooks_with_unspecified_workers
    evals = []
    conf = Puma::Configuration.new do |c|
      c.single { evals << :single }
      c.cluster { evals << :cluster }
    end
    conf.clamp
    assert_equal [:single], evals
  end

  def test_run_mode_hooks_with_zero_workers
    evals = []
    conf = Puma::Configuration.new do |c|
      c.workers 0
      c.single { evals << :single }
      c.cluster { evals << :cluster }
    end
    conf.clamp
    assert_equal [:single], evals
  end

  def test_run_mode_hooks_with_positive_workers
    evals = []
    conf = Puma::Configuration.new do |c|
      c.workers 2
      c.single { evals << :single }
      c.cluster { evals << :cluster }
    end
    conf.clamp
    assert_equal [:cluster], evals
  end

  def test_run_mode_hooks_with_positive_workers_after_hooks
    evals = []
    conf = Puma::Configuration.new do |c|
      c.single { evals << :single }
      c.cluster { evals << :cluster }
      c.workers 2
    end
    conf.clamp
    assert_equal [:cluster], evals
  end

  def test_run_mode_hooks_with_workers_overwritten
    evals = []
    conf = Puma::Configuration.new do |c|
      c.workers 2
      c.single { evals << :single }
      c.cluster { evals << :cluster }
      c.workers 0
    end
    conf.clamp
    assert_equal [:single], evals
  end

  def test_run_mode_hooks_with_workers_overwritten_in_hook
    error = assert_raises RuntimeError do
      conf = Puma::Configuration.new do |c|
        c.workers 2
        c.cluster { c.workers 0 }
      end
      conf.clamp
    end
    assert_equal "Cannot change the number of workers inside a cluster configuration hook", error.message
  end

  def test_run_mode_hooks_with_workers_duplicated_in_hook
    evals = []
    conf = Puma::Configuration.new do |c|
      c.workers 2
      c.single { evals << :single }
      c.cluster do
        c.workers 2
        evals << :cluster
      end
    end
    conf.clamp
    assert_equal [:cluster], evals
  end

  def test_run_mode_hooks_with_multiple_hooks
    evals = []
    conf = Puma::Configuration.new do |c|
      c.workers 2
      c.single { evals << :single_1 }
      c.cluster { evals << :cluster_1 }
      c.single { evals << :single_2 }
      c.cluster { evals << :cluster_2 }
    end
    conf.clamp
    assert_equal [:cluster_1, :cluster_2], evals
  end

  def test_run_hooks_before_restart_hook
    assert_run_hooks :before_restart
    assert_run_hooks :before_restart, configured_with: :before_restart
    assert_raise_on_hooks_without_block :before_restart
  end

  def test_run_hooks_before_worker_fork
    assert_run_hooks :before_worker_fork, configured_with: :before_worker_fork

    assert_raise_on_hooks_without_block :before_worker_fork
    assert_warning_for_hooks_defined_in_single_mode :before_worker_fork
  end

  def test_run_hooks_after_worker_fork
    assert_run_hooks :after_worker_fork

    assert_raise_on_hooks_without_block :after_worker_fork
    assert_warning_for_hooks_defined_in_single_mode :after_worker_fork
  end

  def test_run_hooks_before_worker_boot
    assert_run_hooks :before_worker_boot
    assert_run_hooks :before_worker_boot, configured_with: :before_worker_boot

    assert_raise_on_hooks_without_block :before_worker_boot
    assert_warning_for_hooks_defined_in_single_mode :before_worker_boot
  end

  def test_run_hooks_before_worker_shutdown
    assert_run_hooks :before_worker_shutdown
    assert_run_hooks :before_worker_shutdown, configured_with: :before_worker_shutdown

    assert_raise_on_hooks_without_block :before_worker_shutdown
    assert_warning_for_hooks_defined_in_single_mode :before_worker_shutdown
  end

  def test_run_hooks_before_fork
    assert_run_hooks :before_fork

    assert_raise_on_hooks_without_block :before_fork
    assert_warning_for_hooks_defined_in_single_mode :before_fork
  end

  def test_run_hooks_before_refork
    assert_run_hooks :before_refork
    assert_run_hooks :before_refork, configured_with: :before_refork

    assert_raise_on_hooks_without_block :before_refork
    assert_warning_for_hooks_defined_in_single_mode :before_refork
  end

  def test_run_hooks_after_mold_promotion
    assert_run_hooks :after_mold_promotion

    assert_raise_on_hooks_without_block :after_mold_promotion
    assert_warning_for_hooks_defined_in_single_mode :after_mold_promotion
  end

  def test_run_hooks_before_mold_shutdown
    assert_run_hooks :before_mold_shutdown

    assert_raise_on_hooks_without_block :before_mold_shutdown
    assert_warning_for_hooks_defined_in_single_mode :before_mold_shutdown
  end

  def test_run_hooks_before_thread_start
    assert_run_hooks :before_thread_start
    assert_run_hooks :before_thread_start, configured_with: :before_thread_start
    assert_raise_on_hooks_without_block :before_thread_start
  end

  def test_run_hooks_before_thread_exit
    assert_run_hooks :before_thread_exit
    assert_run_hooks :before_thread_exit, configured_with: :before_thread_exit
    assert_raise_on_hooks_without_block :before_thread_exit
  end

  def test_run_hooks_out_of_band
    assert_run_hooks :out_of_band

    assert_raise_on_hooks_without_block :out_of_band
  end

  def test_run_hooks_and_exception
    conf = Puma::Configuration.new do |c|
      c.before_restart do |a|
        raise RuntimeError, 'Error from hook'
      end
    end
    conf.clamp
    log_writer = Puma::LogWriter.strings

    conf.run_hooks(:before_restart, 'ARG', log_writer)
    expected = /WARNING hook before_restart failed with exception \(RuntimeError\) Error from hook/
    assert_match expected, log_writer.stdout.string
  end

  def test_hook_error_handler_replaces_default_logging
    seen = []
    conf = hook_error_conf ->(err, hook) { seen << [err.message, hook] }
    log_writer = Puma::LogWriter.strings

    conf.run_hooks(:before_restart, 'ARG', log_writer)

    assert_equal [['Error from hook', :before_restart]], seen
    refute_match(/WARNING hook/, log_writer.stdout.string)
  end

  def test_hook_error_handler_can_reraise
    conf = hook_error_conf ->(err, _hook) { raise err }

    error = assert_raises RuntimeError do
      conf.run_hooks(:before_restart, 'ARG', Puma::LogWriter.strings)
    end
    assert_equal 'Error from hook', error.message
  end

  def test_config_does_not_load_workers_by_default
    conf = Puma::Configuration.new
    conf.clamp
    assert_equal 0, conf.options.default_options[:workers]
  end

  def test_final_options_returns_merged_options
    conf = Puma::Configuration.new({ min_threads: 1, max_threads: 2 }, { min_threads: 2 })
    conf.clamp

    assert_equal 1, conf.final_options[:min_threads]
    assert_equal 2, conf.final_options[:max_threads]
  end

  def test_silence_single_worker_warning_default
    conf = Puma::Configuration.new
    conf.clamp

    assert_equal false, conf.options[:silence_single_worker_warning]
  end

  def test_silence_single_worker_warning_overwrite
    conf = Puma::Configuration.new do |c|
      c.silence_single_worker_warning
    end
    conf.clamp

    assert_equal true, conf.options[:silence_single_worker_warning]
  end

  def test_silence_fork_callback_warning_default
    conf = Puma::Configuration.new
    conf.clamp

    assert_equal false, conf.options[:silence_fork_callback_warning]
  end

  def test_silence_fork_callback_warning_overwrite
    conf = Puma::Configuration.new do |c|
      c.silence_fork_callback_warning
    end
    conf.clamp

    assert_equal true, conf.options[:silence_fork_callback_warning]
  end

  def test_allow_underscore_headers
    conf = Puma::Configuration.new
    conf.clamp

    assert_equal true, conf.options.default_options[:allow_underscore_headers]

    conf = Puma::Configuration.new do |c|
      c.allow_underscore_headers false
    end
    conf.clamp

    assert_equal false, conf.final_options[:allow_underscore_headers]
  end

  def test_http_content_length_limit
    conf = Puma::Configuration.new
    conf.clamp

    assert_nil conf.options.default_options[:http_content_length_limit]

    conf = Puma::Configuration.new({ http_content_length_limit: 10000})
    conf.clamp

    assert_equal 10000, conf.final_options[:http_content_length_limit]
  end

  def test_http_parser_defaults_to_nil
    conf = Puma::Configuration.new
    conf.clamp

    assert_nil conf.options.default_options[:http_parser]
    assert_nil conf.final_options[:http_parser]
  end

  def test_http_parser
    parser_class = Class.new
    conf = Puma::Configuration.new do |c|
      c.http_parser parser_class
    end
    conf.clamp

    assert_equal parser_class, conf.final_options[:http_parser]
  end

  def test_http_parser_block
    parser = Object.new
    conf = Puma::Configuration.new do |c|
      c.http_parser { parser }
    end
    conf.clamp

    assert_respond_to conf.final_options[:http_parser], :call
    assert_same parser, conf.final_options[:http_parser].call
  end

  def test_options_raises_not_clamped_error_when_not_clamped
    conf = Puma::Configuration.new

    error = assert_raises(Puma::Configuration::NotClampedError) do
      conf.options
    end

    assert_equal "ensure clamp is called before accessing options", error.message
  end

  def test_options_succeeds_when_clamped
    conf = Puma::Configuration.new
    refute conf.clamped?
    conf.clamp

    assert conf.clamped?
    assert_kind_of Puma::UserFileDefaultOptions, conf.options
  end

  def test_clamp_warns_if_called_twice
    conf = Puma::Configuration.new
    conf.clamp
    _, err = capture_io { conf.clamp }
    assert_match(/calling clamp multiple times is deprecated and will raise in Puma v9/, err)
  end

  def test_double_clamp_is_removed_in_v9
    refute_operator Gem::Version.new(Puma::Const::PUMA_VERSION), :>=, Gem::Version.new("9"),
      "Replace the deprecation warning in Configuration#clamp with a raise"
  end

  def test_config_files_raises_not_loaded_error_when_not_loaded
    conf = Puma::Configuration.new

    error = assert_raises(Puma::Configuration::NotLoadedError) do
      conf.config_files
    end

    assert_equal "ensure load is called before accessing config_files", error.message
  end

  def test_config_files_succeeds_when_clamped
    conf = Puma::Configuration.new
    conf.clamp

    assert_kind_of Array, conf.config_files
  end

  def test_config_does_not_preload_app_if_not_using_workers
    conf = Puma::Configuration.new({ workers: 0 })
    conf.clamp

    assert_equal false, conf.options.default_options[:preload_app]
  end

  def test_config_preloads_app_if_using_workers
    conf = Puma::Configuration.new({ workers: 2 })
    conf.clamp
    preload = Puma.forkable?

    assert_equal preload, conf.options.default_options[:preload_app]
  end

  def test_config_does_not_preload_app_if_using_workers_and_prune_bundler
    conf = Puma::Configuration.new({ workers: 2 }) do |c|
      c.prune_bundler
    end
    conf.clamp

    assert_equal false, conf.options.default_options[:preload_app]
  end

  def test_config_file_does_not_preload_app_if_not_using_workers
    conf = Puma::Configuration.new { |c| c.load 'test/config/workers_0.rb' }
    conf.clamp

    assert_equal false, conf.options.default_options[:preload_app]
  end

  def test_config_file_preloads_app_if_using_workers
    conf = Puma::Configuration.new { |c| c.load 'test/config/workers_2.rb' }
    conf.clamp
    preload = Puma.forkable?

    assert_equal preload, conf.options.default_options[:preload_app]
  end

  private

  def assert_run_hooks(hook_name, options = {})
    configured_with = options[:configured_with] || hook_name

    # test single, not an array
    messages = []
    conf = Puma::Configuration.new do |c|
      c.silence_fork_callback_warning
      c.send(configured_with) do |a|
        messages << "#{hook_name} is called with #{a}"
      end
    end
    conf.clamp

    conf.run_hooks(hook_name, 'ARG', Puma::LogWriter.strings)
    assert_equal ["#{hook_name} is called with ARG"], messages

    # test multiple
    messages = []
    conf = Puma::Configuration.new do |c|
      c.silence_fork_callback_warning

      c.send(configured_with) do |a|
        messages << "#{hook_name} is called with #{a} one time"
      end

      c.send(configured_with) do |a|
        messages << "#{hook_name} is called with #{a} a second time"
      end
    end
    conf.clamp

    conf.run_hooks(hook_name, 'ARG', Puma::LogWriter.strings)
    assert_equal ["#{hook_name} is called with ARG one time", "#{hook_name} is called with ARG a second time"], messages
  end

  def assert_raise_on_hooks_without_block(hook_name)
    error = assert_raises ArgumentError do
      Puma::Configuration.new { |c| c.send(hook_name) }.clamp
    end
    assert_equal "expected #{hook_name} to be given a block", error.message
  end

  def assert_warning_for_hooks_defined_in_single_mode(hook_name)
    out, _ = capture_io do
      conf = Puma::Configuration.new do |c|
        c.send(hook_name) do
          # noop
        end
      end
      conf.clamp
    end

    assert_match(/Warning: The code in the `#{hook_name}` block will not execute in the current Puma configuration/, out)
  end

  def hook_error_conf(handler)
    conf = Puma::Configuration.new do |c|
      c.hook_error_handler(&handler)
      c.before_restart { raise RuntimeError, 'Error from hook' }
    end
    conf.clamp
    conf
  end
end

# contains tests that cannot run parallel
class TestConfigFileSingle < PumaTest
  def test_custom_logger_from_DSL
    conf = Puma::Configuration.new { |c| c.load 'test/config/custom_logger.rb' }
    conf.clamp

    out, _ = capture_subprocess_io { conf.options[:custom_logger].write 'test' }

    assert_equal "Custom logging: test\n", out
  end

  def test_defaults_to_ipv4_when_non_loopback_ipv6_is_unavailable
    Socket.stub(:getifaddrs, []) do
      conf = Puma::Configuration.new
      conf.clamp

      assert_equal '0.0.0.0', conf.options.default_options[:tcp_host]
      assert_equal ['tcp://0.0.0.0:9292'], conf.options[:binds]
    end
  end

  def test_defaults_to_ipv6_when_non_loopback_ipv6_is_available
    ipv6_addr = Object.new
    ipv6_addr.define_singleton_method(:ipv6?) { true }
    ipv6_addr.define_singleton_method(:ipv6_loopback?) { false }

    ifaddr = Struct.new(:addr).new(ipv6_addr)

    Socket.stub(:getifaddrs, [ifaddr]) do
      conf = Puma::Configuration.new
      conf.clamp

      assert_equal '::', conf.options.default_options[:tcp_host]
      assert_equal ['tcp://[::]:9292'], conf.options[:binds]
    end
  end

  def test_rewrites_unspecified_ipv6_bind_to_ipv4_and_logs_warning_when_ipv6_is_unavailable
    Socket.stub(:getifaddrs, []) do
      conf = Puma::Configuration.new do |config|
        config.bind 'tcp://[::]:9292'
      end

      _out, err = capture_io do
        conf.clamp
      end

      assert_equal ['tcp://0.0.0.0:9292'], conf.options[:binds]
      assert_match(/WARNING: IPv6 bind requested/, err)
    end
  end
end

# Thread unsafe modification of ENV
class TestEnvModifificationConfig < PumaTest
  def test_double_bind_port
    port = (rand(10_000) + 30_000).to_s
    host = Puma::Configuration.default_tcp_host
    host_uri = host.include?(':') ? "[#{host}]" : host
    env = { "PORT" => port }

    conf = Puma::Configuration.new({}, {}, env) do |user_config, file_config, default_config|
      user_config.bind "tcp://#{host_uri}:#{port}"
      file_config.load "test/config/app.rb"
    end
    conf.clamp

    assert_equal ["tcp://#{host_uri}:#{port}"], conf.options[:binds]
  end
end

class TestConfigEnvVariables < PumaTest
  def test_config_loads_correct_persistent_timeout
    conf = Puma::Configuration.new
    conf.clamp
    assert_equal 65, conf.options.default_options[:persistent_timeout]

    env = { "PUMA_PERSISTENT_TIMEOUT" => "95" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal 95, conf.options.default_options[:persistent_timeout]
  end

  def test_config_loads_correct_min_threads
    conf = Puma::Configuration.new
    conf.clamp
    assert_equal 0, conf.options.default_options[:min_threads]

    env = { "MIN_THREADS" => "7" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal 7, conf.options.default_options[:min_threads]

    env = { "PUMA_MIN_THREADS" => "8" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal 8, conf.options.default_options[:min_threads]

    env = { "PUMA_MIN_THREADS" => "" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal 0, conf.options.default_options[:min_threads]
  end

  def test_config_loads_correct_max_threads
    default_max_threads = Puma.mri? ? 5 : 16
    conf = Puma::Configuration.new
    conf.clamp
    assert_equal default_max_threads, conf.options.default_options[:max_threads]

    env = { "MAX_THREADS" => "7" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal 7, conf.options.default_options[:max_threads]

    env = { "PUMA_MAX_THREADS" => "8" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal 8, conf.options.default_options[:max_threads]

    env = { "PUMA_MAX_THREADS" => "" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal default_max_threads, conf.options.default_options[:max_threads]
  end

  def test_config_workers_auto_from_dsl_and_env
    require 'concurrent/utility/processor_counter'

    Concurrent.stub(:available_processor_count, 5) do
      conf = Puma::Configuration.new
      conf.configure { |c| c.workers :auto }
      conf.clamp
      assert_equal 5, conf.options[:workers]
    end

    Concurrent.stub(:available_processor_count, 1.7) do
      conf = Puma::Configuration.new({}, {}, { "WEB_CONCURRENCY" => "auto" })
      conf.clamp
      assert_equal 1, conf.options.default_options[:workers]
    end
  end

  def test_config_workers_auto_requires_concurrent_ruby
    conf = Puma::Configuration.new

    def conf.require(path)
      raise LoadError, "Mocking system where concurrent-ruby is not available" if path == 'concurrent/utility/processor_counter'
      super(path)
    end

    _, err = capture_io do
      assert_raises(LoadError) { conf.configure { |c| c.workers :auto } }
    end
    assert_includes err, 'Please add "concurrent-ruby" to your Gemfile'
  end

  def test_config_workers_rejects_unknown_symbol
    conf = Puma::Configuration.new
    error = assert_raises(ArgumentError) { conf.configure { |c| c.workers :boom } }
    assert_includes error.message, 'Integer or :auto'
  end

  def test_config_loads_workers_from_env
    env = { "WEB_CONCURRENCY" => "9" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal 9, conf.options.default_options[:workers]
  end

  def test_config_ignores_blank_workers_from_env
    [nil, '', ' ', " \n ", " \t "].each do |wc|
      env = { "WEB_CONCURRENCY" => wc }
      conf = Puma::Configuration.new({}, {}, env)
      conf.clamp
      assert_equal 0, conf.options.default_options[:workers]
    end
  end

  def test_config_does_not_preload_app_if_not_using_workers
    env = { "WEB_CONCURRENCY" => "0" }
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal false, conf.options.default_options[:preload_app]
  end

  def test_config_preloads_app_if_using_workers
    env = { "WEB_CONCURRENCY" => "2" }
    preload = Puma.forkable?
    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp
    assert_equal preload, conf.options.default_options[:preload_app]
  end

  def test_run_mode_hooks_with_unspecified_workers
    evals = []
    conf = Puma::Configuration.new do |c|
      c.single { evals << :single }
      c.cluster { evals << :cluster }
    end
    conf.clamp
    assert_equal [:single], evals
  end

  def test_run_mode_hooks_with_blank_workers
    evals = []
    env = { "WEB_CONCURRENCY" => "" }
    conf = Puma::Configuration.new({}, {}, env) do |c|
      c.single { evals << :single }
      c.cluster { evals << :cluster }
    end
    conf.clamp
    assert_equal [:single], evals
  end

  def test_run_mode_hooks_with_zero_workers
    evals = []
    env = { "WEB_CONCURRENCY" => "0" }
    conf = Puma::Configuration.new({}, {}, env) do |c|
      c.single { evals << :single }
      c.cluster { evals << :cluster }
    end
    conf.clamp
    assert_equal [:single], evals
  end

  def test_run_mode_hooks_with_positive_workers
    evals = []
    env = { "WEB_CONCURRENCY" => "2" }
    conf = Puma::Configuration.new({}, {}, env) do |c|
      c.single { evals << :single }
      c.cluster { evals << :cluster }
    end
    conf.clamp
    assert_equal [:cluster], evals
  end

  def test_run_mode_hooks_with_positive_workers_after_hooks
    evals = []
    conf = Puma::Configuration.new do |c, _, d|
      c.single { evals << :single }
      c.cluster { evals << :cluster }
      d.workers 2
    end
    conf.clamp
    assert_equal [:cluster], evals
  end

  def test_run_mode_hooks_with_workers_overwritten
    evals = []
    env = { "WEB_CONCURRENCY" => "2" }
    conf = Puma::Configuration.new({}, {}, env) do |c, _, d|
      c.single { evals << :single }
      c.cluster { evals << :cluster }
      d.workers 0
    end
    conf.clamp
    assert_equal [:single], evals
  end

  def test_run_mode_hooks_with_workers_overwritten_in_hook
    error = assert_raises RuntimeError do
      env = { "WEB_CONCURRENCY" => "2" }
      conf = Puma::Configuration.new({}, {}, env) do |c, _, d|
        c.cluster { d.workers 0 }
      end
      conf.clamp
    end
    assert_equal "Cannot change the number of workers inside a cluster configuration hook", error.message
  end

  def test_run_mode_hooks_with_workers_duplicated_in_hook
    evals = []
    env = { "WEB_CONCURRENCY" => "2" }
    conf = Puma::Configuration.new({}, {}, env) do |c, _, d|
      c.single { evals << :single }
      c.cluster do
        d.workers 2
        evals << :cluster
      end
    end
    conf.clamp
    assert_equal [:cluster], evals
  end

  def test_run_mode_hooks_with_multiple_hooks
    evals = []
    env = { "WEB_CONCURRENCY" => "2" }
    conf = Puma::Configuration.new({}, {}, env) do |c|
      c.single { evals << :single_1 }
      c.cluster { evals << :cluster_1 }
      c.single { evals << :single_2 }
      c.cluster { evals << :cluster_2 }
    end
    conf.clamp
    assert_equal [:cluster_1, :cluster_2], evals
  end
end

class TestConfigFileWithFakeEnv < PumaTest
  def setup
    FileUtils.mkpath("config/puma")
    File.write("config/puma/fake-env.rb", "")
  end

  def teardown
    FileUtils.rm_r("config/puma")
  end

  def test_config_files_with_app_env
    env = { 'APP_ENV' => 'fake-env' }

    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp

    assert_equal ['config/puma/fake-env.rb'], conf.config_files
  end

  def test_config_files_with_rack_env
    env = { 'RACK_ENV' => 'fake-env' }

    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp

    assert_equal ['config/puma/fake-env.rb'], conf.config_files
  end

  def test_config_files_with_rails_env
    env = { 'RAILS_ENV' => 'fake-env', 'RACK_ENV' => nil }

    conf = Puma::Configuration.new({}, {}, env)
    conf.clamp

    assert_equal ['config/puma/fake-env.rb'], conf.config_files
  end

  def test_config_files_with_specified_environment
    conf = Puma::Configuration.new do |c|
      c.environment 'fake-env'
    end
    conf.clamp

    assert_equal ['config/puma/fake-env.rb'], conf.config_files
  end

  def test_enable_keep_alives_by_default
    conf = Puma::Configuration.new
    conf.clamp

    assert_equal conf.options[:enable_keep_alives], true
  end

  def test_enable_keep_alives_true
    conf = Puma::Configuration.new do |c|
      c.enable_keep_alives true
    end
    conf.clamp

    assert_equal conf.options[:enable_keep_alives], true
  end

  def test_enable_keep_alives_false
    conf = Puma::Configuration.new do |c|
      c.enable_keep_alives false
    end
    conf.clamp

    assert_equal conf.options[:enable_keep_alives], false
  end

  def test_on_booted_deprecated_alias_works
    ran = false
    err = capture_io do
      conf = Puma::Configuration.new do |c|
        c.on_booted { ran = true }
      end
      conf.clamp

      conf.events.fire_after_booted!
    end.last

    assert_match(/Use 'after_booted', 'on_booted' is deprecated and will be removed in Puma v9/, err)
    assert ran, "on_booted callback should have run"
  end

  def test_on_restart_deprecated_alias_works
    ran = false
    err = capture_io do
      conf = Puma::Configuration.new do |c|
        c.on_restart { ran = true }
      end
      conf.clamp

      conf.run_hooks(:before_restart, 'ARG', Puma::LogWriter.strings)
    end.last

    assert_match(/Use 'before_restart', 'on_restart' is deprecated and will be removed in Puma v9/, err)
    assert ran, "on_restart callback should have run"
  end

  def test_on_stopped_deprecated_alias_works
    ran = false
    err = capture_io do
      conf = Puma::Configuration.new do |c|
        c.on_stopped { ran = true }
      end
      conf.clamp

      conf.events.fire_after_stopped!
    end.last

    assert_match(/Use 'after_stopped', 'on_stopped' is deprecated and will be removed in Puma v9/, err)
    assert ran, "on_stopped callback should have run"
  end

  def test_after_worker_boot_deprecated_alias_works
    ran = false
    err = capture_io do
      conf = Puma::Configuration.new do |c|
        c.silence_fork_callback_warning
        c.after_worker_boot { ran = true }
      end
      conf.clamp

      conf.run_hooks(:after_worker_fork, 'ARG', Puma::LogWriter.strings)
    end.last

    assert_match(/Use 'after_worker_fork', 'after_worker_boot' is deprecated and will be removed in Puma v9/, err)
    assert ran, "after_worker_boot callback should have run"
  end

  def test_plugin_config_preserves_existing_options
    plugin_class = Class.new(Puma::Plugin) do
      def config(dsl)
        dsl.tag 'from-plugin'
      end
    end

    Puma::Plugins.register('config_preserves_options_test', plugin_class)
    conf = Puma::Configuration.new do |c|
      c.workers 2
      c.plugin 'config_preserves_options_test'
    end
    conf.clamp

    assert_equal 2, conf.options[:workers]
    assert_equal 'from-plugin', conf.options[:tag]
  ensure
    Puma::Plugins.instance_variable_get(:@plugins).delete('config_preserves_options_test')
  end

  def test_activate_control_app_data_token
    conf = Puma::Configuration.new do |c|
      c.activate_control_app 'tcp://127.0.0.1:9293', auth_token: 'admin', data_token: 'readonly'
    end
    conf.clamp

    assert_equal 'admin', conf.options[:control_auth_token]
    assert_equal 'readonly', conf.options[:control_data_token]

    conf_none = Puma::Configuration.new do |c|
      c.activate_control_app 'tcp://127.0.0.1:9293', auth_token: 'admin', data_token: :none
    end
    conf_none.clamp

    assert_equal 'admin', conf_none.options[:control_auth_token]
    assert_equal :none, conf_none.options[:control_data_token]

    conf_none_str = Puma::Configuration.new do |c|
      c.activate_control_app 'tcp://127.0.0.1:9293', auth_token: 'admin', data_token: 'none'
    end
    conf_none_str.clamp

    assert_equal 'admin', conf_none_str.options[:control_auth_token]
    assert_equal 'none', conf_none_str.options[:control_data_token]
  end

  def test_rewrite_unavailable_ipv6_binds_does_not_promote_default_binds_to_user_options
    Puma::Configuration.stub(:ipv6_interface_available?, false) do
      conf = Puma::Configuration.new
      conf.clamp

      assert_nil conf.options.user_options[:binds]
      conf.options.file_options[:binds] = ["tcp://127.0.0.1:9292"]
      assert_equal ["tcp://127.0.0.1:9292"], conf.options[:binds]
    end
  end

  def test_set_remote_address_proxy_protocol_emits_deprecation_warning
    _, err = capture_io do
      conf = Puma::Configuration.new do |c|
        c.set_remote_address proxy_protocol: :v1
      end
      conf.clamp
      assert_equal :proxy_protocol, conf.options[:remote_address]
      assert_equal :v1, conf.options[:remote_address_proxy_protocol]
    end

    assert_match(/`set_remote_address proxy_protocol: :v1` is deprecated and will be removed in Puma v9/, err)
    assert_match(/proxy_protocol=v1/, err)
  end

  def test_set_remote_address_header_emits_deprecation_warning
    _, err = capture_io do
      conf = Puma::Configuration.new do |c|
        c.set_remote_address header: "X-Real-IP"
      end
      conf.clamp
      assert_equal :header, conf.options[:remote_address]
      assert_equal "HTTP_X_REAL_IP", conf.options[:remote_address_header]
    end

    assert_match(/`set_remote_address header:` is deprecated and will be removed in Puma v9/, err)
    assert_match(/Rack::Request#ip/, err)

    _, err_socket = capture_io do
      conf = Puma::Configuration.new do |c|
        c.set_remote_address :socket
      end
      conf.clamp
    end
    assert_empty err_socket
  end

  def test_fork_worker_and_refork_hooks_emit_deprecation_warnings
    _, err = capture_io do
      conf = Puma::Configuration.new do |c|
        c.workers 2
        c.fork_worker 500
        c.before_refork { }
        c.on_refork { }
        c.after_refork { }
      end
      conf.clamp
    end

    assert_match(/`fork_worker` \(`-f` \/ `--fork-worker`\) is deprecated.*`mold_worker`/m, err)
    assert_match(/Use 'after_mold_promotion', 'before_refork' is deprecated and will be removed in Puma v9/, err)
    assert_match(/Use 'after_mold_promotion', 'on_refork' is deprecated and will be removed in Puma v9/, err)
    assert_match(/Use 'before_worker_boot', 'after_refork' is deprecated and will be removed in Puma v9/, err)
  end
end
