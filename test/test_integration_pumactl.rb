# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/integration"

class TestIntegrationPumactl < TestIntegration
  parallelize_me!

  include TmpPath
  include TestPuma

  def workers ; 2 ; end

  def setup
    super
    @state_path = tmp_path('.state')
  end

  def test_stats_with_numeric_control_token
    cli_server "-q test/rackup/hello.ru --control-url tcp://#{HOST}:#{control_port} --control-token 0123 -S #{@state_path}"

    out = cli_pumactl_spawn "-S #{@state_path} stats", no_bind: true
    response = out.read

    # Windows teardown would try to stop this server with the default token.
    cli_pumactl "-C tcp://#{HOST}:#{control_port} -T 0123 stop", no_bind: true
    wait_server
    assert_includes response, "Command stats sent success"
  end

  def test_stop_tcp
    skip_if :jruby, :truffleruby # Undiagnose thread race. TODO fix

    cli_server "-q test/rackup/sleep.ru #{set_pumactl_args} -S #{@state_path}"

    cli_pumactl "stop"

    wait_server
  end

  def test_stop_unix
    ctl_unix
  end

  def test_halt_unix
    ctl_unix 'halt'
  end

  def ctl_unix(signal='stop')
    skip_unless :unix

    stderr = Tempfile.new(%w(stderr .log))

    cli_server "-q #{set_pumactl_args unix: true} -S #{@state_path} test/rackup/hello.ru",
      config: "stdout_redirect nil, '#{stderr.path}'",
      unix: true

    cli_pumactl signal, unix: true

    wait_server

    refute_match 'error', File.read(stderr.path)
  end

  def test_phased_restart_cluster
    skip_unless :fork

    cli_server "test/rackup/sleep.ru #{set_pumactl_args unix: true}", unix: true, config: <<~RUBY
      quiet
      workers #{workers}
      preload_app! false
      state_path "#{@state_path}"
    RUBY

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    s = UNIXSocket.new @bind_path
    @ios_to_close << s
    s << "GET /sleep1 HTTP/1.0\r\n\r\n"

    # Get the PIDs of the phase 0 workers.
    phase0_worker_pids = get_worker_pids 0
    assert File.exist? @bind_path

    # Phased restart
    cli_pumactl "phased-restart", unix: true

    # Get the PIDs of the phase 1 workers.
    phase1_worker_pids = get_worker_pids 1

    msg = "phase 0 pids #{phase0_worker_pids.inspect}  phase 1 pids #{phase1_worker_pids.inspect}"

    assert_equal workers, phase0_worker_pids.length, msg
    assert_equal workers, phase1_worker_pids.length, msg
    assert_empty phase0_worker_pids & phase1_worker_pids, "#{msg}\nBoth workers should be replaced with new"
    assert File.exist?(@bind_path), "Bind path must exist after phased restart"

    cli_pumactl "stop", unix: true

    wait_server
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, (DARWIN ? 8 : 7)
  end

  def test_refork_cluster
    skip_unless :fork

    wrkrs = 3
    cli_server "-q -w #{wrkrs} test/rackup/sleep.ru #{set_pumactl_args unix: true} -S #{@state_path}",
      config: 'fork_worker 50',
      unix: true

    start = Time.now

    fast_connect("sleep1", unix: true)

    # Get the PIDs of the phase 0 workers.
    phase0_worker_pids = get_worker_pids 0, wrkrs
    assert File.exist? @bind_path

    cli_pumactl "refork", unix: true

    # Get the PIDs of the phase 1 workers.
    phase1_worker_pids = get_worker_pids 1, wrkrs - 1

    msg = "phase 0 pids #{phase0_worker_pids.inspect}  phase 1 pids #{phase1_worker_pids.inspect}"

    assert_equal wrkrs    , phase0_worker_pids.length, msg
    assert_equal wrkrs - 1, phase1_worker_pids.length, msg
    assert_empty phase0_worker_pids & phase1_worker_pids, "#{msg}\nBoth workers should be replaced with new"
    assert File.exist?(@bind_path), "Bind path must exist after phased refork"

    cli_pumactl "stop", unix: true

    wait_server
    assert_operator Time.now - start, :<, 60
  end

  def test_prune_bundler_with_multiple_workers
    skip_unless :fork

    cli_server "-q -C test/config/prune_bundler_with_multiple_workers.rb #{set_pumactl_args unix: true} -S #{@state_path}", unix: true

    socket = fast_connect(unix: true)
    headers, body = read_response(socket)

    assert_includes headers, "200 OK"
    assert_includes body, "embedded app"

    cli_pumactl "stop", unix: true

    wait_server
  end

  def test_refork_cluster_mold_worker
    skip_unless :fork

    wrkrs = 3
    cli_server "-q -w #{wrkrs} test/rackup/sleep.ru #{set_pumactl_args unix: true} -S #{@state_path}",
      config: 'mold_worker 1_000_000',
      unix: true

    phase0_worker_pids = get_worker_pids 0, wrkrs
    cli_pumactl "refork", unix: true
    phase1_worker_pids = get_worker_pids 1, wrkrs

    assert_empty phase0_worker_pids & phase1_worker_pids

    cli_pumactl "stop", unix: true
    wait_server
  end

  def test_kill_unknown
    skip_if :jruby

    # we run ls to get a 'safe' pid to pass off as puma in cli stop
    # do not want to accidentally kill a valid other process
    io = IO.popen(windows? ? "dir" : "ls")
    safe_pid = io.pid
    Process.wait safe_pid

    sout = StringIO.new

    e = assert_raises SystemExit do
      Puma::ControlCLI.new(%W!-p #{safe_pid} stop!, sout).run
    end
    sout.rewind
    # windows bad URI(is not URI?)
    assert_match(/No pid '\d+' found|bad URI ?\(is not URI\?\)/, sout.readlines.join(""))
    assert_equal(1, e.status)
  end

  def test_config_deprecated
    conf_path = "test/config/config_with_deprecated.rb"
    out = cli_pumactl_spawn "-F #{conf_path} halt", no_bind: true
    refute_start_with out.read, 'undefined method'
  end

  # calls pumactl with both a config file and a state file,  making sure that
  # puma files are required, see https://github.com/puma/puma/issues/3186
  def test_require_dependencies
    skip_if :jruby

    warning = 'Warning: The code in the `before_fork` block will not execute'
    warning_msg = "Server did not log '#{warning}"

    cli_server "-q", no_bind: true, merge_err: true, config: <<~CONFIG
      state_path "#{@state_path}"
      bind "tcp://#{HOST}:#{bind_port}"

      workers 0
      threads 1

      before_fork { }  # should generate a warning

      #{set_pumactl_config}

      app do |env|
        [200, {}, ["Hello World"]]
      end
    CONFIG

    assert_includes @server_log, warning, warning_msg

    out = cli_pumactl_spawn "-F #{@config_file.path} restart", no_bind: true

    assert_includes out.read, "Command restart sent success"

    assert wait_for_server_to_include(warning), warning_msg

    wait_for_server_to_boot

    read_response connect

    out = cli_pumactl_spawn "-S #{@state_path} status", no_bind: true
    assert_includes out.read, "Puma is started"
  end

  def test_clustered_stats
    skip_unless :fork
    skip_unless :unix

    min_threads = 1
    max_threads = 2

    cli_server "-w#{workers} -t#{min_threads}:#{max_threads} -q test/rackup/hello.ru #{set_pumactl_args unix: true} -S #{@state_path}"

    worker_pids = get_worker_pids # waits for workers to boot

    status = get_stats

    assert_equal 2, status["workers"]

    sleep 0.5 # needed for GHA ?

    stats_hash = get_stats

    expected_clustered_root_keys = {
      'started_at' => RE_8601,
      'workers'    => workers,
      'phase'      => 0,
      'booted_workers' => workers,
      'old_workers'    => 0,
      'worker_status'  => Array,
      'versions'       => Hash,
    }

    assert_hash expected_clustered_root_keys, stats_hash

    # worker_status hash
    expected_status_hash = {
      'started_at' => RE_8601,
      'pid'        => worker_pids,
      'index'      => 0...workers,
      'phase'      => 0,
      'booted'     => true,
      'last_checkin' => RE_8601,
      'last_status'  => Hash,
    }

    # worker last_status hash
    expected_last_status_hash = {
      'backlog' => 0,
      'running' => min_threads,
      'pool_capacity'  => max_threads,
      'busy_threads'   => 0,
      'backlog_max' => 0,
      'max_threads'    => max_threads,
      'requests_count' => 0,
      'reactor_max'    => 0,
    }

    pids = []

    workers.times do |idx|
      worker_hash = stats_hash['worker_status'][idx]
      assert_hash expected_status_hash, worker_hash
      assert_equal idx, worker_hash['index']
      pids << worker_hash['pid']
      assert_hash expected_last_status_hash, worker_hash['last_status']
    end
    assert_equal pids, pids.uniq # no duplicates

    #version keys
    expected_version_hash = {
      'puma' => Puma::Const::VERSION,
      'ruby' => Hash,
    }
    assert_hash expected_version_hash, stats_hash['versions']

    #version ruby keys
    expected_version_ruby_hash = {
      'engine'     => RUBY_ENGINE,
      'version'    => RUBY_VERSION,
      'patchlevel' => RUBY_PATCHLEVEL,
    }
    assert_hash expected_version_ruby_hash, stats_hash['versions']['ruby']
  end

  def control_gc_stats(unix: false)
    cli_server "-t1:1 -q test/rackup/hello.ru #{set_pumactl_args unix: unix} -S #{@state_path}"

    key = Puma::IS_MRI ? "count" : "used"

    resp_io = cli_pumactl "gc-stats", unix: unix
    before = JSON.parse resp_io.read.split("\n", 2).last
    gc_before = before[key].to_i

    2.times { fast_connect }

    resp_io = cli_pumactl "gc", unix: unix
    # below shows gc was called (200 reply)
    assert_equal "Command gc sent success", resp_io.read.rstrip

    resp_io = cli_pumactl "gc-stats", unix: unix
    after = JSON.parse resp_io.read.split("\n", 2).last
    gc_after = after[key].to_i

    # Hitting the /gc route should increment the count by 1
    if key == "count"
      assert_operator gc_before, :<, gc_after, "make sure a gc has happened"
    elsif !Puma::IS_JRUBY
      refute_equal gc_before, gc_after, "make sure a gc has happened"
    end
  ensure
    resp_io&.close unless resp_io&.closed?
  end

  def test_control_gc_stats_tcp
    control_gc_stats
  end

  def test_control_gc_stats_unix
    skip_unless :unix

    control_gc_stats unix: true
  end

  def control_unparsed_request(environment)
    cli_server "-q test/rackup/hello.ru -e #{environment} #{set_pumactl_args} -S #{@state_path}"

    s = TCPSocket.new HOST, control_port
    @ios_to_close << s
    s << "GET / HTTP/1.1\r\nBad Header\r\n\r\n"
    read_response s
  end

  def test_control_unparsed_request_body_in_production_environment
    hdrs, body = control_unparsed_request 'production'

    assert_start_with hdrs, 'HTTP/1.1 400 Bad Request'
    refute_includes body, 'Puma caught this error'
    refute_includes body, 'lib/puma'
  end

  def test_control_unparsed_request_body_in_development_environment
    hdrs, body = control_unparsed_request 'development'

    assert_start_with hdrs, 'HTTP/1.1 400 Bad Request'
    assert_includes body, 'Puma caught this error'
  end
end
