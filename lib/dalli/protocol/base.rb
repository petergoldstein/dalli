# frozen_string_literal: true

require 'forwardable'
require 'socket'
require 'timeout'

module Dalli
  module Protocol
    ##
    # Base class for a single Memcached server, containing logic common to all
    # protocols.  Contains logic for managing connection state to the server and value
    # handling.
    ##
    class Base
      extend Forwardable

      attr_accessor :weight, :options

      def_delegators :@value_marshaller, :serializer, :compressor, :compression_min_size, :compress_by_default?
      def_delegators :@connection_manager, :name, :hostname, :port, :close, :socket_timeout,
                     :socket_type, :up!, :down!, :write, :reconnect_down_server?, :raise_down_error,
                     :quiet_responses_pending?

      # Delegated by hand rather than with def_delegators because they run on
      # every request, and a plain method call is cheaper than a Forwardable one.
      def connected?
        @connection_manager.connected?
      end

      def flushed_write(bytes)
        @connection_manager.flushed_write(bytes)
      end

      # Written out rather than delegated: a multi-server get_multi calls it for
      # every server, and a plain method call is cheaper than a Forwardable one.
      def sock
        @connection_manager.sock
      end

      def initialize(attribs, client_options = {})
        hostname, port, socket_type, @weight, user_creds = ServerConfigParser.parse(attribs)
        # Credentials are unused since Dalli 5: warned about, and not kept
        warn_uri_credentials(user_creds)
        @options = client_options
        @raw_mode = client_options[:raw]
        @defer_drain = client_options[:defer_drain] ? true : false
        @verify_reply_keys = client_options[:verify_reply_keys] ? true : false
        @value_marshaller = @raw_mode ? StringMarshaller.new(@options) : ValueMarshaller.new(@options)
        @connection_manager = ConnectionManager.new(hostname, port, socket_type, @options)
        @connection_manager.max_reply_value_bytes = @value_marshaller.max_response_bytes
      end

      # Returns true if client is in raw mode (no serialization/compression).
      # In raw mode, we can skip requesting bitflags from the server.
      def raw_mode?
        @raw_mode
      end

      # True when values should come back as stored: the client is in raw mode,
      # or this request passed raw: true. Retrieval paths use it to skip
      # requesting flags, so a stored value is never deserialized or
      # decompressed for a caller who asked for raw bytes.
      def raw_request?(options)
        raw_mode? || (options.is_a?(Hash) && options[:raw]) ? true : false
      end

      # Chokepoint method for error handling and ensuring liveness
      def request(opkey, *args)
        @connection_manager.check_deadline!
        verify_state(opkey)

        begin
          request_completed = false
          # Drained before the request starts, so a failure while draining
          # isn't taken for one after this request was sent
          drain_pending_quiet_responses(opkey)
          @connection_manager.start_request!
          response = send(opkey, *args)
          finish_request(opkey)
          request_completed = true
          response
        rescue Dalli::RetryableNetworkError => e
          raise_unless_resend_safe!(e, opkey, args)
          raise
        rescue Dalli::MarshalError, Dalli::UnmarshalError, Dalli::ValueOverMaxSize => e
          log_marshal_err(args.first, e) if e.is_a?(Dalli::MarshalError)
          # Raised only while the connection is clean: a value is marshalled
          # before any of its request is written, and write_multi_req raises
          # only after reading every reply. Likewise a value is unmarshalled
          # only after its reply is read, and the multi-gets raise only after
          # reading every reply. Closing the connection would discard earlier
          # quiet writes still waiting in the write buffer.
          @connection_manager.abort_request!
          request_completed = true
          raise
        rescue Dalli::DalliError
          raise
        rescue StandardError => e
          log_unexpected_err(e)
          close
          raise
        ensure
          # If the begin block didn't complete -- any exception, including a
          # non-StandardError such as Async::Stop or Thread#kill, which the
          # rescue clauses above never see -- tear down the connection so a
          # half-used client isn't returned to the pool.
          #
          # The local flag is deliberate: reading $ERROR_INFO here would see
          # the *outer* exception when `request` is called from inside a
          # rescue clause (a common cache-fallback shape), and would then
          # falsely tear down the pipelined_get happy path, which leaves
          # @request_in_progress true on purpose until the caller drains.
          close unless request_completed
        end
      end

      ##
      # Boolean method used by clients of this class to determine if this
      # particular memcached instance is available for use.
      def alive?
        ensure_connected!
      rescue Dalli::RetryableNetworkError => e
        # A single connection attempt failure is retryable -- the same
        # contract #request enforces on the send/receive path. Retrying here
        # lets error_on_request!'s own fail-count threshold decide when to
        # give up: it keeps raising RetryableNetworkError until
        # socket_max_failures is reached, then raises a terminal
        # NetworkError via down!, which the next rescue converts to false.
        # Without this, a single transient hiccup during the liveness check
        # itself -- as opposed to an actual request -- would report this
        # server as not alive even though it would have reconnected fine.
        Dalli.logger.debug { e.inspect }
        Dalli.logger.debug { "retrying connection attempt to #{name} because of network error" }
        retry
      rescue Dalli::NetworkError
        # ensure_connected! raises a NetworkError if connection fails.  We
        # want to capture that error and convert it to a boolean value here.
        false
      end

      def lock!; end

      def unlock!; end

      # Start reading key/value pairs from this connection. This is usually called
      # after a series of GETKQ commands. A NOOP is sent, and the server begins
      # flushing responses for kv pairs that were found.
      #
      # Returns nothing.
      def pipeline_response_setup
        verify_pipelined_state(:getkq)
        write_noop
        # Use ensure_ready instead of reset to preserve any data already buffered
        # while this get_multi's interleaved requests were sent
        response_buffer.ensure_ready
      end

      # Attempt to receive and parse as many key/value pairs as possible
      # from this server. After #pipeline_response_setup, this should be invoked
      # repeatedly whenever this server's socket is readable until
      # #pipeline_complete?.
      #
      # When a block is given, yields (key, value, cas) for each response,
      # avoiding intermediate Hash allocation. Returns nil.
      # Without a block, returns a Hash of { key => [value, cas] }.
      def pipeline_next_responses(&block)
        return abandon_pipeline if @pipeline_out_of_step

        reconnect_on_pipeline_complete!
        values = nil

        # Only the read is socket I/O. The caller's block runs below, outside
        # this rescue, so an Errno or Timeout::Error it raises reaches the
        # caller instead of being mistaken for a network failure (which closed
        # the connection and retried the whole get_multi, yielding keys twice).
        begin
          response_buffer.read
        rescue SystemCallError, *TIMEOUT_ERRORS, *SSL_ERRORS, EOFError => e
          @connection_manager.error_on_request!(e)
        end

        status, cas, key, value = response_buffer.process_single_getk_response
        # status is not nil only if we have a full response to parse
        # in the buffer
        until status.nil?
          # If the status is ok and key is nil, then this is the response
          # to the noop at the end of the pipeline
          finish_pipeline && break if status && key.nil?

          @pipeline_response_count += 1
          raise Dalli::DalliError, 'Too many get_multi replies' if @pipeline_response_count > @expected_response_count

          # A key that wasn't requested means the replies are out of step
          # (see expect_reply_keys): keep what was read so far, drop the rest
          if unexpected_reply_key?(key)
            abandon_pipeline
            break
          end

          # If the status is ok and the key is not nil, then this is a
          # getkq response with a value that we want to set in the response hash.
          # A false status is a reply to skip (see getk_response_from_buffer).
          if status && key
            if block
              yield key, value, cas
            else
              values ||= {}
              values[key] = [value, cas]
            end
          end

          # A request to this server from inside the block closes the
          # connection, and with it the rest of this get_multi's replies
          raise_pipeline_closed unless response_buffer.in_progress?

          # Get the next response from the buffer
          status, cas, key, value = response_buffer.process_single_getk_response
        end

        values || {}
      end

      # Abort current pipelined get, when the get_multi stopped before reading
      # all its replies: the caller's block raised or broke, an external
      # timeout fired, or another server failed. The underlying socket is
      # disconnected, and the exception is swallowed.
      #
      # Returns nothing.
      def pipeline_abort
        clear_pipeline
        if connected?
          # Closes the connection, which ensures that our connection is in a
          # clean state for future requests. This server didn't fail, so it
          # doesn't count toward socket_max_failures.
          #
          # close also ends the request, in an ensure. The request stays in
          # progress until then, so if an interrupt (Thread#raise,
          # Timeout.timeout) lands before the close, the next request's
          # confirm_ready! still closes the connection. Ending the request
          # first would leave unread replies on a connection that looks idle.
          Dalli.logger.debug { "#{name} get_multi stopped before reading all replies; closing the connection" }
          @connection_manager.close
        else
          @connection_manager.abort_request!
        end
        true
      end

      # A pipelined get waited socket_timeout for this server to send
      # anything. Counted as a failed read, like a get's read timeout: raises
      # Dalli::RetryableNetworkError, or Dalli::NetworkError once the server
      # reaches socket_max_failures and is marked down.
      def pipeline_timed_out!
        clear_pipeline
        # Raised and rescued so that down! records it as the reason
        raise IO::TimeoutError, "No reply to get_multi within #{@connection_manager.socket_timeout}s"
      rescue IO::TimeoutError => e
        @connection_manager.error_on_request!(e)
      end

      # Did the last call to #pipeline_response_setup complete successfully?
      def pipeline_complete?
        !response_buffer.in_progress?
      end

      # Hands back the right to regenerate the invalidated items that the
      # finished pipelined get read; see Meta#release_recache
      def pipeline_release_recaches(options = nil)
        keys = response_processor.take_won_recache_keys
        request(:release_recache, keys, options) if keys
      end

      # Replies that arrived while the request was sent, which IO.select
      # can't see (see ConnectionManager#send_while_reading)
      def held_replies?
        @connection_manager.held_replies?
      end

      def quiet?
        Thread.current[::Dalli::QUIET]
      end
      alias multi? quiet?

      # NOTE: Additional public methods should be overridden in Dalli::Threadsafe

      private

      # Dalli::Client strips credentials before a server is built, so this is
      # only for a server built directly from a URI with them
      def warn_uri_credentials(user_creds)
        return if user_creds[:username].nil? && user_creds[:password].nil?

        Dalli.logger.warn(ServersArgNormalizer::URI_CREDENTIAL_WARNING)
      end

      # Requests that leave memcached in the same state, and get the same kind
      # of reply, when it applies them twice. Only these are retried after a
      # failure that came once some of the request was sent, since memcached
      # may have applied it and only the reply was lost. A set, replace or
      # delete is in this group only without a CAS (see #resend_safe?). :cas
      # is the read behind get_cas.
      RESEND_SAFE_OPS = %i[get gat touch cas version stats reset_stats noop flush
                           read_multi_req read_multi_with_metadata_req pipelined_get pipelined_get_interleaved
                           write_multi_req pipelined_set delete_multi_req pipelined_delete
                           finish_pipelined_delete].freeze
      private_constant :RESEND_SAFE_OPS

      # A request that may have been applied, and can't safely be sent again,
      # fails with a NetworkError the callers don't retry. Sending it again
      # would apply an incr, decr, append or prepend twice, or report an add
      # or CAS write that succeeded as failed.
      def raise_unless_resend_safe!(err, opkey, args)
        return unless err.request_sent?
        return if resend_safe?(opkey, args)

        raise Dalli::NetworkError, "#{name}: #{opkey} failed after it was sent, so it may have been applied; " \
                                   "not retrying it. #{err.message}"
      end

      def resend_safe?(opkey, args)
        case opkey
        # A replace sent again stores the same value, as a set does
        when :set, :replace then no_cas?(args[3])
        when :delete then no_cas?(args[1])
        # With N or R, only the first request wins the recache race; a resent
        # one would report the race lost to the caller that won it
        when :meta_get then !(args[1] && (args[1][:vivify_ttl] || args[1][:recache_ttl]))
        else RESEND_SAFE_OPS.include?(opkey)
        end
      end

      # A CAS of 0 or nil means an unconditional write
      def no_cas?(cas)
        cas.nil? || cas.to_i.zero?
      end

      # Only a request whose reply was read resets the failure count. Otherwise
      # a server that takes set_multi's writes, then drops the connection before
      # the noop's reply, would be back at zero on every retry, never reach
      # socket_max_failures, and be retried forever.
      def finish_request(opkey)
        case opkey
        # Finished by finish_pipeline, once the replies are read
        when :pipelined_get, :pipelined_get_interleaved then nil
        when :pipelined_set, :pipelined_delete then @connection_manager.finish_unanswered_request!
        else
          if quiet? && opkey != :noop
            # Its reply is left on the socket; the end of the quiet block, or
            # the next non-quiet request, reads it
            @connection_manager.mark_quiet_responses_pending!
            @connection_manager.finish_unanswered_request!
          else
            @connection_manager.finish_request!
          end
        end
      end

      ALLOWED_QUIET_OPS = %i[add replace set delete incr decr append prepend flush noop].freeze
      private_constant :ALLOWED_QUIET_OPS

      # Reads the replies still pending from quiet requests before any
      # non-quiet request, which reads a reply of its own. With defer_drain,
      # quiet blocks leave their replies unread. Without it, a quiet block
      # reads them at its end, but the connection is shared: another thread or
      # fiber (quiet? is fiber-local) can make a request while the block is
      # still open, and would otherwise read the block's replies as its own.
      # The noop also sends any quiet requests still buffered.
      def drain_pending_quiet_responses(opkey)
        return unless @connection_manager.quiet_responses_pending? && opkey != :noop && !quiet?

        noop
      end

      def verify_allowed_quiet!(opkey)
        return if ALLOWED_QUIET_OPS.include?(opkey)

        raise Dalli::NotPermittedMultiOpError, "The operation #{opkey} is not allowed in a quiet block."
      end

      ##
      # Checks to see if we can execute the specified operation.  Checks
      # whether the connection is in use, and whether the command is allowed
      ##
      def verify_state(opkey)
        @connection_manager.confirm_ready!
        verify_allowed_quiet!(opkey) if quiet?

        # The ensure_connected call has the side effect of connecting the
        # underlying socket if it is not connected, or there's been a disconnect
        # because of timeout or other error.  Method raises an error
        # if it can't connect
        raise_down_error unless ensure_connected!
      end

      def verify_pipelined_state(_opkey)
        @connection_manager.confirm_in_progress!
        raise_down_error unless connected?
      end

      # The socket connection to the underlying server is initialized as a side
      # effect of this call.  In fact, this is the ONLY place where that
      # socket connection is initialized.
      #
      # Both this method and connect need to be in this class so we can do auth
      # as required
      #
      # Since this is invoked exclusively in verify_state!, we don't need to worry about
      # thread safety.  Using it elsewhere may require revisiting that assumption.
      def ensure_connected!
        return true if connected?
        return false unless reconnect_down_server?

        connect # This call needs to be in this class so we can do auth
        connected?
      end

      def cache_nils?(opts)
        return false unless opts.is_a?(Hash)

        opts[:cache_nils] ? true : false
      end

      # Extracts opaque routing-token kwargs (:p_token, :l_token) from a
      # request-options Hash so they can be splatted into a RequestFormatter
      # call. Returns {} when neither is set, so the splat is a no-op on the
      # common path. Validation (type, forbidden bytes) happens at the
      # wire-formatter level, where it can raise uniformly regardless of how
      # the token reached the formatter.
      def routing_token_kwargs(opts)
        return {} unless routing_tokens?(opts)

        { p_token: opts[:p_token], l_token: opts[:l_token] }
      end

      def routing_tokens?(opts)
        opts.is_a?(Hash) && (opts[:p_token] || opts[:l_token]) ? true : false
      end

      # Maps the client-facing meta-delete options onto RequestFormatter's flag
      # names, so they can be splatted into a meta_delete call.  Returns {} when
      # none are set, keeping the splat a no-op on the common path.
      #
      # :tombstone_ttl becomes the T flag, which is the same TTL the formatter
      # already accepted -- deliberately not a second TTL parameter, since two
      # would allow emitting two T tokens in one request.  It is sanitized like
      # every other TTL Dalli sends.
      def tombstone_kwargs(opts)
        return {} unless opts.is_a?(Hash)

        kwargs = {}
        kwargs[:stale] = true if opts[:invalidate]
        kwargs[:ttl] = TtlSanitizer.sanitize(opts[:tombstone_ttl]) if opts[:tombstone_ttl]
        kwargs[:drop_value] = true if opts[:drop_value]
        kwargs
      end

      def connect
        handshake_completed = false
        @connection_manager.within_connect_deadline do
          @connection_manager.establish_connection
          @version = version
        end
        handshake_completed = true
        up!
      ensure
        # connect runs outside #request's guard. If anything stops it before
        # the version reply is read -- including a non-StandardError such as
        # Thread#raise, Timeout.timeout or Async::Stop -- the reply is still
        # on a socket that counts as connected and idle, and the next request
        # would read it as its own. Close the socket so the next request
        # reconnects. A local flag, as in #request, so an outer exception
        # being handled doesn't count as a failure here.
        @connection_manager.close unless handshake_completed
      end

      # return_cas = false leaves the c flag off each request, for callers
      # (plain get_multi) that discard the CAS value. It is positional because
      # #request forwards only positional arguments.
      def pipelined_get(keys, options = nil, return_cas = true) # rubocop:disable Style/OptionalBooleanParameter
        # Clear buffer to remove any stale data from interrupted operations.
        # Use clear (not reset) to keep pipeline_complete? = true, which is
        # the expected state before pipeline_response_setup is called.
        response_buffer.clear
        response_buffer.raw = raw_request?(options)
        # Drops an error and keys held from a get_multi that stopped early
        response_processor.take_unmarshal_error
        response_processor.take_won_recache_keys
        expect_reply_keys(keys)

        # The terminating noop is sent by pipeline_response_setup
        write(quiet_get_requests(keys, options, return_cas: return_cas))
      end

      # For large batches, interleave writing requests with draining responses.
      # This prevents socket buffer deadlock when sending many keys.
      # Populates the provided results hash with any responses drained during send.
      def pipelined_get_interleaved(keys, chunk_size, results, options = nil)
        # Start with an empty buffer for draining during the send phase. Bytes
        # left by an earlier get_multi that stopped early belong to its replies.
        response_buffer.reset
        response_buffer.raw = raw_request?(options)
        # Drops an error and keys held from a get_multi that stopped early
        response_processor.take_unmarshal_error
        response_processor.take_won_recache_keys
        expect_reply_keys(keys)

        keys.each_slice(chunk_size) do |chunk|
          # Build and write this chunk of requests
          req = +''
          chunk.each do |key|
            req << quiet_get_request(key, options)
          end
          write(req)
          @connection_manager.flush

          # Drain any available responses directly into results hash
          drain_pipeline_responses(results)
        end
      end

      # Non-blocking read and processing of any available pipeline responses.
      # Used during interleaved pipelined gets to prevent buffer deadlock.
      # Populates the provided results hash directly to avoid allocation overhead.
      def drain_pipeline_responses(results)
        return unless connected?

        # Replies held while this chunk was sent first, then the socket
        return unless @connection_manager.held_replies? || sock.wait_readable(0)

        # Read available data without blocking
        response_buffer.read

        # Process any complete responses in the buffer
        loop do
          status, cas, key, value = response_buffer.process_single_getk_response
          break if status.nil? # No complete response available

          @pipeline_response_count += 1
          raise Dalli::DalliError, 'Too many get_multi replies' if @pipeline_response_count > @expected_response_count

          # Handled by the next pipeline_next_responses, once sending is done
          if unexpected_reply_key?(key)
            @pipeline_out_of_step = true
            break
          end

          results[key] = [value, cas] if status && key
        end
      rescue SystemCallError, Dalli::NetworkError
        # Ignore errors during drain - they'll be handled in fetch_responses
        nil
      end

      # Registered with the connection manager, which clears it whenever the
      # connection closes, so a new connection never parses an old one's bytes
      def response_buffer
        @response_buffer ||= ResponseBuffer.new(@connection_manager, response_processor).tap do |buffer|
          @connection_manager.response_buffer = buffer
        end
      end

      # A multi-get only accepts replies for the keys it asked for. memcached
      # names an item created by auto-create (ma or mg with N) for a
      # base64-encoded key by its raw bytes, without the b flag; such a key
      # can contain spaces or CR/LF, which split the reply header and make the
      # replies after it parse as different ones. A key that wasn't requested
      # is how that shows up.
      # Only with the verify_reply_keys option, since building the set costs a
      # multi-get about 15%. Dalli itself no longer creates such items (see
      # Meta#decr_incr); the check guards against ones that older versions or
      # other clients created, on memcached versions with the behavior.
      def expect_reply_keys(keys)
        @pipeline_out_of_step = false
        @expected_response_count = keys.size
        @pipeline_response_count = 0
        @expected_reply_keys = (keys.to_set { |k| reply_key_form(k) } if @verify_reply_keys)
      end

      def unexpected_reply_key?(key)
        !key.nil? && @expected_reply_keys && !@expected_reply_keys.include?(reply_key_form(key))
      end

      # Keys compared as bytes; ASCII keys compare equal in any encoding as is
      def reply_key_form(key)
        key.ascii_only? ? key : key.b
      end

      # Keeps what was read, drops the rest of this server's replies, and
      # closes the connection so nothing unread is left on it. Not a socket
      # failure, so it doesn't count toward socket_max_failures; the keys not
      # read are simply missing from the result.
      def abandon_pipeline
        Dalli.logger.warn { "#{name} replied to a get_multi with a key that wasn't requested; closing the connection" }
        @pipeline_out_of_step = false
        response_buffer.clear
        @connection_manager.close
        {}
      end

      # Called after the noop response is received at the end of a set
      # of pipelined gets. A value that couldn't be deserialized is raised
      # here, once all of this server's replies are read, so the connection
      # is left in step.
      def finish_pipeline
        response_buffer.clear
        @connection_manager.finish_request!
        unmarshal_error = response_processor.take_unmarshal_error
        raise unmarshal_error if unmarshal_error

        true # to simplify response
      end

      def reconnect_on_pipeline_complete!
        @connection_manager.reconnect! 'pipelined get has completed' if pipeline_complete?
      end

      def raise_pipeline_closed
        raise Dalli::DalliError, "The connection to #{name} closed while a get_multi was reading its replies " \
                                 '(a request made from inside the get_multi block?)'
      end

      def clear_pipeline
        response_buffer.clear
        @pipeline_out_of_step = false
        @expected_reply_keys = nil
        @expected_response_count = nil
        @pipeline_response_count = nil
      end

      # The single-server set_multi path passes its whole pairs hash as the
      # first argument; log only its keys, never the values
      def log_marshal_err(key, err)
        key = key.keys.join("', '") if key.is_a?(Hash)
        Dalli.logger.error "Marshalling error for key '#{key}': #{err.message}"
        Dalli.logger.error 'You are trying to cache a Ruby object which cannot be serialized to memcached.'
      end

      def log_unexpected_err(err)
        Dalli.logger.error "Unexpected exception during Dalli request: #{err.class.name}: #{err.message}"
        Dalli.logger.error err.backtrace.join("\n\t")
      end
    end
  end
end
