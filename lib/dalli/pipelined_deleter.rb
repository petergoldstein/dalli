# frozen_string_literal: true

module Dalli
  ##
  # Contains logic for the pipelined delete operations implemented by the client.
  # Efficiently deletes multiple keys by grouping requests by server
  # and using quiet mode to minimize round trips.
  ##
  class PipelinedDeleter
    include KeyGrouping

    def initialize(ring, key_manager)
      @ring = ring
      @key_manager = key_manager
    end

    ##
    # Deletes multiple keys from memcached.
    #
    # `req_options` is applied to every delete in the batch (see
    # Dalli::Client#delete for the supported meta-delete keys).
    #
    # @param keys [Array<String>] keys to delete
    # @return [Integer] the number of keys the server found and acted on. Only
    #   a key that did not exist decrements this count, so with
    #   `req_options: {invalidate: true}` it reports how many keys were
    #   tombstoned rather than removed. This is best-effort: a transient
    #   network error is retried automatically, and keys handled before the
    #   error are not recounted, so the result may under-report when a retry
    #   occurs. If a server stops during the call and is still unreachable
    #   after retrying, raises Dalli::NetworkError without failover (see
    #   KeyGrouping). Keys with no server available are not deleted; the
    #   others are, then Dalli::RingError is raised.
    ##
    def process(keys, req_options = nil)
      return 0 if keys.empty?

      deleted = @ring.lock do
        groups = setup_requests(keys, req_options)
        finish_requests(groups)
      end
      raise_for_unrouted!('deleted')
      deleted
    rescue Dalli::RetryableNetworkError => e
      Dalli.logger.debug { e.inspect }
      Dalli.logger.debug { 'retrying pipelined deletes because of network error' }
      retry
    end

    private

    def setup_requests(keys, req_options = nil)
      validated_keys = keys.map { |k| @key_manager.validate_key(k.to_s) }
      groups = groups_for_keys(validated_keys, 'delete')
      make_delete_requests(groups, req_options)
      groups
    end

    ##
    # Loop through the server-grouped sets of keys, writing
    # the corresponding quiet delete requests to the appropriate servers
    ##
    # NetworkError (which RetryableNetworkError subclasses) must propagate: the
    # top-level rescue in #process retries the whole pipelined delete on it. A
    # combined `rescue DalliError, NetworkError` would silently swallow
    # RetryableNetworkError too -- since NetworkError < DalliError -- dropping
    # this server's keys on a transient hiccup instead of retrying. Only a
    # non-network DalliError should be swallowed here; an exceeded deadline
    # ends the call.
    def make_delete_requests(groups, req_options = nil)
      groups.each do |server, keys_for_server|
        keys_for_server.select! do |key|
          server.request(:pipelined_delete, key, req_options)
          true
        rescue Dalli::NetworkError, Dalli::DeadlineExceededError
          raise
        rescue DalliError => e
          Dalli.logger.debug { e.inspect }
          Dalli.logger.debug { "unable to delete key #{key} for server #{server.name}" }
          false
        end
      end
    end

    ##
    # Sends noop to each server to flush responses and ensure all deletes complete.
    # Returns the total successful deletes across servers.
    ##
    def finish_requests(groups)
      groups.sum do |server, keys_for_server|
        server.request(:finish_pipelined_delete, keys_for_server.size)
      rescue Dalli::NetworkError, Dalli::DeadlineExceededError
        raise
      rescue DalliError => e
        Dalli.logger.debug { e.inspect }
        Dalli.logger.debug { "unable to complete pipelined delete on server #{server.name}" }
        0
      end
    end
  end
end
