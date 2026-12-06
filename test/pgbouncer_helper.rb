# frozen_string_literal: true

require "fileutils"
require "open3"
require "socket"
require "tmpdir"
require "uri"

# Only for disposable test databases. The frontend trusts loopback clients;
# the backend uses the credentials from the direct test connection.
module TestPgBouncer
  VERSION = "1.26.1"
  POOL_SIZE = 2
  SERVER_CACHE = 4

  class << self
    attr_reader :url, :admin_url

    def start(backend)
      binary = ENV.fetch("PGBOUNCER_BIN", "pgbouncer")
      version, status = Open3.capture2e(binary, "--version")
      return unavailable("need PgBouncer #{VERSION}") unless status.success? && version.lines.first&.strip == "PgBouncer #{VERSION}"

      @owner = Process.pid
      @dir = Dir.mktmpdir("qsql-pgbouncer-")
      port = TCPServer.open("127.0.0.1", 0) { |socket| socket.addr[1] }
      user = backend.user
      quote = ->(str) { "'#{str.to_s.gsub("'", "''")}'" }
      auth = ->(str) { '"' + str.to_s.gsub('"', '""') + '"' }
      File.write("#{@dir}/users", "#{auth.call(user)} #{auth.call(backend.pass)}\n", perm: 0o600)
      File.write("#{@dir}/pgbouncer.ini", <<~INI)
        [databases]
        qsql_test = host=#{quote.call(backend.host)} port=#{backend.port} dbname=#{quote.call(backend.db)}
        [pgbouncer]
        listen_addr = 127.0.0.1
        listen_port = #{port}
        unix_socket_dir =
        auth_type = trust
        auth_file = #{@dir}/users
        admin_users = #{user}
        pool_mode = transaction
        default_pool_size = #{POOL_SIZE}
        reserve_pool_size = 0
        max_prepared_statements = #{SERVER_CACHE}
        server_reset_query_always = 0
        track_extra_parameters = search_path
        query_wait_timeout = 5
      INI
      @pid = Process.spawn(binary, "#{@dir}/pgbouncer.ini", out: "#{@dir}/log", err: [:child, :out])
      Minitest.after_run { stop }
      prefix = "postgresql://#{URI.encode_www_form_component(user)}@127.0.0.1:#{port}"
      @url, @admin_url = "#{prefix}/qsql_test", "#{prefix}/pgbouncer"
      wait_for_start
      PG.connect(@url, sslmode: "disable") { |pg| pg.exec("SELECT 1").clear }
      warn "Testing through PgBouncer #{VERSION} (transaction pool #{POOL_SIZE}, server cache #{SERVER_CACHE})"
      @url
    rescue Errno::ENOENT
      stop
      unavailable("#{binary} is unavailable (set PGBOUNCER_BIN)")
    rescue StandardError => error
      log = File.read("#{@dir}/log") if @dir && File.file?("#{@dir}/log")
      stop
      raise "#{error.message}\n#{log}"
    end

    def connect = PG.connect(@url)
    def admin(&block) = PG.connect(@admin_url, &block)

    private

    def unavailable(reason)
      raise reason if ENV["QSQL_TEST_PGBOUNCER"] == "required"
      warn "Skipping PgBouncer tests: #{reason}"
      nil
    end

    def wait_for_start
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      loop do
        begin
          PG.connect(@admin_url, sslmode: "disable") { |pg| pg.exec("SHOW VERSION").clear }
          return
        rescue PG::ConnectionBad
          if Process.waitpid(@pid, Process::WNOHANG)
            @pid = nil
            raise "PgBouncer exited before accepting connections"
          end
          raise if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep 0.02
        end
      end
    end

    def stop
      return unless @owner == Process.pid
      if @pid
        begin
          Process.kill("QUIT", @pid) # immediate shutdown, even if clients still hold leases
        rescue Errno::ESRCH
        end
        Process.waitpid(@pid)
        @pid = nil
      end
      FileUtils.remove_entry(@dir) if @dir
      @dir = nil
    end
  end
end
