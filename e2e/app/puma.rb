mode = ENV.fetch('E2E_PUMA_MODE')

environment 'production'
bind 'tcp://127.0.0.1:0' # any free port; the log tells which
workers Integer(ENV.fetch('E2E_WORKERS'))
threads 4, 4

# Puma kills a worker that takes longer than this to stop. Its default of 30
# seconds would hide a logger that keeps the process from exiting.
worker_shutdown_timeout 600

case mode
when 'preload'
  preload_app!
  # The parent logs right before each fork, so there is always a record in its
  # buffer when it forks. There is no Rails.logger.reset in the workers: since
  # 2.0.0 docs/rails.md says it is not needed.
  before_worker_fork { E2E.log('fork') }
when 'phased' # Puma has no phased restart with preload_app!
  preload_app! false
when 'refork' # worker 0 forks the other workers again on SIGURG
  preload_app! false
  fork_worker 0
end
