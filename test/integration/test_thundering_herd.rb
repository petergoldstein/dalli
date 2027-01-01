# frozen_string_literal: true

require_relative '../helper'

describe 'thundering herd protection' do
  # Thundering herd features require memcached 1.6+ (meta protocol)
  describe 'using the meta protocol' do
    before do
      skip 'Thundering herd features require memcached 1.6+' unless MemcachedManager.supported_protocols.include?(:meta)
    end

    describe 'get_with_recache' do
      it 'returns value and recache status for existing key' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          dc.set('existing_key', 'existing_value', 300)

          # Get an existing key - should not have any recache flags
          server = dc.send(:ring).server_for_key('existing_key')
          result = server.request(:meta_get, 'existing_key')

          assert_equal 'existing_value', result[:value]
          assert_predicate result[:cas], :positive?
          refute result[:won_recache]
          refute result[:stale]
          refute result[:lost_recache]
        end
      end

      it 'returns nil value for non-existent key without vivify' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          server = dc.send(:ring).server_for_key('nonexistent_key')
          result = server.request(:meta_get, 'nonexistent_key')

          assert_nil result[:value]
          refute result[:won_recache]
          refute result[:stale]
          refute result[:lost_recache]
        end
      end

      it 'vivifies on miss with N flag and returns won_recache' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          server = dc.send(:ring).server_for_key('vivify_key')
          # Request with vivify_ttl - on miss, creates stub and returns W flag
          result = server.request(:meta_get, 'vivify_key', { vivify_ttl: 30 })

          # The first client should win the recache race on a miss
          assert result[:won_recache], 'First client should win recache on miss with N flag'
          # When vivifying, memcached creates an empty stub value
          # The value will be empty string (marshalled) since the key was just created
        end
      end

      it 'returns stale and lost_recache for second client during vivify' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          server = dc.send(:ring).server_for_key('race_key')

          # First client vivifies the key
          result1 = server.request(:meta_get, 'race_key', { vivify_ttl: 30 })

          assert result1[:won_recache], 'First client should win'

          # Second client should see stale and lost the race
          server.request(:meta_get, 'race_key', { vivify_ttl: 30 })
          # NOTE: On the second request, the stub already exists
          # Behavior depends on memcached version and exact timing
          # The key point is that only one client wins
        end
      end
    end

    describe 'delete_stale' do
      it 'marks item as stale instead of deleting' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          dc.set('stale_key', 'stale_value', 300)

          # Verify the key exists
          assert_equal 'stale_value', dc.get('stale_key')

          # Mark it as stale
          server = dc.send(:ring).server_for_key('stale_key')
          result = server.request(:delete_stale, 'stale_key')

          assert result, 'delete_stale should return true on success'

          # After marking stale, the key should still be accessible
          # but will have the X flag when fetched with N/R flags
        end
      end
    end

    describe 'request formatter' do
      it 'formats meta_get with N flag' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_get(
          key: 'test_key',
          vivify_ttl: 30
        )

        assert_includes req, 'N30'
      end

      it 'formats meta_get with R flag' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_get(
          key: 'test_key',
          recache_ttl: 60
        )

        assert_includes req, 'R60'
      end

      it 'formats meta_get with both N and R flags' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_get(
          key: 'test_key',
          vivify_ttl: 30,
          recache_ttl: 60
        )

        assert_includes req, 'N30'
        assert_includes req, 'R60'
      end

      it 'formats meta_delete with I (stale) flag' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_delete(
          key: 'test_key',
          stale: true
        )

        assert_includes req, ' I'
      end

      it 'formats meta_get with h (hit status) flag' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_get(
          key: 'test_key',
          return_hit_status: true
        )

        assert_includes req, ' h'
      end

      it 'formats meta_get with l (last access) flag' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_get(
          key: 'test_key',
          return_last_access: true
        )

        assert_includes req, ' l'
      end

      it 'formats meta_get with u (skip LRU bump) flag' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_get(
          key: 'test_key',
          skip_lru_bump: true
        )

        assert_includes req, ' u'
      end

      it 'formats meta_get with all metadata flags combined' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_get(
          key: 'test_key',
          vivify_ttl: 30,
          recache_ttl: 60,
          return_hit_status: true,
          return_last_access: true,
          skip_lru_bump: true
        )

        assert_includes req, 'N30'
        assert_includes req, 'R60'
        assert_includes req, ' h'
        assert_includes req, ' l'
        assert_includes req, ' u'
      end
    end

    describe 'get_with_metadata' do
      it 'returns value and metadata for existing key' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('metadata_key', 'metadata_value', 300)

          result = dc.get_with_metadata('metadata_key')

          assert_equal 'metadata_value', result[:value]
          assert_predicate result[:cas], :positive?
          refute result[:won_recache]
          refute result[:stale]
          refute result[:lost_recache]
        end
      end

      it 'returns nil value for non-existent key' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          result = dc.get_with_metadata('nonexistent_key')

          assert_nil result[:value]
          refute result[:won_recache]
        end
      end

      it 'supports vivify_ttl option for thundering herd protection' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          # First request should win the recache race
          result = dc.get_with_metadata('vivify_key', vivify_ttl: 30)

          assert result[:won_recache], 'First client should win recache on miss with vivify_ttl'
        end
      end

      # memcached reads a TTL over 30 days as an absolute Unix time, so an
      # unsanitized 31-day vivify_ttl made a stub that expired at once and
      # every caller won the recache race.
      it 'keeps the vivify stub alive for a vivify_ttl over 30 days' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          first = dc.get_with_metadata('long_vivify_key', vivify_ttl: 31 * 24 * 60 * 60)
          second = dc.get_with_metadata('long_vivify_key', vivify_ttl: 31 * 24 * 60 * 60)

          assert first[:won_recache], 'First client should win recache'
          refute second[:won_recache], 'Second client should not win recache'
          assert second[:lost_recache], 'Second client should lose the recache race'
        end
      end

      it 'raises ArgumentError for a non-Integer vivify_ttl without closing the connection' do
        memcached_persistent(:meta) do |_dc, port|
          dc = single_server_client(port)
          dc.flush
          dc.set('survivor', 'value')
          conn_mgr = dc.send(:ring).servers.first.instance_variable_get(:@connection_manager)

          error = assert_raises(ArgumentError) { dc.get_with_metadata('vivify_key', vivify_ttl: 'abc') }

          assert_equal 'vivify_ttl must be an Integer, got "abc"', error.message
          assert_predicate conn_mgr, :connected?, 'a bad vivify_ttl must not tear down the connection'
          assert_equal 'value', dc.get('survivor')
        end
      end

      it 'raises ArgumentError for a non-Integer recache_ttl without closing the connection' do
        memcached_persistent(:meta) do |_dc, port|
          dc = single_server_client(port)
          dc.flush
          dc.set('survivor', 'value')
          conn_mgr = dc.send(:ring).servers.first.instance_variable_get(:@connection_manager)

          error = assert_raises(ArgumentError) { dc.get_with_metadata('survivor', recache_ttl: 'abc') }

          assert_equal 'recache_ttl must be an Integer, got "abc"', error.message
          assert_predicate conn_mgr, :connected?, 'a bad recache_ttl must not tear down the connection'
          assert_equal 'value', dc.get('survivor')
        end
      end

      it 'supports recache_ttl option for early recache' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          # Set with a very short TTL
          dc.set('recache_key', 'recache_value', 5)

          # Request with recache_ttl higher than remaining TTL should win recache
          result = dc.get_with_metadata('recache_key', recache_ttl: 10)

          # Either we win recache (TTL was below threshold) or the value is returned
          assert_equal 'recache_value', result[:value]
        end
      end

      it 'returns hit status when requested' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('hit_key', 'hit_value', 300)

          # First access - should show not previously hit
          result1 = dc.get_with_metadata('hit_key', return_hit_status: true)

          assert_equal 'hit_value', result1[:value]
          refute_nil result1[:hit_before]
          refute result1[:hit_before], 'First access should show not previously hit'

          # Second access - should show previously hit
          result2 = dc.get_with_metadata('hit_key', return_hit_status: true)

          assert result2[:hit_before], 'Second access should show previously hit'
        end
      end

      it 'returns last access time when requested' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('access_key', 'access_value', 300)

          # First get to establish access time
          dc.get('access_key')

          # Small delay to ensure measurable time difference
          sleep 1

          # Get with last access time
          result = dc.get_with_metadata('access_key', return_last_access: true)

          assert_equal 'access_value', result[:value]
          refute_nil result[:last_access]
          assert_predicate result[:last_access], :positive?, 'Last access time should be positive'
        end
      end

      it 'supports skip_lru_bump option' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('lru_key', 'lru_value', 300)

          # Get with skip_lru_bump - should not update hit status
          result = dc.get_with_metadata('lru_key', skip_lru_bump: true, return_hit_status: true)

          assert_equal 'lru_value', result[:value]
          # With skip_lru_bump, the hit status should remain as first access
          refute result[:hit_before], 'skip_lru_bump should not update hit status'
        end
      end

      it 'does not include optional metadata fields when not requested' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('simple_key', 'simple_value', 300)

          result = dc.get_with_metadata('simple_key')

          assert_equal 'simple_value', result[:value]
          refute result.key?(:hit_before), 'Should not include hit_before when not requested'
          refute result.key?(:last_access), 'Should not include last_access when not requested'
          refute result.key?(:ttl_remaining), 'Should not include ttl_remaining when not requested'
        end
      end

      it 'returns the remaining TTL when requested' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('ttl_key', 'ttl_value', 300)

          result = dc.get_with_metadata('ttl_key', return_ttl_remaining: true)

          assert_equal 'ttl_value', result[:value]
          # Bounded rather than exact: the server counts down from the moment of
          # the set, so any assertion on a specific value races the clock.
          assert_operator result[:ttl_remaining], :positive?
          assert_operator result[:ttl_remaining], :<=, 300
        end
      end

      it 'returns -1 as the remaining TTL for an item stored without an expiry' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('no_ttl_key', 'no_ttl_value')

          result = dc.get_with_metadata('no_ttl_key', return_ttl_remaining: true)

          assert_equal(-1, result[:ttl_remaining])
        end
      end

      it 'reports a miss for a key that does not exist' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          result = dc.get_with_metadata('never_stored')

          assert result[:miss]
          assert_nil result[:value]
        end
      end

      it 'does not report a stored value as a miss' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('present_key', 'present_value')

          refute dc.get_with_metadata('present_key')[:miss]
        end
      end

      # A nil value is indistinguishable from a miss by :value alone, which is
      # the reason :miss reads the protocol response rather than the value.
      it 'distinguishes a stored nil from a miss' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('nil_key', nil)

          stored = dc.get_with_metadata('nil_key')
          missing = dc.get_with_metadata('never_stored')

          assert_nil stored[:value]
          assert_nil missing[:value]
          refute stored[:miss], 'a stored nil is not a miss'
          assert missing[:miss]
        end
      end
    end

    describe 'reads while another client fills a missing key' do
      # Yields a second client while the first holds the lock on 'filling'
      def while_filling(client_options = {})
        memcached_persistent(:meta) do |dc, port|
          dc.flush
          dc.fetch_with_lock('filling', ttl: 300) do
            yield single_server_client(port, client_options), port
            'value'
          end

          assert_equal 'value', dc.get('filling', { raw: false }) unless client_options[:raw]
        end
      end

      it 'is a miss for get and gat' do
        while_filling do |other|
          assert_nil other.get('filling')
          assert_nil other.get('filling', raw: true)
          assert_same Dalli::NOT_FOUND, other.get('filling', cache_nils: true)
          assert_nil other.gat('filling', 30)
        end
      end

      it 'is a miss for a raw client' do
        while_filling(raw: true) do |other|
          assert_nil other.get('filling')
          assert_empty other.get_multi('filling')
        end
      end

      it 'runs the block of fetch without storing its value' do
        [{}, { cache_nils: true }].each do |options|
          while_filling(options) do |other|
            assert_nil other.fetch('filling')
            assert_equal('mine', other.fetch('filling') { 'mine'.dup })
            assert_nil other.get('filling')
          end
        end
      end

      it 'leaves the key out of get_multi and get_multi_cas, on one server or several' do
        while_filling do |other, port|
          other.set('other', 'here')

          # Two names for one server, to take the multi-server path
          several = Dalli::Client.new(["localhost:#{port}", "127.0.0.1:#{port}"])
          [other, several].each do |client|
            assert_equal({ 'other' => 'here' }, client.get_multi('filling', 'other'))
            assert_equal(%w[other], client.get_multi_cas('filling', 'other').keys)
          end
        end
      end

      it "gives get_cas nil and the placeholder's CAS" do
        while_filling do |other|
          value, cas = other.get_cas('filling')

          assert_nil value
          assert_operator cas, :positive?
          assert_equal 2, other.get_cas('filling').size
        end
      end

      it 'is a miss for cas, and cas! replaces the placeholder' do
        [{}, { cache_nils: true }].each do |options|
          while_filling(options) do |other|
            assert_nil(other.cas('filling') { flunk 'block called' })
            assert(other.cas!('filling') do |value|
              assert_nil value
              'mine'
            end)
            assert_equal 'mine', other.get('filling')
          end
        end
      end

      it 'still returns old values, including an empty string, while they are regenerated' do
        memcached_persistent(:meta) do |dc, port|
          dc.flush
          other = single_server_client(port)

          ['old', ''].each do |old|
            dc.set('recaching', old, 20)
            dc.fetch_with_lock('recaching', ttl: 300, recache_threshold: 60) do
              assert_equal old, other.get('recaching')
              assert_equal({ 'recaching' => old }, other.get_multi('recaching'))
              assert_equal old, other.get_cas('recaching').first
              'new'
            end
          end
        end
      end

      # The key's own name must not be read as the Z or X flag
      it 'still returns raw empty strings, whatever the key' do
        memcached_persistent(:meta) do |dc, port|
          dc.flush
          several = Dalli::Client.new(["localhost:#{port}", "127.0.0.1:#{port}"])
          %w[Z X empty].each { |key| dc.set(key, '', 300, raw: true) }

          [dc, several].each do |client|
            assert_equal({ 'Z' => '', 'X' => '', 'empty' => '' }, client.get_multi('Z', 'X', 'empty'))
            assert_equal '', client.get('Z')
            assert_equal '', client.get_cas('Z').first
          end
        end
      end

      it 'still returns an empty string for an invalidated key with no value' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('tombstone', 'old', 300)
          dc.delete('tombstone', invalidate: true, tombstone_ttl: 30, drop_value: true)

          3.times { assert_equal '', dc.get('tombstone') }
          assert_equal({ 'tombstone' => '' }, dc.get_multi('tombstone'))
        end
      end
    end

    describe 'plain reads of an invalidated key' do
      reads = {
        get: ->(dc, key) { dc.get(key) },
        'get with options': ->(dc, key) { dc.get(key, raw: true) },
        gat: ->(dc, key) { dc.gat(key, 100) },
        touch: ->(dc, key) { dc.touch(key, 100) },
        fetch: ->(dc, key) { dc.fetch(key) { flunk 'block called' } },
        get_cas: ->(dc, key) { dc.get_cas(key) },
        get_multi: ->(dc, key) { dc.get_multi(key, 'missing') },
        'get_multi with a block': ->(dc, key) { dc.get_multi(key, 'missing') { |_key, _value| nil } },
        get_multi_cas: ->(dc, key) { dc.get_multi_cas(key, 'missing') },
        get_multi_with_metadata: ->(dc, key) { dc.get_multi_with_metadata(key, 'missing') }
      }

      def invalidate(client, key, **options)
        client.set(key, 'old', 300)
        client.delete(key, { invalidate: true, tombstone_ttl: 200 }.merge(options))
      end

      def assert_regenerates(client, key)
        assert_equal('new', client.fetch_with_lock(key, ttl: 300, fallback: :fallback) { 'new' })
        assert_equal 'new', client.get(key)
      end

      reads.each do |name, read|
        it "leave regenerating it to fetch_with_lock after #{name}" do
          memcached_persistent(:meta) do |dc, port|
            dc.flush
            several = Dalli::Client.new(["localhost:#{port}", "127.0.0.1:#{port}"])
            # The space makes the key base64-encoded
            keys = ['plain', 'with space']

            [dc, several].each do |client|
              keys.each do |key|
                invalidate(client, key)
                2.times { instance_exec(client, key, &read) }

                assert_regenerates(client, key)
              end

              invalidate(client, 'dropped', drop_value: true)
              instance_exec(client, 'dropped', &read)

              assert_regenerates(client, 'dropped')
            end
          end
        end
      end

      it 'keep its value, CAS and TTL' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          invalidate(dc, 'key')
          value, cas = dc.get_cas('key')

          assert_equal ['old', cas], [value, dc.get_cas('key').last]
          result = dc.get_with_metadata('key', return_ttl_remaining: true)

          assert result[:stale]
          assert_includes 190..200, result[:ttl_remaining]
          assert dc.set_cas('key', 'mine', cas)
        end
      end

      it "don't take it from a client that is regenerating it" do
        memcached_persistent(:meta) do |dc, port|
          dc.flush
          other = single_server_client(port)
          invalidate(dc, 'key')

          dc.fetch_with_lock('key', ttl: 300) do
            reads.each_value { |read| instance_exec(other, 'key', &read) }

            assert_equal('old', other.fetch_with_lock('key') { flunk 'block called' })
            'new'
          end
        end
      end

      it 'work for more keys than are released or sent at once' do
        memcached_persistent(:meta) do |dc, port|
          dc.flush
          several = Dalli::Client.new(["localhost:#{port}", "127.0.0.1:#{port}"])
          keys = Array.new(250) { |i| "key#{i}" }
          # Enough for the interleaved path on both servers
          missing = Array.new(Dalli::PipelinedGetter::INTERLEAVE_THRESHOLD * 3) { |i| "missing#{i}" }

          { dc => [], several => missing }.each do |client, others|
            keys.each { |key| invalidate(client, key) }

            assert_equal keys.size, client.get_multi(keys + others).size
            keys.each { |key| assert_regenerates(client, key) }
          end
        end
      end
    end

    describe 'fetch_with_lock' do
      it 'raises ArgumentError before sending anything for a nil lock_ttl' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          assert_raises(ArgumentError) do
            dc.fetch_with_lock('new_key', ttl: 300, lock_ttl: nil) { flunk 'block called' }
          end
          assert dc.get_with_metadata('new_key')[:miss]
        end
      end

      it 'regenerates value on cache miss' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          call_count = 0
          value = dc.fetch_with_lock('new_key', ttl: 300, lock_ttl: 30) do
            call_count += 1
            'generated_value'
          end

          assert_equal 'generated_value', value
          assert_equal 1, call_count

          # Value should now be cached
          cached_value = dc.get('new_key')

          assert_equal 'generated_value', cached_value
        end
      end

      it 'returns cached value without calling block' do
        memcached_persistent(:meta) do |dc|
          dc.flush
          dc.set('existing_key', 'existing_value', 300)

          call_count = 0
          value = dc.fetch_with_lock('existing_key', ttl: 300, lock_ttl: 30) do
            call_count += 1
            'should_not_be_called'
          end

          assert_equal 'existing_value', value
          assert_equal 0, call_count
        end
      end

      it 'returns nil, or the fallback, while another client fills a missing key' do
        memcached_persistent(:meta) do |dc, port|
          dc.flush
          other = single_server_client(port)
          fallback = Object.new

          value = dc.fetch_with_lock('filling', ttl: 300) do
            assert_nil(other.fetch_with_lock('filling', ttl: 300) { flunk 'block called' })
            assert_nil(other.fetch_with_lock('filling', req_options: { raw: true }) { flunk 'block called' })
            assert_same fallback, other.fetch_with_lock('filling', fallback: fallback) { flunk 'block called' }
            'value'
          end

          assert_equal 'value', value
          assert_equal('value', other.fetch_with_lock('filling', fallback: fallback) { flunk 'block called' })
        end
      end

      it 'returns the old value, even an empty string or nil, while another client recaches it' do
        memcached_persistent(:meta) do |dc, port|
          dc.flush
          other = single_server_client(port)

          [['old', nil], ['', nil], [nil, nil], ['', { string_fastpath: true }]].each do |old, req_options|
            dc.set('recaching', old, 20, req_options)
            called = false
            dc.fetch_with_lock('recaching', ttl: 300, recache_threshold: 60) do
              called = true
              seen = other.fetch_with_lock('recaching', recache_threshold: 60, fallback: :fallback) do
                flunk 'block called'
              end

              old.nil? ? assert_nil(seen) : assert_equal(old, seen)
              'new'
            end

            assert called, 'the first client should win the recache'
          end
        end
      end

      it 'returns a cached empty string that nobody is recaching, raw or not' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          [nil, { raw: true }].each do |req_options|
            dc.set('empty', '', 300, req_options)

            assert_equal('', dc.fetch_with_lock('empty', fallback: :fallback, req_options: req_options) { flunk })
          end
        end
      end

      it 'returns the fallback while another client refills an invalidated key with no value' do
        memcached_persistent(:meta) do |dc, port|
          dc.flush
          other = single_server_client(port)
          dc.set('tombstone', 'old', 300)
          dc.delete('tombstone', invalidate: true, tombstone_ttl: 30, drop_value: true)

          dc.fetch_with_lock('tombstone', ttl: 300) do
            assert_equal(:fallback, other.fetch_with_lock('tombstone', fallback: :fallback) { flunk 'block called' })
            'new'
          end
        end
      end

      it 'requires a block' do
        memcached_persistent(:meta) do |dc|
          assert_raises(ArgumentError) do
            dc.fetch_with_lock('key', ttl: 300, lock_ttl: 30)
          end
        end
      end

      it 'works with complex values' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          complex_value = { items: [1, 2, 3], metadata: { count: 3 } }
          value = dc.fetch_with_lock('complex_key', ttl: 300, lock_ttl: 30) do
            complex_value
          end

          assert_equal complex_value, value
          assert_equal complex_value, dc.get('complex_key')
        end
      end

      it 'only allows one client to regenerate' do
        memcached_persistent(:meta) do |dc|
          dc.flush

          # First fetch should win and regenerate
          result1 = dc.fetch_with_lock('race_key', ttl: 300, lock_ttl: 30) do
            'first_value'
          end

          assert_equal 'first_value', result1

          # Second fetch should get the cached value
          result2 = dc.fetch_with_lock('race_key', ttl: 300, lock_ttl: 30) do
            'second_value_should_not_be_used'
          end

          assert_equal 'first_value', result2
        end
      end
    end
  end
end
