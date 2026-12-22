run lambda { |env|
  if env['PATH_INFO'] == '/held'
    TCPSocket.open('127.0.0.1', ENV.fetch('GATE_PORT')) { |gate| gate.read }
  end
  [200, {}, [Process.pid.to_s]]
}
