# frozen_string_literal: true

##
# Namespace for all Dalli code.
##
module Dalli
  # generic error
  class DalliError < RuntimeError; end

  # socket/server communication error
  class NetworkError < DalliError; end

  # no server available/alive error
  class RingError < DalliError; end

  # application error in marshalling serialization
  class MarshalError < DalliError; end

  # application error in marshalling deserialization or decompression
  class UnmarshalError < DalliError; end

  # payload too big for memcached
  class ValueOverMaxSize < DalliError; end

  # operation is not permitted in a multi block
  class NotPermittedMultiOpError < DalliError; end

  # raised when Memcached response with a SERVER_ERROR
  class ServerError < DalliError; end

  # socket/server communication error that can be retried
  class RetryableNetworkError < NetworkError
    def initialize(message = nil, request_sent: false)
      super(message)
      @request_sent = request_sent
    end

    # True when some of the failed request was handed to the socket, so
    # memcached may have applied it even though its reply was lost. Only a
    # request that is safe to send twice is retried then.
    def request_sent?
      @request_sent
    end
  end

  # a multi-get reply named a key that wasn't requested, so the rest of that
  # server's replies can't be trusted
  class UnexpectedReplyKeyError < DalliError; end

  # a Client#with_deadline block ran out of time. It isn't a NetworkError: the
  # call isn't retried or failed over, and the server isn't counted as failing.
  class DeadlineExceededError < DalliError; end

  # Implements the NullObject pattern to store an application-defined value for 'Key not found' responses.
  class NilObject; end # rubocop:disable Lint/EmptyClass
  NOT_FOUND = NilObject.new

  QUIET = :dalli_multi

  def self.logger
    @logger ||= rails_logger || default_logger # rubocop:disable ThreadSafety/ClassInstanceVariable
  end

  def self.rails_logger
    (defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger) ||
      (defined?(RAILS_DEFAULT_LOGGER) && RAILS_DEFAULT_LOGGER.respond_to?(:debug) && RAILS_DEFAULT_LOGGER)
  end

  def self.default_logger
    require 'logger'
    l = Logger.new($stdout)
    l.level = Logger::INFO
    l
  end

  def self.logger=(logger)
    @logger = logger # rubocop:disable ThreadSafety/ClassInstanceVariable
  end
end

require_relative 'dalli/version'
require_relative 'dalli/instrumentation'

require_relative 'dalli/flags'
require_relative 'dalli/json_serializer'
require_relative 'dalli/compressor'
require_relative 'dalli/cache_result'
require_relative 'dalli/client'
require_relative 'dalli/deadline'
require_relative 'dalli/key_manager'
require_relative 'dalli/key_grouping'
require_relative 'dalli/pipelined_getter'
require_relative 'dalli/pipelined_setter'
require_relative 'dalli/pipelined_deleter'
require_relative 'dalli/pipelined_arithmetic'
require_relative 'dalli/ring'
require_relative 'dalli/protocol'
require_relative 'dalli/protocol/base'
require_relative 'dalli/protocol/connection_manager'
require_relative 'dalli/protocol/held_replies'
require_relative 'dalli/protocol/meta'
require_relative 'dalli/protocol/response_buffer'
require_relative 'dalli/protocol/server_config_parser'
require_relative 'dalli/protocol/ttl_sanitizer'
require_relative 'dalli/protocol/value_compressor'
require_relative 'dalli/protocol/value_marshaller'
require_relative 'dalli/protocol/string_marshaller'
require_relative 'dalli/protocol/value_serializer'
require_relative 'dalli/servers_arg_normalizer'
require_relative 'dalli/socket'
require_relative 'dalli/options'
