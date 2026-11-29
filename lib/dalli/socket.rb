# frozen_string_literal: true

require 'openssl'
require 'rbconfig'

module Dalli
  ##
  # Various socket implementations used by Dalli.
  ##
  module Socket
    # Timeout for establishing a connection: connect_timeout if set,
    # otherwise socket_timeout.
    def self.connect_timeout_for(options)
      options[:connect_timeout] || options[:socket_timeout]
    end

    ##
    # Common methods for all socket implementations.
    ##
    module InstanceMethods
      READ_CHUNK_SIZE = 8196
      # Give the response parser control between bounded socket reads. In
      # particular, a peer continuously sending a header without CRLF must
      # not keep this method appending forever.
      MAX_AVAILABLE_BYTES = READ_CHUNK_SIZE * 8

      # Reads whatever is available without blocking. A read that returns less
      # than a full chunk means the socket was drained, so we stop there rather
      # than spend another read_nonblock call just to get :wait_readable back.
      # Callers keep waiting on IO.select for anything that arrives later.
      def read_available(reusable_buffer = nil)
        if reusable_buffer
          value = read_nonblock([READ_CHUNK_SIZE, MAX_AVAILABLE_BYTES].min, reusable_buffer, exception: false)
          case value
          when :wait_writable, :wait_readable
            return reusable_buffer.clear
          when nil
            raise Errno::ECONNRESET, "Connection reset: #{logged_options.inspect}"
          end
          return value if drained_after?(value)
          return value if value.bytesize >= MAX_AVAILABLE_BYTES
        else
          value = ''.b
        end

        buffer = ''.b
        loop do
          result = read_nonblock([READ_CHUNK_SIZE, MAX_AVAILABLE_BYTES - value.bytesize].min,
                                 buffer, exception: false)
          case result
          when :wait_writable, :wait_readable
            buffer.clear
            return value
          when nil
            raise Errno::ECONNRESET, "Connection reset: #{logged_options.inspect}"
          else
            value << result
            return value if drained_after?(result)
            return value if value.bytesize >= MAX_AVAILABLE_BYTES
          end
        end
      end

      # True when a read came back short and nothing is left buffered in-process.
      def drained_after?(chunk)
        chunk.bytesize < READ_CHUNK_SIZE && !buffered_data?
      end

      # Plain sockets keep nothing buffered in-process. See SSLSocket.
      def buffered_data?
        false
      end

      FILTERED_OUT_OPTIONS = %i[username password].freeze
      def logged_options
        options.except(*FILTERED_OUT_OPTIONS)
      end

      # JRuby doesn't support IO#timeout=, so use custom readfull implementation
      # CRuby 3.3+ has IO#timeout= which makes IO#read work with timeouts
      if RUBY_ENGINE == 'jruby'
        def readfull(count)
          value = String.new(capacity: count + 1)

          until value.bytesize == count
            result = read_nonblock(count - value.bytesize, exception: false)
            case result
            when :wait_readable
              wait_readable(options[:socket_timeout]) or raise Timeout::Error, "IO timeout: #{logged_options.inspect}"
            when :wait_writable
              wait_writable(options[:socket_timeout]) or raise Timeout::Error, "IO timeout: #{logged_options.inspect}"
            when nil
              raise Errno::ECONNRESET, "Connection reset: #{logged_options.inspect}"
            else
              value << result
            end
          end

          value
        end
        # rubocop:enable Metrics/AbcSize
      end
    end

    ##
    # Wraps the below TCP socket class in the case where the client
    # has configured a TLS/SSL connection between Dalli and the
    # Memcached server.
    ##
    class SSLSocket < ::OpenSSL::SSL::SSLSocket
      include Dalli::Socket::InstanceMethods

      def options
        io.options
      end

      # OpenSSL can hold decrypted bytes that IO.select won't report as readable.
      # With OpenSSL's default (no read-ahead) a short read has already used up
      # the current record, so this is normally 0; it guards read-ahead setups.
      #
      # jruby-openssl can take the next record off the socket during a short
      # read and hold it where neither pending nor IO.select sees it, so on
      # JRuby a read continues until the socket would block.
      def pending_data?
        pending.positive? || (@rbuffer && !@rbuffer.empty?)
      end

      if RUBY_ENGINE == 'jruby'
        def buffered_data?
          true
        end
      else
        def buffered_data?
          pending_data?
        end
      end

      unless method_defined?(:wait_readable)
        def wait_readable(timeout = nil)
          to_io.wait_readable(timeout)
        end
      end

      unless method_defined?(:wait_writable)
        def wait_writable(timeout = nil)
          to_io.wait_writable(timeout)
        end
      end
    end

    ##
    # A standard TCP socket between the Dalli client and the Memcached server.
    ##
    class TCP < TCPSocket
      include Dalli::Socket::InstanceMethods

      # options - supports enhanced logging in the case of a timeout
      attr_accessor :options

      # Expected parameter signature for unmodified TCPSocket#initialize.
      # Used to detect when gems like socksify or resolv-replace have monkey-patched
      # TCPSocket, which breaks the connect_timeout: keyword argument.
      TCPSOCKET_NATIVE_PARAMETERS = [[:rest]].freeze
      private_constant :TCPSOCKET_NATIVE_PARAMETERS

      def self.open(host, port, options = {})
        create_socket_with_timeout(host, port, options) do |sock|
          sock.options = { host: host, port: port }.merge(options)
          init_socket_options(sock, options)

          if options[:ssl_context]
            wrapping_ssl_socket(sock, host, options[:ssl_context],
                                options[:socket_timeout])
          else
            sock
          end
        end
      end

      # Detect and cache whether TCPSocket supports the connect_timeout: keyword argument.
      # Returns true for an unmodified TCPSocket on Ruby 3.0+, or for resolv-replace >= 0.2.0
      # which forwards keyword arguments through its patch.
      # Returns false when monkey-patched by gems like socksify or resolv-replace < 0.2.0.
      # rubocop:disable-next ThreadSafety/ClassInstanceVariable
      def self.supports_connect_timeout?
        return @supports_connect_timeout if defined?(@supports_connect_timeout)

        @supports_connect_timeout = RUBY_ENGINE == 'ruby' && RUBY_VERSION >= '3.0' &&
                                    ::TCPSocket.instance_method(:initialize).parameters.then do |params|
                                      params == TCPSOCKET_NATIVE_PARAMETERS || params.any? do |type, _|
                                        type == :keyrest
                                      end
                                    end
      end

      def self.create_socket_with_timeout(host, port, options)
        timeout = Dalli::Socket.connect_timeout_for(options)
        if supports_connect_timeout?
          # resolv_timeout bounds the DNS lookup, which connect_timeout doesn't cover
          sock = new(host, port, connect_timeout: timeout, resolv_timeout: timeout)
          yield(sock)
        else
          Timeout.timeout(timeout) do
            sock = new(host, port)
            yield(sock)
          end
        end
      end

      def self.init_socket_options(sock, options)
        # CRuby sets this on every socket; TruffleRuby doesn't, so a process
        # the app spawns would inherit the connection and hold it open
        sock.close_on_exec = true
        configure_tcp_options(sock, options)
        configure_socket_buffers(sock, options)
        configure_timeout(sock, options)
      end

      def self.configure_tcp_options(sock, options)
        sock.setsockopt(::Socket::IPPROTO_TCP, ::Socket::TCP_NODELAY, true)
        return unless options[:keepalive]

        sock.setsockopt(::Socket::SOL_SOCKET, ::Socket::SO_KEEPALIVE, true)
        configure_keepalive_timing(sock, options)
      end

      # The idle time before the first keepalive probe is TCP_KEEPIDLE on
      # Linux and TCP_KEEPALIVE on macOS. Each is nil where the engine doesn't
      # define it (JRuby on macOS defines only TCP_KEEPALIVE, and rejects it).
      KEEPALIVE_IDLE = if ::Socket.const_defined?(:TCP_KEEPIDLE)
                         ::Socket::TCP_KEEPIDLE
                       elsif ::Socket.const_defined?(:TCP_KEEPALIVE)
                         ::Socket::TCP_KEEPALIVE
                       end
      KEEPALIVE_INTERVAL = (::Socket::TCP_KEEPINTVL if ::Socket.const_defined?(:TCP_KEEPINTVL))
      KEEPALIVE_COUNT = (::Socket::TCP_KEEPCNT if ::Socket.const_defined?(:TCP_KEEPCNT))
      private_constant :KEEPALIVE_IDLE, :KEEPALIVE_INTERVAL, :KEEPALIVE_COUNT

      # Seconds a connection may sit idle before the first keepalive probe,
      # unless keepalive_idle says otherwise. Linux and macOS wait 7200, longer
      # than many firewalls, NAT gateways and EC2 connection tracking (350 on
      # Nitro v6) keep an idle connection, so they forget it and the next
      # request on it waits out socket_timeout.
      DEFAULT_KEEPALIVE_IDLE = 120

      # keepalive_idle unset lowers the idle time to DEFAULT_KEEPALIVE_IDLE
      # without raising one the host has set lower; false leaves the kernel's.
      # keepalive_interval and keepalive_count are left to the kernel unless set.
      def self.configure_keepalive_timing(sock, options)
        idle = options[:keepalive_idle]
        if idle.nil?
          lower_keepalive_option(sock, KEEPALIVE_IDLE, DEFAULT_KEEPALIVE_IDLE)
        elsif idle
          set_keepalive_option(sock, KEEPALIVE_IDLE, idle)
        end
        set_keepalive_option(sock, KEEPALIVE_INTERVAL, options[:keepalive_interval]) if options[:keepalive_interval]
        set_keepalive_option(sock, KEEPALIVE_COUNT, options[:keepalive_count]) if options[:keepalive_count]
      end

      def self.set_keepalive_option(sock, optname, value)
        return unless optname

        sock.setsockopt(::Socket::IPPROTO_TCP, optname, value)
      rescue Errno::ENOPROTOOPT, Errno::EOPNOTSUPP
        # The engine or platform doesn't support it; keepalive still works
        # with the kernel's timing
        nil
      end

      def self.lower_keepalive_option(sock, optname, value)
        return unless optname

        current = sock.getsockopt(::Socket::IPPROTO_TCP, optname).int
        sock.setsockopt(::Socket::IPPROTO_TCP, optname, value) if current > value
      rescue Errno::ENOPROTOOPT, Errno::EOPNOTSUPP
        nil
      end

      def self.configure_socket_buffers(sock, options)
        sock.setsockopt(::Socket::SOL_SOCKET, ::Socket::SO_RCVBUF, options[:rcvbuf]) if options[:rcvbuf]
        sock.setsockopt(::Socket::SOL_SOCKET, ::Socket::SO_SNDBUF, options[:sndbuf]) if options[:sndbuf]
      end

      def self.configure_timeout(sock, options)
        return unless options[:socket_timeout]

        if sock.respond_to?(:timeout=)
          # Ruby 3.2+ has IO#timeout for reliable cross-platform timeout handling
          sock.timeout = options[:socket_timeout]
        else
          # Ruby 3.1 fallback using socket options
          # struct timeval has architecture-dependent sizes (time_t, suseconds_t)
          seconds, fractional = options[:socket_timeout].divmod(1)
          microseconds = (fractional * 1_000_000).to_i
          timeval = pack_timeval(sock, seconds, microseconds)

          sock.setsockopt(::Socket::SOL_SOCKET, ::Socket::SO_RCVTIMEO, timeval)
          sock.setsockopt(::Socket::SOL_SOCKET, ::Socket::SO_SNDTIMEO, timeval)
        end
      end

      # Pack formats for struct timeval across architectures.
      # Uses fixed-size formats for JRuby compatibility (JRuby doesn't support _ modifier on q).
      # - ll: 8 bytes (32-bit time_t, 32-bit suseconds_t)
      # - qq: 16 bytes (64-bit time_t, 64-bit suseconds_t or padded 32-bit)
      TIMEVAL_PACK_FORMATS = %w[ll qq].freeze
      TIMEVAL_TEST_VALUES = [0, 0].freeze

      # Detect and cache the correct pack format for struct timeval on this platform.
      # Different architectures have different sizes for time_t and suseconds_t.
      # rubocop:disable-next ThreadSafety/ClassInstanceVariable
      def self.timeval_pack_format(sock)
        @timeval_pack_format ||= begin
          expected_size = sock.getsockopt(::Socket::SOL_SOCKET, ::Socket::SO_RCVTIMEO).data.bytesize
          TIMEVAL_PACK_FORMATS.find { |fmt| TIMEVAL_TEST_VALUES.pack(fmt).bytesize == expected_size } || 'll'
        end
      end

      def self.pack_timeval(sock, seconds, microseconds)
        [seconds, microseconds].pack(timeval_pack_format(sock))
      end

      # Closes the TCP socket if the handshake fails or times out, so a failed
      # attempt doesn't hold a file descriptor until GC.
      def self.wrapping_ssl_socket(tcp_socket, host, ssl_context, timeout = nil)
        warn_if_unverified(ssl_context)
        connected = false
        ssl_socket = Dalli::Socket::SSLSocket.new(tcp_socket, ssl_context)
        ssl_socket.hostname = host
        ssl_socket.sync_close = true
        # The underlying TCP socket's IO#timeout= does not reliably bound
        # OpenSSL's blocking handshake on Ruby 3.3.
        Timeout.timeout(timeout) { ssl_socket.connect }
        connected = true
        ssl_socket
      ensure
        tcp_socket.close unless connected
      end

      # Class variable to track whether the TLS verification warning has been logged
      @@ssl_verification_warning_logged = false # rubocop:disable Style/ClassVars

      # Verification comes entirely from the caller's ssl_context, and a bare
      # SSLContext.new verifies nothing, so warn (once per process) when the
      # certificate or the hostname won't be checked.
      def self.warn_if_unverified(ssl_context)
        return if @@ssl_verification_warning_logged

        problem = if !ssl_context.verify_mode.to_i.anybits?(::OpenSSL::SSL::VERIFY_PEER)
                    'verify_mode is VERIFY_NONE, so the server certificate is not checked'
                  elsif !ssl_context.verify_hostname
                    'verify_hostname is false, so the certificate is not checked against the hostname'
                  end
        return unless problem

        Dalli.logger.warn "SECURITY WARNING: Dalli's ssl_context #{problem}. " \
                          'Use ssl_context.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER, ' \
                          'verify_hostname: true) to verify the server.'
        @@ssl_verification_warning_logged = true # rubocop:disable Style/ClassVars
      end
    end

    if /mingw|mswin/.match?(RbConfig::CONFIG['host_os'])
      ##
      # UNIX domain sockets are not supported on Windows platforms.
      ##
      class UNIX
        def initialize(*_args)
          raise Dalli::DalliError, 'Unix sockets are not supported on Windows platform.'
        end
      end
    else

      ##
      # UNIX represents a UNIX domain socket, which is an interprocess communication
      # mechanism between processes on the same host.  Used when the Memcached server
      # is running on the same machine as the Dalli client.
      ##
      class UNIX < UNIXSocket
        include Dalli::Socket::InstanceMethods

        # options - supports enhanced logging in the case of a timeout
        # server  - used to support IO.select in the pipelined getter
        attr_accessor :options

        def self.open(path, options = {})
          Timeout.timeout(Dalli::Socket.connect_timeout_for(options)) do
            sock = new(path)
            sock.options = { path: path }.merge(options)
            init_socket_options(sock, options)
            sock
          end
        end

        def self.init_socket_options(sock, options)
          # Not inherited by spawned processes; see TCP.init_socket_options
          sock.close_on_exec = true
          # https://man7.org/linux/man-pages/man7/unix.7.html
          sock.setsockopt(::Socket::SOL_SOCKET, ::Socket::SO_SNDBUF, options[:sndbuf]) if options[:sndbuf]
          sock.timeout = options[:socket_timeout] if options[:socket_timeout] && sock.respond_to?(:timeout=)
        end
      end
    end
  end
end
