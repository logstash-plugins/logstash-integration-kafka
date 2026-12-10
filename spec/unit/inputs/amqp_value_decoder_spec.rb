# encoding: utf-8
require "logstash/devutils/rspec/spec_helper"
require "logstash/plugin_mixins/kafka/amqp_value_decoder"

describe LogStash::PluginMixins::Kafka::AmqpValueDecoder do
  # Byte sequences produced by the Apache Qpid Proton-J AMQP encoder
  def decode(hex, *timespan_format)
    described_class.decode([hex].pack('H*'), *timespan_format)
  end

  {
    'null'       => ['40', nil],
    'true'       => ['41', true],
    'false'      => ['42', false],
    'boolean'    => ['5601', true],
    'boolean false' => ['5600', false],
    'uint0'      => ['43', 0],
    'ulong0'     => ['44', 0],
    'ubyte'      => ['50c8', 200],
    'byte'       => ['51fb', -5],
    'smalluint'  => ['52c8', 200],
    'smallulong' => ['53c8', 200],
    'smallint'   => ['5402', 2],
    'negative smallint' => ['54fb', -5],
    'ushort'     => ['60ffff', 65535],
    'uint'       => ['70ffffffff', 4294967295],
    'int'        => ['7100011170', 70000],
    'smalllong'  => ['552a', 42],
    'long'       => ['81000000012a05f200', 5000000000],
    'short'      => ['61fffe', -2],
    'ulong'      => ['80ffffffffffffffff', 18446744073709551615],
    'float'      => ['723e800000', 0.25],
    'double'     => ['823ff8000000000000', 1.5],
    'char'       => ['73000000e9', 'é'],
    'str8'       => ['a104496e666f', 'Info'],
    'multi-byte str8' => ['a110ceb1cebdceb4cf81ceb5ceb120e282ac', 'ανδρεα €'],
    'sym8'       => ['a303616263', 'abc'],
    'vbin8'      => ['a00362696e', 'bin'],
    'uuid'       => ['983f2a9c1e7b4d4e8a9c215d6e7f8a9b0c', '3f2a9c1e-7b4d-4e8a-9c21-5d6e7f8a9b0c'],
  }.each do |type, (hex, expected)|
    it "decodes #{type}" do
      expect(decode(hex)).to eq([expected])
    end
  end

  { 'str32' => 'b1', 'sym32' => 'b3', 'vbin32' => 'b0' }.each do |type, constructor|
    it "decodes #{type}" do
      expect(decode(constructor + '0000012c' + '78' * 300)).to eq(['x' * 300])
    end
  end

  it "decodes timestamp as a LogStash::Timestamp" do
    value = decode('83000001a0ed093a7b').first
    expect(value).to be_a(LogStash::Timestamp)
    expect(value.to_iso8601).to eq('2026-09-29T12:00:00.123Z')
  end

  it "decodes a timestamp before 1970" do
    expect(decode('83ffffffffffffffff').first.to_iso8601).to eq('1969-12-31T23:59:59.999Z')
  end

  it "returns decoded strings as UTF-8" do
    expect(decode('a104496e666f').first.encoding).to eq(Encoding::UTF_8)
  end

  {
    'empty value'         => '',
    'plain text'          => '4a6f686e', # "John": 0x4a is not an AMQP primitive constructor
    'trailing bytes'      => '540200',
    'truncated int'       => '710001',
    'truncated str8'      => 'a1054162',
    'str8 with invalid UTF-8' => 'a102c328',
    'vbin8 that is not text'  => 'a002fffe',
    'list'                => 'c0050254015402',
    'decimal32'           => '7400000000',
  }.each do |description, hex|
    it "returns nil for #{description}" do
      expect(decode(hex)).to be_nil
    end
  end

  # The Azure SDK for .NET sends DateTimeOffset, TimeSpan and Uri properties as described values:
  # the 0x00 constructor, a symbol descriptor, then the value.
  context "with a described value" do
    described = lambda do |descriptor, value_hex|
      '00a3' + format('%02x', descriptor.bytesize) + descriptor.unpack1('H*') + value_hex
    end
    long = lambda { |value| '81' + [value].pack('q>').unpack1('H*') }
    str8 = lambda { |text| 'a1' + format('%02x', text.bytesize) + text.unpack1('H*') }

    it "decodes a DateTimeOffset as a LogStash::Timestamp" do
      # 2026-09-29T12:00:00.123Z, in ticks of 100 nanoseconds since 0001-01-01T00:00:00Z
      value = decode(described.('com.microsoft:datetime-offset', long.(639_262_800_001_230_000))).first
      expect(value).to be_a(LogStash::Timestamp)
      expect(value.to_iso8601).to eq('2026-09-29T12:00:00.123Z')
    end

    it "decodes a DateTimeOffset before 1970" do
      value = decode(described.('com.microsoft:datetime-offset', long.(621_355_967_990_000_000))).first
      expect(value.to_iso8601).to eq('1969-12-31T23:59:59.000Z')
    end

    it "keeps the 100-nanosecond resolution of a DateTimeOffset" do
      {
        639_262_800_001_234_567 => '2026-09-29T12:00:00.123456700Z',
        621_355_968_000_000_001 => '1970-01-01T00:00:00.000000100Z', # one tick after 1970
        621_355_967_999_999_999 => '1969-12-31T23:59:59.999999900Z', # one tick before 1970
      }.each do |ticks, expected|
        value = decode(described.('com.microsoft:datetime-offset', long.(ticks))).first
        expect(value.to_iso8601).to eq(expected)
      end
    end

    it "decodes a TimeSpan as a number of seconds by default" do
      expect(decode(described.('com.microsoft:timespan', long.(36_000_000_000)))).to eq([3600.0])
      expect(decode(described.('com.microsoft:timespan', long.(-15_000_000)))).to eq([-1.5])
    end

    it "decodes a TimeSpan that is sent as a smalllong" do
      expect(decode(described.('com.microsoft:timespan', '5532'))).to eq([5.0e-06]) # 50 ticks
    end

    context "and a TimeSpan format" do
      {
        'zero'                => [0, '00:00:00', 0, 0.0],
        'one hour'            => [36_000_000_000, '01:00:00', 3600, 3600.0],
        'days and a fraction' => [937_845_000_000, '1.02:03:04.5000000', 93784, 93784.5],
        'a negative value'    => [-15_000_000, '-00:00:01.5000000', -1, -1.5],
        'one tick'            => [1, '00:00:00.0000001', 0, 1.0e-07],
      }.each do |description, (ticks, text, seconds, seconds_with_fraction)|
        it "decodes #{description} as text, long and float" do
          hex = described.('com.microsoft:timespan', long.(ticks))
          expect(decode(hex, 'text')).to eq([text])
          expect(decode(hex, 'long')).to eq([seconds])
          expect(decode(hex, 'long').first).to be_a(Integer)
          expect(decode(hex, 'float')).to eq([seconds_with_fraction])
          expect(decode(hex, 'float').first).to be_a(Float)
        end
      end

      it "decodes the largest and the smallest TimeSpan" do
        largest = described.('com.microsoft:timespan', long.(2**63 - 1))
        smallest = described.('com.microsoft:timespan', long.(-2**63))
        expect(decode(largest, 'text')).to eq(['10675199.02:48:05.4775807'])
        expect(decode(smallest, 'text')).to eq(['-10675199.02:48:05.4775808'])
        expect(decode(largest, 'long')).to eq([922_337_203_685])
        expect(decode(smallest, 'long')).to eq([-922_337_203_685])
      end

      it "returns the text as UTF-8" do
        expect(decode(described.('com.microsoft:timespan', long.(36_000_000_000)), 'text').first.encoding).to eq(Encoding::UTF_8)
      end

      it "does not change the other values" do
        expect(decode('5402', 'text')).to eq([2])
        expect(decode(described.('com.microsoft:uri', str8.('https://example.com/a')), 'long')).to eq(['https://example.com/a'])
      end
    end

    it "decodes a Uri as a string" do
      expect(decode(described.('com.microsoft:uri', str8.('https://example.com/a')))).to eq(['https://example.com/a'])
    end

    {
      'another descriptor'                      => described.('com.example:custom', '5402'),
      'a DateTimeOffset that is not an integer' => described.('com.microsoft:datetime-offset', str8.('a')),
      'a TimeSpan that is not an integer'       => described.('com.microsoft:timespan', str8.('a')),
      'a Uri that is not a string'              => described.('com.microsoft:uri', '5402'),
      'a described value in a described value'  => described.('com.microsoft:uri', described.('com.microsoft:uri', str8.('a'))),
      'a descriptor without a value'            => described.('com.microsoft:uri', ''),
      'a value with trailing bytes'             => described.('com.microsoft:uri', str8.('a') + '00'),
      'a descriptor that is not a symbol'       => '00' + '5377' + '5402',
      'a truncated descriptor'                  => '00a31d636f6d',
      'only the constructor'                    => '00',
    }.each do |description, hex|
      it "returns nil for #{description}" do
        expect(decode(hex)).to be_nil
      end
    end
  end
end
