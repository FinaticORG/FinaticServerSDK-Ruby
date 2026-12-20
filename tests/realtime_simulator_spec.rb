# frozen_string_literal: true

# The realtime client against the shared protocol simulator (a real WebSocket server on localhost).
#
# Scenarios live in tests/conformance/realtime-sim.json and the simulator in tests/conformance/realtime_sim.py; both
# are byte-identical copies from FinaticORG/.github `sdk-conformance/` (spec: realtime-protocol.md). A failure here is
# a behaviour difference from the other SDKs' realtime clients: fix the client, never loosen the scenario.
# Needs python3 and the `websocket-client-simple` gem (the default socket's protocol dependency).

require 'json'
require 'net/http'
require 'open3'

RSpec.describe 'realtime client against the shared simulator' do # rubocop:disable RSpec/DescribeClass
  sim_dir = File.expand_path('conformance', __dir__)
  scenarios = JSON.parse(File.read(File.join(sim_dir, 'realtime-sim.json')))['scenarios']
  wait = 8.0

  before(:all) do
    @stdin, @stdout, @wait_thr = Open3.popen2('python3', File.join(sim_dir, 'realtime_sim.py'),
                                              '--exit-on-stdin-close')
    @port = JSON.parse(@stdout.gets)['port']
  end

  after(:all) do
    @stdin.close
    @wait_thr.join(10)
  end

  def http(method, path)
    uri = URI("http://127.0.0.1:#{@port}#{path}")
    res = Net::HTTP.start(uri.host, uri.port, read_timeout: 10) do |h|
      h.request(method == :post ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri))
    end
    [res.code.to_i, JSON.parse(res.body.to_s.empty? ? '{}' : res.body)]
  end

  def subsequence?(wanted, seen)
    it = seen.each
    wanted.all? do |item|
      loop { break true if it.next == item }
    rescue StopIteration
      false
    end
  end

  def wait_until(what, limit)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + limit
    until yield
      raise "timed out waiting for #{what.call}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end

  scenarios.each do |scenario|
    it scenario['id'] do
      base = "/scenarios/#{scenario['id']}"
      provider = lambda do
        status, body = http(:post, "#{base}/ticket")
        raise FinaticServer::FinaticAPIError.new("ticket request failed (#{status})", status: status) if status != 200

        { ticket: body['ticket'], url: body['url'] }
      end
      client = FinaticServer::Realtime::Client.new(ticket_provider: provider)
      mutex = Mutex.new
      delivered = []
      statuses = []
      errors = []
      gaps = []
      subs = {}
      client.on_status_change { |status, _e| mutex.synchronize { statuses << status.to_s } }
      client.on_error { |e| mutex.synchronize { errors << e } }
      client.on_resume_gap { |g| mutex.synchronize { gaps << g } }
      count = ->(list) { mutex.synchronize { list.size } }
      report = -> { http(:get, "#{base}/report")[1] }

      begin
        scenario['client']['steps'].each do |step|
          kind, arg = step.first
          case kind
          when 'subscribe'
            (arg['count'] || 1).times do
              sub = client.subscribe(events: arg['events'], accounts: arg['accounts']) do |m|
                mutex.synchronize { delivered << "#{m.subscription_id}:#{m.event['eventId']}" }
              end
              subs[sub.id] = sub
            end
          when 'unsubscribe' then subs.fetch(arg).unsubscribe
          when 'sleep_ms' then sleep(arg / 1000.0)
          when 'await'
            what, value = arg.first
            check = {
              'status' => -> { client.status.to_s == value },
              'delivered' => -> { count.call(delivered) >= value },
              'gaps' => -> { count.call(gaps) >= value },
              'errors' => -> { count.call(errors) >= value },
              'sockets_opened' => -> { report.call['sockets_opened'] >= value },
              'sim_done' => -> { report.call['done'] }
            }.fetch(what)
            wait_until(-> { "#{what}=#{value} (statuses #{statuses}, delivered #{delivered.size}, report #{report.call})" },
                       wait, &check)
          else raise "unknown client step #{step}"
          end
        end

        sleep 0.05
        sim = report.call
        expect(sim['violations']).to eq([])
        expect(sim['done']).to be(true), sim.to_s
        want = scenario['expect']
        mutex.synchronize do
          expect(delivered).to eq(want['delivered']) if want.key?('delivered')
          expect(delivered.size).to eq(want['delivered_count']) if want.key?('delivered_count')
          if want.key?('delivered_last')
            expect(delivered.last(want['delivered_last'].size)).to eq(want['delivered_last'])
          end
          expect(client.status.to_s).to eq(want['final_status']) if want.key?('final_status')
          if want.key?('error')
            expect(client.error).not_to be_nil
            expect(client.error.code.to_s).to eq(want['error']['code'].to_s)
          end
          if want.key?('errors')
            actual = errors.zip(want['errors']).map do |e, w|
              next unless w

              { 'code' => e.code, 'subscriptionId' => e.subscription_id }.select { |k, _| w.key?(k) }
            end
            expect(errors.size).to eq(want['errors'].size)
            expect(actual).to eq(want['errors'])
          end
          if want.key?('gaps')
            actual = gaps.map do |g|
              { 'action' => g.action, 'fromSequence' => g.from_sequence,
                'earliestSequence' => g.earliest_sequence, 'latestSequence' => g.latest_sequence }
            end
            expect(actual).to eq(want['gaps'])
          end
          if want.key?('statuses_in_order')
            expect(subsequence?(want['statuses_in_order'], statuses)).to be(true), statuses.to_s
          end
          sim['reconnect_delays_ms'].zip(want['max_reconnect_delay_ms'] || []).each do |delay, ceiling|
            expect(delay).to be <= ceiling unless ceiling.nil?
          end
          (want['sim'] || {}).each { |k, v| expect(sim[k]).to eq(v), "#{k}: #{sim}" }
        end
      ensure
        client.close
      end
    end
  end
end
