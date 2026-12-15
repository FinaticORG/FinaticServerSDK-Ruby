# frozen_string_literal: true

require 'socket'
require 'websocket'

# DefaultSocket against a throwaway local websocket server (loopback only).
RSpec.describe FinaticServer::Realtime::DefaultSocket do
  def serve
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      conn = server.accept
      hs = WebSocket::Handshake::Server.new
      hs << conn.readpartial(4096) until hs.finished?
      conn.write(hs.to_s)
      yield conn
    ensure
      conn&.close rescue nil # rubocop:disable Style/RescueModifier
    end
    [server, thread, "ws://127.0.0.1:#{server.addr[1]}/"]
  end

  def frame(data, type, code = nil)
    WebSocket::Frame::Outgoing::Server.new(data: data, type: type, code: code, version: 13).to_s
  end

  def collect(url)
    messages = Queue.new
    closes = Queue.new
    socket = described_class.new(url, ->(m) { messages << m }, ->(c) { closes << c })
    [socket, messages, closes]
  end

  def pop(queue)
    Timeout.timeout(5) { queue.pop }
  end

  it 'delivers text frames and the peer close code' do
    server, thread, url = serve { |c| c.write(frame('hi', :text)); c.write(frame('', :close, 4401)); sleep 0.5 }
    _socket, messages, closes = collect(url)
    expect(pop(messages)).to eq('hi')
    expect(pop(closes)).to eq(4401)
  ensure
    thread&.kill
    server&.close
  end

  it 'reports 1006 when the connection drops without a close frame' do
    server, thread, url = serve { |c| c.write(frame('x', :text)) }
    _socket, messages, closes = collect(url)
    expect(pop(messages)).to eq('x')
    expect(pop(closes)).to eq(1006)
  ensure
    thread&.kill
    server&.close
  end

  it 'sends text and reports the local close once' do
    received = Queue.new
    server, thread, url = serve do |c|
      incoming = WebSocket::Frame::Incoming::Server.new(version: 13)
      incoming << c.readpartial(4096)
      received << incoming.next.data
      sleep 0.5
    end
    socket, _messages, closes = collect(url)
    socket.send_text('ping')
    expect(pop(received)).to eq('ping')
    socket.close(1000)
    expect(pop(closes)).to eq(1000)
    expect(closes.empty?).to be(true)
  ensure
    thread&.kill
    server&.close
  end
end
