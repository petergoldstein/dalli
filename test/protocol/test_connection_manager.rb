# frozen_string_literal: true

require_relative '../helper'

# IO#read(maxlen) on a blocking socket returns exactly maxlen bytes unless the
# stream hits EOF, where it returns a shorter (non-nil) buffer or nil. This
# models that contract deterministically: one queued result per read call, so
# we can exercise the full read and the premature-EOF cases without a real
# socket. (JRuby uses Socket#readfull, which this fake does not implement.)
class ContractReadSocket
  attr_reader :read_calls

  def initialize(*chunks)
    @chunks = chunks
    @read_calls = []
    @closed = false
  end

  def read(count)
    @read_calls << count
    @chunks.shift
  end

  def close
    @closed = true
  end

  def closed?
    @closed
  end
end

describe Dalli::Protocol::ConnectionManager do
  def with_stalled_tls_connection
    context = OpenSSL::SSL::SSLContext.new
    context.cert = OpenSSL::X509::Certificate.new(File.read(CertificateGenerator::MEMCACHED_CERT_PATH))
    context.key = OpenSSL::PKey.read(File.read(CertificateGenerator::MEMCACHED_PK_PATH))
    listener = TCPServer.new('127.0.0.1', 0)
    client_io = TCPSocket.new('127.0.0.1', listener.addr[1])
    client_io.define_singleton_method(:options) { { socket_timeout: 0.05 } }
    server_io = listener.accept
    server = OpenSSL::SSL::SSLSocket.new(server_io, context)
    server.sync_close = true
    server_thread = Thread.new do
      begin
        server.accept
      rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
        # JRuby's OpenSSL can raise here after the client's handshake has
        # finished. The server only has to stay silent, which it still does,
        # and the tests check that the client failed on a timeout.
        nil
      end
      sleep 1
    end
    client = Dalli::Socket::SSLSocket.new(client_io, OpenSSL::SSL::SSLContext.new)
    client.sync_close = true
    client.connect
    manager = Dalli::Protocol::ConnectionManager.new('localhost', 0, :tcp,
                                                     socket_timeout: 0.05, socket_failure_delay: 0)
    manager.instance_variable_set(:@sock, client)
    manager.instance_variable_set(:@pid, Process.pid)
    yield manager
  ensure
    manager&.close
    begin
      server&.close
    rescue StandardError
      nil
    end
    server_thread&.kill
    server_thread&.join
    client_io&.close unless client_io&.closed?
    server_io&.close unless server_io&.closed?
    listener&.close
  end

  describe 'TLS timeouts' do
    it 'bounds a stalled reply line and closes the connection' do
      with_stalled_tls_connection do |manager|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        error = assert_raises(Dalli::RetryableNetworkError) { manager.read_line }

        assert_includes Dalli::Protocol::TIMEOUT_ERRORS, error.cause.class
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
        refute_predicate manager, :connected?
      end
    end

    it 'bounds a stalled value body and closes the connection' do
      with_stalled_tls_connection do |manager|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        error = assert_raises(Dalli::RetryableNetworkError) { manager.read(4) }

        assert_includes Dalli::Protocol::TIMEOUT_ERRORS, error.cause.class
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
        refute_predicate manager, :connected?
      end
    end
  end

  let(:hostname) { 'localhost' }
  let(:port) { 11_211 }
  let(:socket_type) { :tcp }
  let(:client_options) { {} }
  let(:connection_manager) { Dalli::Protocol::ConnectionManager.new(hostname, port, socket_type, client_options) }

  describe '#initialize' do
    it 'sets default options' do
      assert_equal 30, connection_manager.options[:down_retry_delay]
      assert_equal 1, connection_manager.options[:socket_timeout]
      assert_equal 2, connection_manager.options[:socket_max_failures]
      assert_in_delta(0.1, connection_manager.options[:socket_failure_delay])
      assert connection_manager.options[:keepalive]
    end

    it 'merges custom options with defaults' do
      custom_options = { socket_timeout: 5, down_retry_delay: 60 }
      cm = Dalli::Protocol::ConnectionManager.new(hostname, port, socket_type, custom_options)

      assert_equal 60, cm.options[:down_retry_delay]
      assert_equal 5, cm.options[:socket_timeout]
      assert_equal 2, cm.options[:socket_max_failures] # default preserved
    end

    it 'waits for replies only with enforce_read_timeout, and never on CRuby' do
      opted_in = Dalli::Protocol::ConnectionManager.new(hostname, port, socket_type, enforce_read_timeout: true)

      refute_kind_of Dalli::Protocol::ConnectionManager::ReadTimeout, connection_manager
      assert_equal RUBY_ENGINE != 'ruby', opted_in.is_a?(Dalli::Protocol::ConnectionManager::ReadTimeout)
    end
  end

  describe '#name' do
    it 'returns hostname:port for TCP sockets' do
      assert_equal 'localhost:11211', connection_manager.name
    end

    it 'returns just hostname for UNIX sockets' do
      cm = Dalli::Protocol::ConnectionManager.new('/tmp/memcached.sock', nil, :unix, {})

      assert_equal '/tmp/memcached.sock', cm.name
    end
  end

  describe '#connected?' do
    it 'returns false when socket is nil' do
      refute_predicate connection_manager, :connected?
    end

    it 'returns true when socket is present' do
      connection_manager.instance_variable_set(:@sock, Object.new)

      assert_predicate connection_manager, :connected?
    end
  end

  describe '#close' do
    it 'closes the socket and resets state' do
      socket_mock = Minitest::Mock.new
      socket_mock.expect(:close, nil)

      connection_manager.instance_variable_set(:@sock, socket_mock)
      connection_manager.instance_variable_set(:@pid, Process.pid)
      connection_manager.instance_variable_set(:@request_in_progress, true)

      connection_manager.close

      socket_mock.verify

      assert_nil connection_manager.sock
      refute_predicate connection_manager, :request_in_progress?
    end

    it 'handles socket close errors gracefully' do
      socket_mock = Object.new
      socket_mock.define_singleton_method(:close) { raise IOError, 'already closed' }

      connection_manager.instance_variable_set(:@sock, socket_mock)

      # Should not raise
      connection_manager.close

      assert_nil connection_manager.sock
    end

    it 'does nothing when socket is nil' do
      # Should not raise
      connection_manager.close

      assert_nil connection_manager.sock
    end
  end

  describe '#read size check' do
    # IO#read allocates the whole count up front, so an impossible size from
    # a hostile server is rejected before reading
    it 'rejects sizes over the largest item memcached can store, and negative sizes' do
      [(1024 * 1024 * 1024) + 3, 4 * 1024 * 1024 * 1024, -1].each do |count|
        assert_raises(Dalli::DalliError) { connection_manager.read(count) }
      end
    end
  end

  describe '#read_line length limit' do
    # Hands back what IO#gets(sep, limit) would for a stream holding `data`
    let(:socket) do
      Class.new do
        attr_reader :limits

        def initialize(data)
          @data = data
          @limits = []
        end

        def gets(sep, limit)
          @limits << limit
          idx = @data.index(sep)
          take = idx ? [idx + sep.bytesize, limit].min : [@data.bytesize, limit].min
          take.zero? ? nil : @data.slice!(0, take)
        end

        def close; end
      end
    end
    let(:client_options) { { socket_max_failures: 1 } }

    it 'passes a byte limit to gets and returns a line that fits' do
      sock = socket.new(+"HD c123\r\n")
      connection_manager.instance_variable_set(:@sock, sock)

      assert_equal "HD c123\r\n", connection_manager.read_line
      assert_equal [Dalli::Protocol::ConnectionManager::MAX_LINE_BYTES], sock.limits
    end

    it 'closes the connection when a line runs past the limit without a CRLF' do
      connection_manager.instance_variable_set(:@sock, socket.new('x' * (64 * 1024)))

      assert_raises(Dalli::NetworkError) { connection_manager.read_line }
      refute_predicate connection_manager, :connected?
    end

    it 'closes the connection when the stream ends partway through a line' do
      connection_manager.instance_variable_set(:@sock, socket.new(+'VA 5 f0'))

      assert_raises(Dalli::NetworkError) { connection_manager.read_line }
      refute_predicate connection_manager, :connected?
    end
  end

  # TruffleRuby's gets with a limit waited for more when they arrived apart
  it 'reads a reply line whose CR and LF arrive in separate reads' do
    reader, writer = UNIXSocket.pair
    manager = Dalli::Protocol::ConnectionManager.new(hostname, port, socket_type, client_options)
    manager.instance_variable_set(:@sock, reader)
    sender = Thread.new do
      writer.write("HD\r")
      sleep 0.1
      writer.write("\nEN\r\n")
    end

    assert_equal ["HD\r\n", "EN\r\n"], Timeout.timeout(5) { [manager.read_line, manager.read_line] }
  ensure
    sender&.join
    reader&.close
    writer&.close
  end

  describe 'replies that arrive while a request is sent' do
    let(:client_options) { { socket_max_failures: 1 } }

    # A manager about to hold what arrives on sock, as a send that had to wait is
    def manager_reading(sock, unanswered: 1_000, max_value: 1_000)
      manager = Dalli::Protocol::ConnectionManager.new(hostname, port, socket_type, client_options)
      manager.max_reply_value_bytes = max_value
      manager.instance_variable_set(:@sock, sock)
      manager.instance_variable_set(:@unanswered_bytes, unanswered)
      manager.instance_variable_set(:@held_replies, Dalli::Protocol::HeldReplies.new(max_value))
      manager
    end

    # A stream that gives `per_read` bytes to each read_nonblock
    def stream(data, per_read)
      sock = StringIO.new(data.b)
      sock.define_singleton_method(:read_nonblock) { |_max, buf = nil, **| read(per_read, buf) }
      sock.define_singleton_method(:readfull) { |count| read(count) } # JRuby's read
      sock
    end

    # A stream whose first `arrived` bytes came in during the send
    def manager_holding(data, arrived, **)
      manager = manager_reading(stream(data, arrived), **)
      manager.send(:hold_arrived_replies)
      manager
    end

    it 'reads them first and the rest from the socket, wherever the two meet' do
      # A bare CR doesn't end a line for gets, so it mustn't for the held bytes either
      lines = ["VA 3 kfoo\r\n", "bar\r\n", "HD a\rb\r\n", "HD \r\r\n", "VA 0 kbaz\r\n", "\r\n", "MN\r\n"]
      (1..lines.join.bytesize).each do |arrived|
        manager = manager_holding(lines.join, arrived)
        got = [manager.read_line, manager.read(5), manager.read_line, manager.read_line,
               manager.read_line, manager.read(2), manager.read_line]

        assert_equal lines, got, "#{arrived} bytes arrived during the send"
        refute_predicate manager, :held_replies?
      end
    end

    it 'gives them to read_available first' do
      manager = manager_holding("VA 1 kfoo\r\nx\r\nMN\r\n", 9)

      assert_predicate manager, :held_replies?
      assert_equal 'VA 1 kfoo', manager.read_available
      refute_predicate manager, :held_replies?
    end

    it 'applies the line limit of read_line to a line that ends on the socket' do
      limit = Dalli::Protocol::ConnectionManager::MAX_LINE_BYTES
      fits = "EN #{'x' * (limit - 5)}\r\n"
      manager = manager_holding("#{fits}#{fits.sub('EN', 'ENx')}", fits.bytesize + 10)

      assert_equal fits, manager.read_line
      assert_raises(Dalli::NetworkError) { manager.read_line }
      refute_predicate manager, :connected?
    end

    # What's held is never more than the requests sent could get back
    describe 'checking them as they arrive' do
      it 'fails on a line past the limit, or one without CRLF' do
        limit = Dalli::Protocol::ConnectionManager::MAX_LINE_BYTES

        ['x' * (limit + 1), "HD\n"].each do |data|
          assert_raises(Dalli::NetworkError) { manager_holding(data, data.bytesize) }
        end
      end

      it 'fails on more replies than request lines sent' do
        assert_raises(Dalli::NetworkError) { manager_holding("EN\r\n" * 3, 12, unanswered: 2) }

        manager = manager_holding("EN\r\n" * 2, 8, unanswered: 2)

        assert_equal "EN\r\n", manager.read_line
      end

      it 'counts the lines of a send that waited, and allows a byte each for the rest' do
        # 10 bytes from blocking writes, and 3 lines in the 20 bytes counted
        [[13, false], [14, true]].each do |replies, fails|
          manager = manager_reading(stream("EN\r\n" * replies, 4 * replies), unanswered: 10 + 20)
          manager.instance_variable_get(:@held_replies).count_lines("#{"mg k\r\n" * 3}xx")

          if fails
            assert_raises(Dalli::NetworkError) { manager.send(:hold_arrived_replies) }
          else
            manager.send(:hold_arrived_replies)

            assert_predicate manager, :held_replies?
          end
        end
      end

      it 'fails on a value larger than max_response_bytes, skipping those that fit' do
        manager = manager_holding("VA 5 kfoo\r\nhello\r\nHD\r\n", 22, max_value: 5)

        assert_equal "VA 5 kfoo\r\n", manager.read_line
        assert_raises(Dalli::NetworkError) { manager_holding("VA 5 kfoo\r\nhello\r\n", 20, max_value: 4) }
      end

      it 'keeps its place in a value or line across reads' do
        manager = manager_reading(stream("VA 6 kfoo\r\nHD\r\nXY\r\nEN\r\n", 3), unanswered: 2)
        # The value's "HD\r\n" isn't a reply, so two replies fit
        8.times { manager.send(:hold_arrived_replies) }

        assert_equal "VA 6 kfoo\r\n", manager.read_line
        assert_equal "HD\r\nXY\r\n", manager.read(8)
        assert_equal "EN\r\n", manager.read_line
      end
    end

    it 'reads into the empty held buffer itself, and reuses one string after that' do
      buffers = []
      sock = Object.new
      sock.define_singleton_method(:read_nonblock) do |_max, buf, **|
        buffers << buf
        buf.replace("HD\r\n")
      end
      manager = manager_reading(sock)
      3.times { manager.send(:hold_arrived_replies) }

      assert_same manager.instance_variable_get(:@held_replies).instance_variable_get(:@buffer), buffers[0]
      assert_same buffers[1], buffers[2]
      refute_same buffers[0], buffers[1]
    end

    # OpenSSL can need to read before it writes. The socket is writable then,
    # so waiting for that too returned at once and the send spun.
    it 'waits only for a reply when a TLS write needs to read first' do
      reader, writer = UNIXSocket.pair
      attempts = 0
      writer.define_singleton_method(:write_nonblock) do |_bytes, **|
        attempts += 1
        :wait_readable
      end
      manager = Dalli::Protocol::ConnectionManager.new(hostname, port, socket_type,
                                                       { socket_max_failures: 1, socket_timeout: 0.3 })
      manager.instance_variable_set(:@sock, writer)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      assert_raises(Dalli::NetworkError) { manager.flushed_write('x' * 10_000) }
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 0.25
      assert_operator attempts, :<=, 2
    ensure
      reader&.close
      writer&.close
    end

    it 'closes a connection holding replies that no request is waiting for' do
      manager = manager_holding("HD\r\n", 4)
      manager.instance_variable_set(:@pid, Process.pid)
      manager.confirm_ready!

      refute_predicate manager, :connected?
      refute_predicate manager, :held_replies?
    end

    describe 'with enforce_read_timeout' do
      let(:client_options) { { socket_max_failures: 1, enforce_read_timeout: true } }

      before { skip 'enforce_read_timeout is ignored on CRuby' if RUBY_ENGINE == 'ruby' }

      it "reads a held reply without waiting, and doesn't carry the wait to the next request" do
        manager = manager_holding("HD\r\n", 4)
        manager.instance_variable_set(:@awaiting_reply, true)

        manager.define_singleton_method(:wait_readable!) { flunk 'waited for a reply that had arrived' }

        assert_equal "HD\r\n", manager.read_line
        refute manager.instance_variable_get(:@awaiting_reply)
      end
    end
  end

  describe 'sending a large value' do
    it 'keeps each large value as it is and joins the small parts between them' do
      large = Dalli::Protocol::ConnectionManager::LARGE_VALUE_BYTES
      first = 'a' * large
      second = 'b' * (large * 2)
      buffer = ['ms x 1', "\r\n", first, "\r\nmn\r\n", 'ms y 2 ', second, "\r\n"]
      connection_manager.instance_variable_set(:@write_buffer, buffer)
      chunks = connection_manager.send(:write_buffer_chunks)

      assert_equal ["ms x 1\r\n", first, "\r\nmn\r\nms y 2 ", second, "\r\n"], chunks
      assert_same first, chunks[1]
      assert_same second, chunks[3]
    end
  end

  describe 'failure counting' do
    let(:manager) { Dalli::Protocol::ConnectionManager.new('localhost', 11_211, :tcp, { socket_max_failures: 2 }) }

    it 'keeps counting failures across a reconnect until a request succeeds' do
      assert_raises(Dalli::RetryableNetworkError) { manager.error_on_request!('first failure') }
      manager.up! # a successful reconnect must not reset the count

      assert_raises(Dalli::NetworkError) { manager.error_on_request!('second failure') }
    end

    it 'resets the count when a request completes' do
      assert_raises(Dalli::RetryableNetworkError) { manager.error_on_request!('first failure') }
      manager.start_request!
      manager.finish_request!

      assert_raises(Dalli::RetryableNetworkError) { manager.error_on_request!('next failure') }
    end
  end

  describe '#request_sent?' do
    let(:manager) do
      Dalli::Protocol::ConnectionManager.new('localhost', 11_211, :tcp, { socket_failure_delay: 0 }).tap do |m|
        m.instance_variable_set(:@sock, sock)
      end
    end
    # Accepts writes; every read hits EOF
    let(:sock) do
      Class.new do
        def write(bytes) = bytes.bytesize
        def gets(*) = nil
        def close; end
      end.new
    end

    it 'is false until the request in progress writes to the socket' do
      manager.start_request!
      manager.write("mn\r\n")

      refute_predicate manager, :request_sent?

      manager.flush

      assert_predicate manager, :request_sent?
    end

    it 'is reset when a request starts or finishes' do
      manager.start_request!
      manager.flushed_write("mn\r\n")
      manager.finish_request!

      refute_predicate manager, :request_sent?

      manager.start_request!

      refute_predicate manager, :request_sent?
    end

    it 'ignores writes made outside a request' do
      manager.flushed_write("version\r\n")

      refute_predicate manager, :request_sent?
      err = assert_raises(Dalli::RetryableNetworkError) { manager.read_line }
      refute_predicate err, :request_sent?
    end

    it 'is carried by the error raised for a failed request' do
      manager.start_request!
      manager.flushed_write("mn\r\n")

      err = assert_raises(Dalli::RetryableNetworkError) { manager.read_line }
      assert_predicate err, :request_sent?
      refute_predicate manager, :request_sent?
    end

    it 'defaults to false on an error raised without it' do
      refute_predicate Dalli::RetryableNetworkError.new('transient'), :request_sent?
    end
  end

  describe '#request_in_progress?' do
    it 'returns false initially' do
      refute_predicate connection_manager, :request_in_progress?
    end

    it 'returns true after start_request!' do
      connection_manager.start_request!

      assert_predicate connection_manager, :request_in_progress?
    end

    it 'returns false after finish_request!' do
      connection_manager.start_request!
      connection_manager.finish_request!

      refute_predicate connection_manager, :request_in_progress?
    end
  end

  describe '#start_request!' do
    it 'sets request_in_progress to true' do
      connection_manager.start_request!

      assert_predicate connection_manager, :request_in_progress?
    end

    it 'raises when request already in progress' do
      connection_manager.start_request!

      error = assert_raises(RuntimeError) do
        connection_manager.start_request!
      end

      assert_match(/Request already in progress/, error.message)
    end
  end

  describe '#finish_request!' do
    it 'sets request_in_progress to false' do
      connection_manager.start_request!
      connection_manager.finish_request!

      refute_predicate connection_manager, :request_in_progress?
    end

    it 'raises when no request in progress' do
      error = assert_raises(RuntimeError) do
        connection_manager.finish_request!
      end

      assert_match(/No request in progress/, error.message)
    end

    it 'resets the failure count' do
      connection_manager.instance_variable_set(:@fail_count, 1)
      connection_manager.start_request!
      connection_manager.finish_request!

      assert_equal 0, connection_manager.instance_variable_get(:@fail_count)
    end
  end

  describe '#finish_unanswered_request!' do
    it 'ends the request and keeps the failure count' do
      connection_manager.instance_variable_set(:@fail_count, 1)
      connection_manager.start_request!
      connection_manager.finish_unanswered_request!

      refute_predicate connection_manager, :request_in_progress?
      assert_equal 1, connection_manager.instance_variable_get(:@fail_count)
    end

    it 'raises when no request in progress' do
      error = assert_raises(RuntimeError) do
        connection_manager.finish_unanswered_request!
      end

      assert_match(/No request in progress/, error.message)
    end
  end

  describe '#abort_request!' do
    it 'sets request_in_progress to false without error' do
      connection_manager.start_request!
      connection_manager.abort_request!

      refute_predicate connection_manager, :request_in_progress?
    end

    it 'does not raise when no request in progress' do
      # Should not raise
      connection_manager.abort_request!

      refute_predicate connection_manager, :request_in_progress?
    end
  end

  describe '#reconnect_down_server?' do
    it 'returns true when server has never been down' do
      assert_predicate connection_manager, :reconnect_down_server?
    end

    it 'returns false when down_retry_delay has not passed' do
      connection_manager.instance_variable_set(:@last_down_at, Time.now)

      refute_predicate connection_manager, :reconnect_down_server?
    end

    it 'returns true when down_retry_delay has passed' do
      # Set down_retry_delay to 0 for test
      cm = Dalli::Protocol::ConnectionManager.new(hostname, port, socket_type, { down_retry_delay: 0 })
      cm.instance_variable_set(:@last_down_at, Time.now - 1)

      assert_predicate cm, :reconnect_down_server?
    end
  end

  describe '#reconnect_on_fork' do
    it 'establishes a new connection after closing the old one' do
      socket_mock = Minitest::Mock.new
      socket_mock.expect(:close, nil)

      new_socket = Object.new

      connection_manager.instance_variable_set(:@sock, socket_mock)
      connection_manager.define_singleton_method(:establish_connection) do
        @sock = new_socket
      end

      with_nil_logger do
        connection_manager.reconnect_on_fork
      end

      socket_mock.verify

      assert_equal new_socket, connection_manager.sock
    end
  end

  describe 'write buffering' do
    # Records what reaches the socket, and how it was closed.
    let(:socket) do
      Class.new do
        attr_reader :written, :closed_via

        def initialize
          @written = []
        end

        def write(*parts)
          @written << parts.join
          parts.sum(&:bytesize)
        end

        # Takes everything, as a socket with room in its buffer does
        def write_nonblock(bytes, exception: true) # rubocop:disable Lint/UnusedMethodArgument
          write(bytes)
        end

        def gets(_sep, _limit = nil)
          "HD\r\n"
        end

        def close
          @closed_via = :close
        end

        def to_io
          sock = self
          Object.new.tap { |io| io.define_singleton_method(:close) { sock.instance_variable_set(:@closed_via, :fd) } }
        end
      end.new
    end

    before { connection_manager.instance_variable_set(:@sock, socket) }

    it 'holds writes until flushed' do
      connection_manager.write("mn\r\n")
      connection_manager.write("mn\r\n")

      assert_empty socket.written

      connection_manager.flush

      assert_equal ["mn\r\nmn\r\n"], socket.written
    end

    # A TLS socket sends each argument of write(*parts) as its own record
    it 'sends a flush as one write of one string, joining mixed encodings as bytes' do
      calls = []
      sock = Object.new
      sock.define_singleton_method(:write) do |*parts|
        calls << parts
        parts.sum(&:bytesize)
      end
      connection_manager.instance_variable_set(:@sock, sock)
      utf8 = 'clé'
      binary = "\xFF\xFE".b

      connection_manager.write(utf8)
      connection_manager.write(binary)
      connection_manager.flush

      assert_equal 1, calls.size
      assert_equal 1, calls[0].size
      assert_equal utf8.b + binary, calls[0][0]
      assert_equal Encoding::BINARY, calls[0][0].encoding
    end

    it 'sends the buffer once it grows past the flush size' do
      big = 'x' * Dalli::Protocol::ConnectionManager::WRITE_BUFFER_FLUSH_BYTES

      connection_manager.write(big)

      assert_equal [big], socket.written
    end

    it 'sends pending writes before reading a reply' do
      connection_manager.write("mn\r\n")

      assert_equal "HD\r\n", connection_manager.read_line
      assert_equal ["mn\r\n"], socket.written
    end

    it 'discards pending writes, and closes only the file descriptor, in a forked child' do
      connection_manager.instance_variable_set(:@pid, -1) # Impossible PID
      connection_manager.write("ma counter q\r\n")

      connection_manager.close

      assert_empty socket.written
      assert_equal :fd, socket.closed_via
    end

    it 'discards pending writes when closed' do
      connection_manager.instance_variable_set(:@pid, Process.pid)
      connection_manager.write("ma counter q\r\n")

      connection_manager.close
      connection_manager.instance_variable_set(:@sock, socket)
      connection_manager.flush

      assert_empty socket.written
      assert_equal :close, socket.closed_via
    end
  end

  describe '#fork_detected?' do
    it 'returns false when pid is nil' do
      refute_predicate connection_manager, :fork_detected?
    end

    it 'returns false when pid matches current process' do
      connection_manager.instance_variable_set(:@pid, Process.pid)

      refute_predicate connection_manager, :fork_detected?
    end

    it 'returns true when pid differs from current process' do
      connection_manager.instance_variable_set(:@pid, -1) # Impossible PID

      assert_predicate connection_manager, :fork_detected?
    end
  end

  describe '#up!' do
    it 'resets down info, but not the failure count' do
      connection_manager.instance_variable_set(:@fail_count, 1)
      connection_manager.instance_variable_set(:@down_at, Time.now)
      connection_manager.instance_variable_set(:@last_down_at, Time.now)

      with_nil_logger do
        connection_manager.up!
      end

      # A reconnect alone doesn't prove the server healthy; the count resets
      # when a request completes (see 'failure counting')
      assert_equal 1, connection_manager.instance_variable_get(:@fail_count)
      assert_nil connection_manager.instance_variable_get(:@down_at)
      assert_nil connection_manager.instance_variable_get(:@last_down_at)
    end
  end

  describe '#error_on_request!' do
    it 'increments fail count' do
      initial_count = connection_manager.instance_variable_get(:@fail_count)

      with_nil_logger do
        assert_raises(Dalli::NetworkError) do
          connection_manager.error_on_request!('test error')
        end
      end

      assert_equal initial_count + 1, connection_manager.instance_variable_get(:@fail_count)
    end

    it 'marks server down after max failures' do
      cm = Dalli::Protocol::ConnectionManager.new(hostname, port, socket_type, { socket_max_failures: 1 })

      with_nil_logger do
        error = assert_raises(Dalli::NetworkError) do
          cm.error_on_request!('test error')
        end

        assert_match(/is down/, error.message)
      end
    end
  end

  unless RUBY_ENGINE == 'jruby'
    describe 'exact-length reads' do
      def connection_manager_with_socket(socket)
        manager = Dalli::Protocol::ConnectionManager.new(
          'localhost',
          11_211,
          :tcp,
          socket_failure_delay: nil,
          socket_max_failures: 2
        )
        manager.instance_variable_set(:@sock, socket)
        manager
      end

      it 'returns the full buffer from a single read, binary-safe' do
        socket = ContractReadSocket.new("a\x00\xFFz".b)
        manager = connection_manager_with_socket(socket)

        result = manager.read_exact(4)

        assert_equal "a\x00\xFFz".b, result
        assert_equal Encoding::BINARY, result.encoding
        assert_equal [4], socket.read_calls
        # #read shares the same fill semantics (both delegate to read_bytes).
        assert_equal 'xyz', connection_manager_with_socket(ContractReadSocket.new('xyz')).read(3)
      end

      it 'raises and closes the dirty socket on a premature EOF (nil)' do
        socket = ContractReadSocket.new(nil)
        manager = connection_manager_with_socket(socket)

        assert_raises(Dalli::RetryableNetworkError) { manager.read_exact(5) }
        assert_predicate socket, :closed?
        refute_predicate manager, :connected?
      end

      it 'raises and closes the dirty socket on a short read (EOF mid-response)' do
        socket = ContractReadSocket.new('abc')
        manager = connection_manager_with_socket(socket)

        assert_raises(Dalli::RetryableNetworkError) { manager.read(5) }
        assert_predicate socket, :closed?
      end
    end
  end
end
