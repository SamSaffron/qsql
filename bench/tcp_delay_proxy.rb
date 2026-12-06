# frozen_string_literal: true

require "socket"

# Standalone: ruby bench/tcp_delay_proxy.rb UPSTREAM_PORT [RTT_MS [LISTEN_PORT]]
# Both ends use 127.0.0.1. An omitted or zero LISTEN_PORT picks a free port;
# the first line on stdout reports that port. RTT_MS defaults to 0.3.
module TcpDelayProxy
  HOST = "127.0.0.1"
  CHUNK_SIZE = 64 * 1024
  QUEUE_LIMIT = 16

  def self.listen(upstream_port, rtt_ms, listen_port)
    TCPServer.open(HOST, listen_port) do |server|
      puts server.local_address.ip_port
      $stdout.flush
      loop do
        Thread.new(server.accept) do |client|
          serve(client, upstream_port, rtt_ms / 2000.0)
        end
      end
    end
  end

  def self.serve(client, upstream_port, delay)
    upstream = Socket.tcp(HOST, upstream_port, connect_timeout: 3)
    [client, upstream].each { |socket| socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1) }
    requests = Thread.new { relay(client, upstream, delay) }
    relay(upstream, client, delay)
    requests.join
  rescue SystemCallError => error
    warn "TCP delay proxy: #{error.message}"
  ensure
    upstream&.close unless upstream&.closed?
    client.close unless client.closed?
  end

  # Delay bytes by half the configured RTT in each direction. Timestamp chunks
  # as they arrive, so a multi-chunk pipeline pays the delay concurrently, not
  # once per chunk. Kernel scheduling and forwarding still add real latency.
  def self.relay(source, destination, delay)
    pending = []
    eof = false
    until eof && pending.empty?
      wait = pending.first && pending.first[0] - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      due = wait && wait <= 0
      readers = eof || pending.size >= QUEUE_LIMIT ? nil : [source]
      writers = due ? [destination] : nil
      ready_in, ready_out = IO.select(readers, writers, nil, due ? nil : wait)
      if ready_in&.any?
        if (bytes = source.read_nonblock(CHUNK_SIZE, exception: false)).nil?
          eof = true
        elsif bytes != :wait_readable
          pending << [Process.clock_gettime(Process::CLOCK_MONOTONIC) + delay, bytes]
        end
      end
      if ready_out&.any?
        entry = pending.first
        written = destination.write_nonblock(entry[1], exception: false)
        next if written == :wait_writable
        if written == entry[1].bytesize
          pending.shift
        else
          entry[1] = entry[1].byteslice(written..)
        end
      end
    end
    destination.close_write
  rescue IOError, SystemCallError # peer reset or already closed in the other direction
    [source, destination].each { |socket| socket.close unless socket.closed? }
  end
end

if $PROGRAM_NAME == __FILE__
  usage = "Usage: ruby bench/tcp_delay_proxy.rb UPSTREAM_PORT [RTT_MS [LISTEN_PORT]]"
  if ARGV == ["--help"]
    puts usage
    exit
  end
  upstream = Integer(ARGV[0], exception: false)
  rtt_ms = Float(ARGV.fetch(1, "0.3"), exception: false)
  port = Integer(ARGV.fetch(2, "0"), exception: false)
  abort usage unless ARGV.size <= 3 && upstream&.between?(1, 65_535) && port&.between?(0, 65_535) && rtt_ms&.finite? && rtt_ms >= 0
  begin
    TcpDelayProxy.listen(upstream, rtt_ms, port)
  rescue Interrupt
    # Ctrl+C stops a standalone proxy.
  end
end
