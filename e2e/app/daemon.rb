# A process that turns itself into a daemon the way docs/buffering.md advises.
require_relative 'app'

Rails.logger.close
Process.daemon(true, true) # keep the directory and the output, for the log
File.write(ENV.fetch('E2E_DAEMON_PID'), Process.pid)

20.times { E2E.log('daemon') }
