# frozen_string_literal: true

module Dalli
  ##
  # incr_multi and decr_multi across servers: one round trip to each server
  # that has keys in the call (see Protocol::Meta#arithmetic_multi_req).
  #
  # An increment can't be sent twice safely, so a key's server failing is
  # handled by when it failed. Before anything was sent to it, the key is
  # routed again, to another server with failover. After the request may have
  # been sent, the key's value is nil: it may or may not have been applied.
  # A key with no server available is nil too. The other keys are still sent.
  ##
  class PipelinedArithmetic
    def initialize(ring)
      @ring = ring
    end

    ##
    # amounts are { key => delta }, keys as sent and deltas validated.
    # Returns { key => value }, with every key in amounts. A key that got an
    # error reply is nil. An exceeded deadline is raised once every other key
    # is done.
    ##
    def process(incr, amounts, ttl, initial, req_options)
      results = {}
      @error = nil
      @ring.lock do
        pending = amounts.keys
        pending = send_round(incr, pending, amounts, ttl, initial, req_options, results) until pending.empty?
      end
      raise @error if @error

      results
    end

    private

    # Sends each server its keys and records their values. Returns the keys
    # whose server failed before anything was sent, to route again.
    def send_round(incr, keys, amounts, ttl, initial, req_options, results)
      groups = @ring.keys_grouped_by_server(keys)
      groups.delete(nil)&.each { |key| results[key] = nil }

      groups.each_with_object([]) do |(server, server_keys), not_sent|
        entries = server_keys.map { |key| [key, amounts[key]] }
        values, error = server.request(:arithmetic_multi_req, incr, entries, ttl, initial, req_options)
        results.merge!(values)
        # An error reply, such as for a value that isn't a number, only fails
        # its own key: the other keys were applied, so their values are returned
        Dalli.logger.warn { "#{server.name}: #{error.message}" } if error
      rescue Dalli::RetryableNetworkError => e
        # Raised only when nothing was sent: Base#request turns a failure
        # after sending into a NetworkError for this request
        Dalli.logger.debug { "#{server.name}: #{e.message}; routing its keys again" }
        not_sent.concat(server_keys)
      rescue Dalli::NotPermittedMultiOpError
        raise
      rescue Dalli::UnexpectedReplyKeyError, Dalli::NetworkError => e
        # The connection is closed; the server's keys may have been applied
        Dalli.logger.warn { "#{server.name}: #{e.message}" }
        server_keys.each { |key| results[key] = nil }
      rescue Dalli::DalliError => e
        # An exceeded deadline, or an error reply to decr_incr_with_add (a
        # base64 key with a default): raised once every other key is done
        server_keys.each { |key| results[key] = nil }
        @error ||= e
      end
    end
  end
end
