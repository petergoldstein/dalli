# frozen_string_literal: true

require_relative '../helper'

describe Dalli::Protocol::Meta::RequestFormatter do
  describe 'plain_meta_get' do
    it 'matches meta_get with default flags' do
      ['key', 'key with spaces', 'clé'].product([false, true]).each do |key, skip_flags|
        assert_equal Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, skip_flags: skip_flags),
                     Dalli::Protocol::Meta::RequestFormatter.plain_meta_get(key, skip_flags)
      end
    end
  end

  describe 'meta_get' do
    let(:key) { SecureRandom.hex(4) }
    let(:ttl) { rand(1000..1999) }

    it 'returns the default get (get value and bitflags, no cas) when passed only a key' do
      assert_equal "mg #{key} v f\r\n", Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key)
    end

    it 'sets the TTL flag when passed a ttl' do
      assert_equal "mg #{key} v f T#{ttl}\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, ttl: ttl)
    end

    it 'skips the value and bitflags when passed a pure touch argument' do
      assert_equal "mg #{key} T#{ttl}\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, value: false, ttl: ttl)
    end

    it 'sets the CAS retrieval flags when passed that value' do
      assert_equal "mg #{key} c\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, value: false, return_cas: true)
    end

    it 'sets the flags for returning the key and body size when passed quiet' do
      assert_equal "mg #{key} v f k q s\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, quiet: true)
    end

    describe 'skip_flags option (raw mode optimization)' do
      it 'includes bitflags by default' do
        assert_equal "mg #{key} v f\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key)
      end

      it 'omits bitflags when skip_flags is true' do
        assert_equal "mg #{key} v\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, skip_flags: true)
      end

      it 'omits bitflags in quiet mode when skip_flags is true' do
        assert_equal "mg #{key} v k q s\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, quiet: true, skip_flags: true)
      end
    end

    describe 'thundering herd protection flags' do
      it 'sets the N (vivify) flag when vivify_ttl is provided' do
        assert_equal "mg #{key} v f N30\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, vivify_ttl: 30)
      end

      it 'sets the R (recache) flag when recache_ttl is provided' do
        assert_equal "mg #{key} v f R60\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, recache_ttl: 60)
      end

      it 'sets both N and R flags together' do
        assert_equal "mg #{key} v f N30 R60\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, vivify_ttl: 30, recache_ttl: 60)
      end
    end

    describe 'metadata flags' do
      it 'sets the h flag when return_hit_status is true' do
        assert_equal "mg #{key} v f h\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, return_hit_status: true)
      end

      it 'sets the l flag when return_last_access is true' do
        assert_equal "mg #{key} v f l\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, return_last_access: true)
      end

      it 'sets the u flag when skip_lru_bump is true' do
        assert_equal "mg #{key} v f u\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, skip_lru_bump: true)
      end

      it 'sets the t flag when return_ttl_remaining is true' do
        assert_equal "mg #{key} v f t\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, return_ttl_remaining: true)
      end

      it 'combines all metadata flags' do
        assert_equal "mg #{key} v f h l t u\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_get(key: key, return_hit_status: true,
                                                                      return_last_access: true,
                                                                      return_ttl_remaining: true,
                                                                      skip_lru_bump: true)
      end
    end
  end

  describe 'multi_meta_get' do
    it 'includes flags by default' do
      expected = <<~TXT
        mg foo v f k q s\r
        mg YmFy4oKs b v f k q s\r
        mn\r
      TXT
      assert_equal expected, Dalli::Protocol::Meta::RequestFormatter.multi_meta_get(['foo', 'bar€'])
    end

    it 'does not include flags if specified' do
      expected = <<~TXT
        mg foo v k q s\r
        mg YmFy4oKs b v k q s\r
        mn\r
      TXT
      assert_equal expected, Dalli::Protocol::Meta::RequestFormatter.multi_meta_get(['foo', 'bar€'], skip_flags: true)
    end

    it 'leaves off the terminating noop when terminate is false' do
      expected = <<~TXT
        mg foo v f c k q s\r
        mg YmFy4oKs b v f c k q s\r
      TXT
      formatter = Dalli::Protocol::Meta::RequestFormatter

      assert_equal expected, formatter.multi_meta_get(['foo', 'bar€'], return_cas: true, terminate: false)
    end

    it 'requests the cas token on every line when return_cas is set' do
      expected = <<~TXT
        mg foo v f c k q s\r
        mg YmFy4oKs b v f c k q s\r
        mn\r
      TXT
      assert_equal expected, Dalli::Protocol::Meta::RequestFormatter.multi_meta_get(['foo', 'bar€'], return_cas: true)
    end

    it 'combines return_cas with skip_flags' do
      expected = <<~TXT
        mg foo v c k q s\r
        mn\r
      TXT
      assert_equal expected,
                   Dalli::Protocol::Meta::RequestFormatter.multi_meta_get(['foo'], skip_flags: true, return_cas: true)
    end

    it 'applies routing tokens once, before the quiet flags' do
      expected = <<~TXT
        mg foo v f Ppod1 Lzone2 k q s\r
        mg YmFy4oKs b v f Ppod1 Lzone2 k q s\r
        mn\r
      TXT
      assert_equal expected,
                   Dalli::Protocol::Meta::RequestFormatter.multi_meta_get(['foo', 'bar€'],
                                                                          p_token: 'pod1', l_token: 'zone2')
    end
  end

  describe 'plain_meta_set' do
    let(:formatter) { Dalli::Protocol::Meta::RequestFormatter }

    it 'matches meta_set for a plain set' do
      ['key', 'key with spaces', 'clé'].product([nil, 0, 5], [nil, 0, 300]).each do |key, bitflags, ttl|
        assert_equal formatter.meta_set(key: key, value: 'abc', bitflags: bitflags, ttl: ttl),
                     formatter.plain_meta_set(key, 3, bitflags, ttl)
      end
    end

    it 'rejects a non-integer ttl like meta_set does' do
      assert_raises(ArgumentError) { formatter.meta_set(key: 'k', value: 'v', ttl: '10 x') }
      assert_raises(ArgumentError) { formatter.plain_meta_set('k', 1, 0, '10 x') }
    end

    # memcached replies CLIENT_ERROR to an expiration time outside a signed
    # 32-bit value, which a quiet request never reports
    it 'rejects a ttl memcached cannot hold' do
      [-(2**31) - 1, 2**31, 2**40].each do |bad|
        assert_raises(ArgumentError, "ttl #{bad}") { formatter.meta_set(key: 'k', value: 'v', ttl: bad) }
        assert_raises(ArgumentError, "ttl #{bad}") { formatter.plain_meta_set('k', 1, 0, bad) }
        assert_raises(ArgumentError, "ttl #{bad}") { formatter.multi_meta_set({ 'k' => ['v', 0] }, ttl: bad) }
        assert_raises(ArgumentError, "ttl #{bad}") { formatter.meta_get(key: 'k', ttl: bad) }
        assert_raises(ArgumentError, "vivify_ttl #{bad}") { formatter.meta_get(key: 'k', vivify_ttl: bad) }
        assert_raises(ArgumentError, "ttl #{bad}") { formatter.meta_delete(key: 'k', stale: true, ttl: bad) }
        assert_raises(ArgumentError, "ttl #{bad}") do
          formatter.meta_arithmetic(key: 'k', delta: 1, initial: 0, ttl: bad)
        end
      end
    end

    it 'accepts the largest ttl memcached can hold' do
      assert_equal "ms k 1 c T#{(2**31) - 1} MS\r\n", formatter.plain_meta_set('k', 1, nil, (2**31) - 1)
    end
  end

  describe 'plain_meta_delete' do
    it 'matches meta_delete with no options' do
      ['key', 'key with spaces', 'clé'].each do |key|
        assert_equal Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key),
                     Dalli::Protocol::Meta::RequestFormatter.plain_meta_delete(key)
      end
    end
  end

  describe 'meta_set' do
    let(:key) { SecureRandom.hex(4) }
    let(:hexlen) { rand(500..999) }
    let(:val) { SecureRandom.hex(hexlen) }
    let(:bitflags) { (0..3).to_a.sample }
    let(:cas) { rand(500..999) }
    let(:ttl) { rand(500..999) }

    it 'returns the default (treat as a set, no CAS check) when just passed key, datalen, and bitflags' do
      assert_equal "ms #{key} #{val.bytesize} c F#{bitflags} MS\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags)
    end

    it 'supports the add mode' do
      assert_equal "ms #{key} #{val.bytesize} c F#{bitflags} ME\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags,
                                                                    mode: :add)
    end

    it 'supports the replace mode' do
      assert_equal "ms #{key} #{val.bytesize} c F#{bitflags} MR\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags,
                                                                    mode: :replace)
    end

    it 'passes a TTL if one is provided' do
      assert_equal "ms #{key} #{val.bytesize} c F#{bitflags} T#{ttl} MS\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, ttl: ttl, bitflags: bitflags)
    end

    it 'omits the CAS flag on append' do
      assert_equal "ms #{key} #{val.bytesize} MA\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, mode: :append)
    end

    it 'omits the CAS flag on prepend' do
      assert_equal "ms #{key} #{val.bytesize} MP\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, mode: :prepend)
    end

    it 'passes a CAS if one is provided' do
      assert_equal "ms #{key} #{val.bytesize} c F#{bitflags} C#{cas} MS\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags, cas: cas)
    end

    it 'excludes CAS if set to 0' do
      assert_equal "ms #{key} #{val.bytesize} c F#{bitflags} MS\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags, cas: 0)
    end

    # A CAS that was silently dropped turned a compare-and-swap into an
    # unconditional set
    it 'raises on a CAS that is not an unsigned 64-bit integer' do
      ["\nset importantkey 1 1000 8\ninjected", 'abc', '123x', '', 1.5, -1, 2**64].each do |bad|
        assert_raises(ArgumentError, "cas: #{bad.inspect}") do
          Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags, cas: bad)
        end
      end
    end

    it 'accepts a CAS given as a String of decimal digits or the largest 64-bit value' do
      assert_equal "ms #{key} #{val.bytesize} c F#{bitflags} C#{cas} MS\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags,
                                                                    cas: cas.to_s)
      assert_equal "ms #{key} #{val.bytesize} c C#{(2**64) - 1} MS\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, cas: (2**64) - 1)
    end

    it 'sets the quiet mode if configured, skipping the cas-return flag' do
      assert_equal "ms #{key} #{val.bytesize} F#{bitflags} MS q\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags,
                                                                    quiet: true)
    end

    it 'retains the cas-return flag when not in quiet mode' do
      assert_equal "ms #{key} #{val.bytesize} c F#{bitflags} MS\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags,
                                                                    quiet: false)
    end

    it 'sets the base64 mode if required' do
      key = 'péter'

      assert_equal "ms cMOpdGVy #{val.bytesize} c b F#{bitflags} MS\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: key, value: val, bitflags: bitflags)
    end
  end

  describe 'multi_meta_set' do
    it 'returns the default when just passed keys and values' do
      expected = <<~TXT
        ms foo 5 c F2433 MS q\r
        VALUE\r
        ms YmFy4oKs 5 c b F12 MS q\r
        OTHER\r
        mn\r
      TXT
      assert_equal expected, Dalli::Protocol::Meta::RequestFormatter.multi_meta_set({
                                                                                      'foo' => ['VALUE', 2433],
                                                                                      'bar€' => ['OTHER', 12]
                                                                                    })
    end

    it 'writes UTF-8, binary and UTF-16 values as their bytes' do
      utf16 = 'é'.encode('UTF-16LE')
      entries = { 'a' => ['é', 0], 'b' => ["\xff".b, 0], 'c' => [utf16, 0] }
      buffer = Dalli::Protocol::Meta::RequestFormatter.multi_meta_set(entries)

      assert_equal Encoding::BINARY, buffer.encoding
      expected = ["ms a 2 c F0 MS q\r\n", 'é', "\r\nms b 1 c F0 MS q\r\n", "\xff".b,
                  "\r\nms c 2 c F0 MS q\r\n", utf16, "\r\nmn\r\n"].map(&:b).join

      assert_equal expected, buffer
    end

    it 'stays binary with a non-ASCII routing token and binary values' do
      entries = { 'a' => ["\xff".b, 0], 'b' => ['é', 0] }
      buffer = Dalli::Protocol::Meta::RequestFormatter.multi_meta_set(entries, p_token: 'é')

      assert_equal Encoding::BINARY, buffer.encoding
      expected = ['ms a 1 c F0 MS q P', 'é', "\r\n", "\xff".b, "\r\nms b 2 c F0 MS q P", 'é', "\r\n", 'é',
                  "\r\nmn\r\n"].map(&:b).join

      assert_equal expected, buffer
    end

    it 'incorporates TTL when passed' do
      expected = <<~TXT
        ms foo 5 c F2433 T42 MS q\r
        VALUE\r
        ms YmFy4oKs 5 c b F12 T42 MS q\r
        OTHER\r
        mn\r
      TXT
      assert_equal expected, Dalli::Protocol::Meta::RequestFormatter.multi_meta_set({
                                                                                      'foo' => ['VALUE', 2433],
                                                                                      'bar€' => ['OTHER', 12]
                                                                                    }, ttl: 42)
    end

    it 'applies routing tokens once, to every entry' do
      expected = <<~TXT
        ms foo 5 c F2433 MS q Ppod1\r
        VALUE\r
        ms YmFy4oKs 5 c b F12 MS q Ppod1\r
        OTHER\r
        mn\r
      TXT
      assert_equal expected, Dalli::Protocol::Meta::RequestFormatter.multi_meta_set({
                                                                                      'foo' => ['VALUE', 2433],
                                                                                      'bar€' => ['OTHER', 12]
                                                                                    }, p_token: 'pod1')
    end
  end

  describe 'meta_delete' do
    let(:key) { SecureRandom.hex(4) }
    let(:cas) { rand(1000..1999) }

    it 'returns the default when just passed key' do
      assert_equal "md #{key}\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key)
    end

    it 'incorporates CAS when passed cas' do
      assert_equal "md #{key} C#{cas}\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, cas: cas)
    end

    it 'sets the q flag when passed quiet' do
      assert_equal "md #{key} q\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, quiet: true)
    end

    it 'excludes CAS when set to 0' do
      assert_equal "md #{key}\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, cas: 0)
    end

    describe 'tombstone flags' do
      it 'sets the I flag when marking stale' do
        assert_equal "md #{key} I\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, stale: true)
      end

      it 'sets the x flag when dropping the value' do
        assert_equal "md #{key} x\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, drop_value: true)
      end

      it 'emits the TTL after the I flag' do
        assert_equal "md #{key} I T30\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, stale: true, ttl: 30)
      end

      it 'combines the tombstone flags with CAS and quiet' do
        assert_equal "md #{key} C#{cas} I T30 x q\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, cas: cas, stale: true,
                                                                         ttl: 30, drop_value: true, quiet: true)
      end

      # memcached only honors T on a delete when it accompanies I, so emitting
      # one without the other would send a request it applies differently than
      # the caller intends.
      it 'raises when given a TTL without the stale flag' do
        error = assert_raises(ArgumentError) do
          Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, ttl: 30)
        end

        assert_equal 'ttl requires stale: true', error.message
      end

      it 'emits exactly one T token' do
        req = Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, stale: true, ttl: 30)

        assert_equal 1, req.scan(/ T\d+/).size
      end
    end

    it 'raises on a CAS that is not an unsigned 64-bit integer' do
      ["\nset importantkey 1 1000 8\ninjected", 'abc', '123x', 1.5, -1, 2**64].each do |bad|
        assert_raises(ArgumentError, "cas: #{bad.inspect}") { Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, cas: bad) }
      end
    end

    it 'sets the base64 mode if needed' do
      key = 'péter'

      assert_equal "md cMOpdGVy b\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key)
    end

    describe 'stale flag (thundering herd protection)' do
      it 'sets the I flag when stale is true' do
        assert_equal "md #{key} I\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, stale: true)
      end

      it 'combines I flag with other options' do
        assert_equal "md #{key} I q\r\n",
                     Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, stale: true, quiet: true)
      end
    end

    it 'appends routing tokens after quiet' do
      assert_equal "md #{key} q Ppod1 Lzone2\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: key, quiet: true,
                                                                       p_token: 'pod1', l_token: 'zone2')
    end
  end

  describe 'multi_meta_arithmetic' do
    let(:formatter) { Dalli::Protocol::Meta::RequestFormatter }

    it 'asks for each value, numbers the requests and ends with a noop' do
      expected = <<~TXT
        ma foo v O0 D1 MI\r
        ma YmFy4oKs b v O1 D5 MI\r
        mn\r
      TXT
      assert_equal expected, formatter.multi_meta_arithmetic([['foo', 1], ['bar€', 5]], incr: true)
    end

    it 'adds each initial value with the TTL, and decrements' do
      expected = <<~TXT
        ma a v O0 D2 J10 N300 MD\r
        ma b v O1 D3 MD\r
        ma c v O2 D4 J0 N300 MD\r
        mn\r
      TXT
      assert_equal expected,
                   formatter.multi_meta_arithmetic([['a', 2, 10], ['b', 3, nil], ['c', 4, 0]], incr: false, ttl: 300)
    end

    it 'sends N0 for an initial value without a TTL' do
      assert_equal "ma a v O0 D1 J0 N0 MI\r\nmn\r\n", formatter.multi_meta_arithmetic([['a', 1, 0]], incr: true)
    end

    it 'adds routing tokens to every key' do
      req = formatter.multi_meta_arithmetic([['a', 1], ['b', 1]], incr: true, p_token: 'pool')

      assert_equal 2, req.scan(' Ppool').size
    end

    it 'rejects a delta or initial value out of range' do
      assert_raises(ArgumentError) { formatter.multi_meta_arithmetic([['a', -1]], incr: true) }
      assert_raises(ArgumentError) { formatter.multi_meta_arithmetic([['a', 1, -1]], incr: true) }
    end
  end

  describe 'multi_meta_delete' do
    it 'returns the default' do
      expected = <<~TXT
        md foo q\r
        md YmFy4oKs b q\r
        mn\r
      TXT
      assert_equal expected, Dalli::Protocol::Meta::RequestFormatter.multi_meta_delete(['foo', 'bar€'])
    end

    describe 'tombstone flags' do
      it 'applies the flags to every key in the batch' do
        expected = <<~TXT
          md a I T30 x q\r
          md b I T30 x q\r
          mn\r
        TXT
        assert_equal expected,
                     Dalli::Protocol::Meta::RequestFormatter.multi_meta_delete(%w[a b], stale: true, ttl: 30,
                                                                                        drop_value: true)
      end

      it 'emits exactly one T token per key' do
        req = Dalli::Protocol::Meta::RequestFormatter.multi_meta_delete(%w[a b], stale: true, ttl: 30)

        assert_equal 2, req.scan(/ T\d+/).size
      end

      it 'raises when given a TTL without the stale flag' do
        error = assert_raises(ArgumentError) do
          Dalli::Protocol::Meta::RequestFormatter.multi_meta_delete(%w[a], ttl: 30)
        end

        assert_equal 'tombstone_ttl requires invalidate: true', error.message
      end
    end

    it 'applies routing tokens once, to every key in the batch' do
      expected = <<~TXT
        md a q Ppod1\r
        md b q Ppod1\r
        mn\r
      TXT
      assert_equal expected, Dalli::Protocol::Meta::RequestFormatter.multi_meta_delete(%w[a b], p_token: 'pod1')
    end
  end

  describe 'meta_arithmetic' do
    let(:key) { SecureRandom.hex(4) }
    let(:delta) { rand(500..999) }
    let(:initial) { rand(500..999) }
    let(:cas) { rand(500..999) }
    let(:ttl) { rand(500..999) }

    it 'returns the expected string with the default N flag when passed non-nil key, delta, and initial' do
      assert_equal "ma #{key} v D#{delta} J#{initial} N0 MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: initial)
    end

    it 'excludes the J and N flags when initial is nil and ttl is not set' do
      assert_equal "ma #{key} v D#{delta} MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: nil)
    end

    it 'omits the D flag is delta is nil' do
      assert_equal "ma #{key} v J#{initial} N0 MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: nil, initial: initial)
    end

    it 'uses ttl for the N flag when ttl passed explicitly along with an initial value' do
      assert_equal "ma #{key} v D#{delta} J#{initial} N#{ttl} MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: initial,
                                                                           ttl: ttl)
    end

    it 'incorporates CAS when passed cas' do
      assert_equal "ma #{key} v D#{delta} J#{initial} N0 C#{cas} MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: initial,
                                                                           cas: cas)
    end

    it 'excludes CAS when CAS is set to 0' do
      assert_equal "ma #{key} v D#{delta} J#{initial} N0 MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: initial,
                                                                           cas: 0)
    end

    it 'raises on a CAS that is not an unsigned 64-bit integer' do
      ['abc', '123x', 1.5, -1, 2**64].each do |bad|
        assert_raises(ArgumentError, "cas: #{bad.inspect}") do
          Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: initial, cas: bad)
        end
      end
    end

    it 'includes the N flag when ttl passed explicitly with a nil initial value' do
      assert_equal "ma #{key} v D#{delta} N#{ttl} MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: nil,
                                                                           ttl: ttl)
    end

    # A Float delta was truncated, so incr by 0.9 sent D0 and did nothing
    it 'raises on a delta or initial value that is not an unsigned 64-bit integer' do
      [0.9, 1.5, 'abc', '5x', -1, 2**64].each do |bad|
        assert_raises(ArgumentError, "delta #{bad.inspect}") do
          Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: bad, initial: nil)
        end
        assert_raises(ArgumentError, "initial #{bad.inspect}") do
          Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: 1, initial: bad)
        end
      end
    end

    it 'accepts a delta or initial value given as a String of decimal digits, up to 2**64 - 1' do
      assert_equal "ma #{key} v D5 J#{(2**64) - 1} N0 MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: '5',
                                                                           initial: ((2**64) - 1).to_s)
    end

    it 'swaps from MI to MD when the incr value is explicitly false' do
      assert_equal "ma #{key} v D#{delta} J#{initial} N0 MD\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: initial,
                                                                           incr: false)
    end

    it 'includes the quiet flag when specified' do
      assert_equal "ma #{key} v D#{delta} J#{initial} N0 q MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: initial,
                                                                           quiet: true)
    end

    it 'sets the base64 mode if needed' do
      key = 'péter'

      assert_equal "ma cMOpdGVy b v D#{delta} J#{initial} N0 MI\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: key, delta: delta, initial: initial)
    end
  end

  describe 'meta_noop' do
    it 'returns the expected string' do
      assert_equal "mn\r\n", Dalli::Protocol::Meta::RequestFormatter.meta_noop
    end
  end

  describe 'version' do
    it 'returns the expected string' do
      assert_equal "version\r\n", Dalli::Protocol::Meta::RequestFormatter.version
    end
  end

  describe 'stats' do
    it 'returns the expected string with no arguments' do
      assert_equal "stats\r\n", Dalli::Protocol::Meta::RequestFormatter.stats
    end

    it 'returns the expected string with nil argument' do
      assert_equal "stats\r\n", Dalli::Protocol::Meta::RequestFormatter.stats(nil)
    end

    it 'returns the expected string with empty string argument' do
      assert_equal "stats\r\n", Dalli::Protocol::Meta::RequestFormatter.stats('')
    end

    it 'accepts items argument' do
      assert_equal "stats items\r\n", Dalli::Protocol::Meta::RequestFormatter.stats('items')
    end

    it 'accepts slabs argument' do
      assert_equal "stats slabs\r\n", Dalli::Protocol::Meta::RequestFormatter.stats('slabs')
    end

    it 'accepts settings argument' do
      assert_equal "stats settings\r\n", Dalli::Protocol::Meta::RequestFormatter.stats('settings')
    end

    it 'accepts reset argument' do
      assert_equal "stats reset\r\n", Dalli::Protocol::Meta::RequestFormatter.stats('reset')
    end

    it 'raises ArgumentError for invalid arguments' do
      assert_raises(ArgumentError) do
        Dalli::Protocol::Meta::RequestFormatter.stats('invalid')
      end
    end

    it 'raises ArgumentError for injection attempts' do
      assert_raises(ArgumentError) do
        Dalli::Protocol::Meta::RequestFormatter.stats("\nset key 0 0 5\nvalue")
      end
    end
  end

  describe 'flush' do
    it 'returns the expected string with no arguments' do
      assert_equal "flush_all\r\n", Dalli::Protocol::Meta::RequestFormatter.flush
    end

    it 'adds noreply when quiet is true' do
      assert_equal "flush_all noreply\r\n", Dalli::Protocol::Meta::RequestFormatter.flush(quiet: true)
    end

    it 'returns the expected string with a delay argument' do
      delay = rand(1000..1999)

      assert_equal "flush_all #{delay}\r\n", Dalli::Protocol::Meta::RequestFormatter.flush(delay: delay)
    end

    # A delay that was replaced with 0 flushed immediately
    it 'raises on a delay that is not a non-negative integer' do
      ["\nset importantkey 1 1000 8\ninjected", 'abc', '10x', 1.5, -1].each do |bad|
        assert_raises(ArgumentError, "delay: #{bad.inspect}") { Dalli::Protocol::Meta::RequestFormatter.flush(delay: bad) }
      end
    end

    it 'accepts a delay given as a String of decimal digits' do
      assert_equal "flush_all 30\r\n", Dalli::Protocol::Meta::RequestFormatter.flush(delay: '30')
    end

    it 'adds noreply with a delay and quiet argument' do
      delay = rand(1000..1999)

      assert_equal "flush_all #{delay} noreply\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.flush(delay: delay, quiet: true)
    end
  end

  describe '.encoded_key' do
    def assert_raw(key)
      assert_equal key, Dalli::Protocol::Meta::RequestFormatter.encoded_key(key)
    end

    def assert_encoded(key)
      encoded_key = Dalli::Protocol::Meta::RequestFormatter.encoded_key(key)

      assert encoded_key.delete_suffix!(' b')
      assert_equal key.b, encoded_key.unpack1('m0')
    end

    it 'returns original key for simple ASCII keys' do
      assert_raw 'simple_key_123'
    end

    it 'returns original key for ASCII keys with special characters' do
      assert_raw 'key:with:colons-and_underscores.and.dots'
    end

    it 'returns base64 encoded key for keys with spaces' do
      assert_encoded 'key with spaces'
    end

    it 'returns base64 encoded key for keys with tabs' do
      assert_encoded "key\twith\ttabs"
    end

    it 'returns base64 encoded key for keys with newlines' do
      assert_encoded "key\nwith\nnewlines"
    end

    it 'returns base64 encoded key for non-ASCII keys (Unicode)' do
      assert_encoded 'clé_française'
    end

    it 'returns base64 encoded key for emoji keys' do
      assert_encoded 'user:🎉:profile'
    end

    # \s does not match NUL or most other control bytes, so an ASCII-only key
    # containing one but no whitespace previously reached the wire unencoded.
    it 'returns base64 encoded key for keys with an embedded NUL byte' do
      assert_encoded "foo\x00bar"
    end

    it 'returns base64 encoded key for keys with a non-NUL control byte (e.g. ESC)' do
      assert_encoded "foo\x1Bbar"
    end

    it 'returns base64 encoded key for keys containing DEL (0x7F)' do
      assert_encoded "foo\x7Fbar"
    end

    it 'handles empty keys' do
      assert_raw ''
    end
  end

  describe 'routing tokens' do
    it 'appends P and L tokens to meta_get' do
      assert_equal "mg foo v f Ppod1 Lzone2\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', p_token: 'pod1', l_token: 'zone2')
    end

    it 'appends routing tokens to quiet meta_get before the quiet flags' do
      assert_equal "mg foo v f Px k q s\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', quiet: true, p_token: 'x')
    end

    it 'appends routing tokens to meta_set' do
      assert_equal "ms foo 1 MS q Ppod1\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_set(key: 'foo', value: 'v', quiet: true,
                                                                    p_token: 'pod1')
    end

    it 'appends routing tokens to meta_arithmetic' do
      assert_equal "ma c v D1 MI Lz\r\n",
                   Dalli::Protocol::Meta::RequestFormatter.meta_arithmetic(key: 'c', delta: 1, initial: nil,
                                                                           l_token: 'z')
    end

    it 'treats nil and empty tokens as no-ops' do
      plain = Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo')

      assert_equal plain, Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', p_token: nil)
      assert_equal plain, Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', p_token: '', l_token: '')
    end

    # An empty non-String (e.g. [] or {}) must still hit the "must be a
    # String" check -- only an empty String is a no-op. Checking
    # respond_to?(:empty?) instead would let these slip through silently
    # before the type check ever ran.
    it 'does not treat an empty non-String as a no-op' do
      assert_raises(ArgumentError) do
        Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', p_token: [])
      end
      assert_raises(ArgumentError) do
        Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', l_token: {})
      end
    end

    it 'rejects CRLF and null bytes to prevent wire injection' do
      %W[evil\r\nflush_all evil\rx evil\nx evil\0x].each do |token|
        assert_raises(ArgumentError) do
          Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', p_token: token)
        end
      end
    end

    it 'rejects whitespace and control characters, which would add meta flags' do
      ['pod1 T1', 'pod1 q', ' x', 'x ', "tab\there", "x\x7F", "x\x01"].each do |token|
        assert_raises(ArgumentError) do
          Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', p_token: token)
        end
        assert_raises(ArgumentError) do
          Dalli::Protocol::Meta::RequestFormatter.meta_delete(key: 'foo', l_token: token)
        end
      end
    end

    it 'rejects non-String tokens' do
      assert_raises(ArgumentError) do
        Dalli::Protocol::Meta::RequestFormatter.meta_get(key: 'foo', l_token: 42)
      end
    end
  end

  # GHSA-6wmv-xq9m-fmp7: numeric flag values are interpolated into the
  # command line, so each must be converted to an Integer rather than written
  # as given, or a String carrying CRLF injects further memcached commands.
  describe 'numeric flag validation' do
    let(:formatter) { Dalli::Protocol::Meta::RequestFormatter }
    let(:payload) { "1\r\nflush_all\r\n" }

    {
      'meta_arithmetic initial' => ->(f, v) { f.meta_arithmetic(key: 'ctr', delta: 1, initial: v) },
      'meta_arithmetic delta' => ->(f, v) { f.meta_arithmetic(key: 'ctr', delta: v, initial: nil) },
      'meta_arithmetic ttl' => ->(f, v) { f.meta_arithmetic(key: 'ctr', delta: 1, initial: 0, ttl: v) },
      'meta_get ttl' => ->(f, v) { f.meta_get(key: 'k', ttl: v) },
      'meta_get vivify_ttl' => ->(f, v) { f.meta_get(key: 'k', vivify_ttl: v) },
      'meta_get recache_ttl' => ->(f, v) { f.meta_get(key: 'k', recache_ttl: v) },
      'meta_set ttl' => ->(f, v) { f.meta_set(key: 'k', value: 'v', ttl: v) },
      'multi_meta_set ttl' => ->(f, v) { f.multi_meta_set({ 'k' => ['v', 0] }, ttl: v) },
      'meta_delete ttl' => ->(f, v) { f.meta_delete(key: 'k', stale: true, ttl: v) },
      'multi_meta_delete ttl' => ->(f, v) { f.multi_meta_delete(['k'], stale: true, ttl: v) }
    }.each do |name, build|
      it "rejects a CRLF-bearing #{name}" do
        error = assert_raises(ArgumentError) { build.call(formatter, payload) }
        assert_match(/must be an Integer/, error.message)
      end

      it "rejects a non-numeric #{name}" do
        assert_raises(ArgumentError) { build.call(formatter, 'abc') }
        assert_raises(ArgumentError) { build.call(formatter, Object.new) }
      end

      it "accepts a decimal String #{name} and writes it as an Integer" do
        assert_equal build.call(formatter, 10), build.call(formatter, '010')
      end
    end
  end
end
