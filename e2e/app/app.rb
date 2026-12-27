# The Rails app under test. Everything it needs to know comes from the
# environment, set by support/app.rb.
require 'digest'
require 'json'
require 'securerandom'
require 'action_controller/railtie'
require 'logstash-logger'

module E2E
  class App < Rails::Application
    config.load_defaults 8.1
    config.root = ENV.fetch('E2E_DIR')
    config.eager_load = true
    config.secret_key_base = SecureRandom.hex(32)
    config.log_level = :info

    # Rails sets this to true, which makes every log call send its record
    # itself. Buffering, the gem's own default, is what needs testing.
    config.autoflush_log = ENV['E2E_AUTOFLUSH'] == 'true'

    JSON.parse(ENV.fetch('E2E_LOGSTASH'), symbolize_names: true).each do |option, value|
      config.logstash[option] = value
    end
  end

  # Awkward to frame and to escape, so damage shows
  AWKWARD = %(quote " backslash \\ newline \n tab \t braces }{ ümlaut 日本語 ).freeze

  # Writes one record to the ledger, then logs it. The ledger is what the
  # check compares the collectors with.
  def self.log(source, bytes: 200)
    id = "#{source}-#{SecureRandom.hex(8)}"
    payload = AWKWARD + SecureRandom.hex(bytes / 2)
    entry = { id: id, pid: Process.pid, digest: Digest::SHA256.hexdigest(payload) }
    File.write(ENV.fetch('E2E_LEDGER'), "#{entry.to_json}\n", mode: 'a')

    Rails.logger.info(e2e_id: id, pid: Process.pid, payload: payload)
    id
  end
end

class RecordsController < ActionController::API
  def create
    id = E2E.log('request', bytes: params.fetch(:bytes).to_i)
    Rails.logger.flush(force: true) if params[:force_flush]
    render json: { id: id, pid: Process.pid }
  end
end

E2E::App.initialize!
E2E::App.routes.draw { post '/records', to: 'records#create' }

ENV.fetch('E2E_BOOT_RECORDS').to_i.times { E2E.log('boot') }
