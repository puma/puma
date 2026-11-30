sleep 0.01 until File.exist?(ENV.fetch("BOOT_GATE"))

run lambda { |_env| [200, {}, ["Ready"]] }
