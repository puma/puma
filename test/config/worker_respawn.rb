worker_shutdown_timeout 2
worker_check_interval 1
queue_requests false
# Workers may be respawned with either :TERM or phased restart (:USR1),
# preloading is not compatible with the latter.
preload_app! false
