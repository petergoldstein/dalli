# frozen_string_literal: true

require_relative '../helper'

describe 'incr_multi and decr_multi' do
  def counters(client, keys)
    keys.to_h { |k| [k, client.get(k, raw: true)] }
  end

  describe 'on one server' do
    it 'updates each counter and returns the new values under the keys as given' do
      memcached_persistent do |_, port|
        dc = single_server_client(port, namespace: 'ns')
        dc.flush
        dc.set('a', '5', 0, raw: true)
        dc.set(:b, '1', 0, raw: true)

        assert_equal({ 'a' => 7, b: 4 }, dc.incr_multi({ 'a' => 2, b: 3 }))
        assert_equal({ 'a' => 6, b: 0 }, dc.decr_multi({ 'a' => 1, b: 10 }))
        assert_equal({ 'a' => '6', b: '0' }, counters(dc, ['a', :b]))
      end
    end

    it 'returns nil for a missing counter without a default, and creates it with one' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush

        assert_equal({ 'missing' => nil }, dc.incr_multi({ 'missing' => 1 }))
        assert_nil dc.get('missing', raw: true)

        assert_equal({ 'missing' => 10 }, dc.incr_multi({ 'missing' => 1 }, 300, 10))
        assert_equal({ 'missing' => 11 }, dc.incr_multi({ 'missing' => 1 }, 300, 10))
        assert_equal '11', dc.get('missing', raw: true)
      end
    end

    it 'applies the ttl only to a counter created from the default' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('old', '1', 0, raw: true)

        dc.incr_multi({ 'old' => 1, 'new' => 1 }, 300, 0)

        assert_equal(-1, dc.get_with_metadata('old', return_ttl_remaining: true)[:ttl_remaining])
        assert_operator dc.get_with_metadata('new', return_ttl_remaining: true)[:ttl_remaining], :>, 290
      end
    end

    it 'handles keys that are sent in base64, with and without a default' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('with space', '1', 0, raw: true)

        assert_equal({ 'with space' => 2, 'é' => nil }, dc.incr_multi({ 'with space' => 1, 'é' => 1 }))
        assert_equal({ 'with space' => 3, 'é' => 5 }, dc.incr_multi({ 'with space' => 1, 'é' => 1 }, 0, 5))
        assert_equal '5', dc.get('é', raw: true)
      end
    end

    it 'takes a default for each key, so the amounts count missing counters from zero' do
      memcached_persistent do |_, port|
        dc = single_server_client(port, namespace: 'ns')
        dc.flush
        dc.set('exist', '1', 0, raw: true)
        amounts = { 'exist' => 1, missing: 3, 'with space' => 5 }

        assert_equal({ 'exist' => 2, missing: 3, 'with space' => 5 }, dc.incr_multi(amounts, 300, amounts))
        assert_equal({ 'exist' => 3, missing: 6, 'with space' => 10 }, dc.incr_multi(amounts, 300, amounts))
        assert_equal({ 'a' => 7, 'b' => nil }, dc.incr_multi({ 'a' => 1, 'b' => 1 }, 0, { 'a' => 7 }))
      end
    end

    it 'raises ArgumentError before sending anything for a bad per-key default' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('a', '1', 0, raw: true)

        [{ 'a' => -1 }, { a: 1 }].each do |defaults|
          assert_raises(ArgumentError) { dc.incr_multi({ 'a' => 1 }, 0, defaults) }
        end
        assert_equal '1', dc.get('a', raw: true)
      end
    end

    it 'keeps the other values when a base64 key with a default gets an error reply' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('n', '1', 0, raw: true)
        dc.set('bad key', 'abc', 0, raw: true)

        results = with_nil_logger { dc.incr_multi({ 'n' => 1, 'bad key' => 1, 'new key' => 1 }, 0, 5) }

        assert_equal({ 'n' => 2, 'bad key' => nil, 'new key' => 5 }, results)
        assert_equal 'abc', dc.get('bad key', raw: true)
      end
    end

    it 'keeps the other values when adding a base64 key gets an error reply' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        server = dc.send(:ring).servers.first
        processor = server.send(:response_processor)
        original = processor.method(:meta_set_with_cas)
        failing = lambda do
          original.call
          raise Dalli::ServerError, 'SERVER_ERROR out of memory storing object'
        end

        results = processor.stub(:meta_set_with_cas, failing) do
          with_nil_logger { dc.incr_multi({ 'n' => 1, 'new key' => 1 }, 0, 5) }
        end

        assert_equal({ 'n' => 5, 'new key' => nil }, results)
        assert_equal({ 'n' => 6 }, dc.incr_multi({ 'n' => 1 }))
      end
    end

    it 'increments a base64 key that another client creates first' do
      memcached_persistent do |direct, port|
        dc = single_server_client(port)
        dc.flush
        server = dc.send(:ring).servers.first
        original = server.method(:add_counter)
        racing = lambda do |key, *args|
          direct.add(key, '10', 0, raw: true)
          original.call(key, *args)
        end

        server.stub(:add_counter, racing) do
          assert_equal({ 'new key' => 11, 'n' => 5 }, dc.incr_multi({ 'new key' => 1, 'n' => 1 }, 0, 5))
        end
      end
    end

    # memcached 1.6.45 and earlier name an item that auto-create made for a
    # base64 key by its raw bytes, which here would add lines to the replies
    it 'reads the replies for an auto-created key whose raw bytes contain CRLF' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        key = "k\r\nVA 1 O1\r\n9"
        TCPSocket.open('127.0.0.1', port) do |sock|
          sock.write("ma #{[key].pack('m0')} b v J1 N0\r\n")
          sock.gets
          sock.gets
        end

        assert_equal({ key => 2, 'missing' => nil }, dc.incr_multi({ key => 1, 'missing' => 1 }))
      end
    end

    it 'returns an empty Hash for no keys' do
      memcached_persistent do |_, port|
        assert_empty single_server_client(port).incr_multi({})
      end
    end

    it 'returns nil for a value that is not a number, and the new values of the other counters' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('text', 'abc', 0, raw: true)
        dc.set('n1', '1', 0, raw: true)
        dc.set('n2', '1', 0, raw: true)

        assert_equal({ 'n1' => 2, 'text' => nil, 'n2' => 2 }, dc.incr_multi({ 'n1' => 1, 'text' => 1, 'n2' => 1 }))
        assert_equal({ 'n1' => '2', 'text' => 'abc', 'n2' => '2' }, counters(dc, %w[n1 text n2]))
        assert_equal({ 'n1' => 3 }, dc.incr_multi({ 'n1' => 1 }))
      end
    end

    it 'raises ArgumentError before sending anything for two keys that are the same key' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('a', '1', 0, raw: true)

        assert_raises(ArgumentError) { dc.incr_multi({ 'a' => 1, :a => 1 }) }
        assert_equal '1', dc.get('a', raw: true)
      end
    end

    it 'raises ArgumentError before sending anything for an amount or default out of range' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('a', '1', 0, raw: true)

        [{ 'a' => 1, 'b' => -1 }, { 'a' => 1, 'b' => nil }, { 'a' => 1, 'b' => 2**64 }].each do |amounts|
          assert_raises(ArgumentError) { dc.incr_multi(amounts) }
        end
        assert_raises(ArgumentError) { dc.incr_multi({ 'a' => 1 }, 0, -1) }
        assert_equal '1', dc.get('a', raw: true)
      end
    end

    it 'raises inside a quiet block, where the new values could not be read' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('a', '1', 0, raw: true)

        dc.quiet do
          assert_raises(Dalli::NotPermittedMultiOpError) { dc.incr_multi({ 'a' => 1 }) }
        end
        assert_equal '1', dc.get('a', raw: true)
      end
    end

    it 'routes the keys again when the server fails before anything is sent' do
      memcached_persistent do |_, port|
        dc = single_server_client(port)
        dc.flush
        dc.set('a', '1', 0, raw: true)
        server = dc.send(:ring).servers.first
        original = server.method(:request)
        failed = false
        flaky = lambda do |opkey, *args|
          if opkey == :arithmetic_multi_req && !failed
            failed = true
            raise Dalli::RetryableNetworkError, 'connect failed'
          end
          original.call(opkey, *args)
        end

        server.stub(:request, flaky) do
          assert_equal({ 'a' => 2 }, dc.incr_multi({ 'a' => 1 }))
        end
        assert_equal '2', dc.get('a', raw: true)
      end
    end
  end

  describe 'across servers' do
    def with_servers(**options)
      ports = [30_941, 30_942]
      ports.each { |port| MemcachedManager.start(port, '') }
      client = Dalli::Client.new(ports.map { |port| "localhost:#{port}" },
                                 { socket_timeout: 0.2, socket_failure_delay: 0.01 }.merge(options))
      client.flush
      yield client, ports
    ensure
      client&.close
      ports&.each { |port| MemcachedManager.stop(port) }
    end

    def keys = @keys ||= Array.new(40) { |i| "counter-#{i}" }

    it 'updates every counter on every server' do
      with_servers do |dc|
        assert_equal 2, dc.send(:ring).keys_grouped_by_server(keys).size

        amounts = keys.each_with_index.to_h

        assert_equal(amounts.transform_values { 0 }, dc.incr_multi(amounts, 0, 0))
        assert_equal amounts, dc.incr_multi(amounts)
        assert_equal(amounts.transform_values { |i| i * 2 }, dc.incr_multi(amounts))
      end
    end

    it 'returns nil for the keys of a server that is down, and updates the rest' do
      with_servers(failover: false) do |dc, ports|
        dc.incr_multi(keys.to_h { |k| [k, 1] }, 0, 0)
        down = dc.send(:ring).servers.find { |s| s.port == ports.last }
        down_keys = dc.send(:ring).keys_grouped_by_server(keys)[down]
        MemcachedManager.stop(ports.last)
        dc.close

        results = with_nil_logger { dc.incr_multi(keys.to_h { |k| [k, 1] }) }

        keys.each do |key|
          if down_keys.include?(key)
            assert_nil results[key], key
          else
            assert_equal 1, results[key], key
          end
        end
      end
    end

    it 'sends the keys of a server that is down to another one with failover' do
      with_servers(failover: true) do |dc, ports|
        MemcachedManager.stop(ports.last)
        dc.close

        results = with_nil_logger { dc.incr_multi(keys.to_h { |k| [k, 1] }, 0, 7) }

        assert_equal(keys.to_h { |k| [k, 7] }, results)
      end
    end
  end
end
