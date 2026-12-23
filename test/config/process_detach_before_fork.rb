worker_shutdown_timeout 0
queue_requests false

before_fork do
  pid = fork do
    sleep 30 # This has to exceed the test timeout
  end

  pid_filename = ENV.fetch('PROCESS_DETACH_PID_FILE')
  File.write(pid_filename, pid)
  Process.detach(pid)
end
