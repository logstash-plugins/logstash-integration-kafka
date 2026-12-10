# encoding: utf-8
require "logstash/devutils/rspec/spec_helper"
require "logstash/inputs/kafka"
require "concurrent"
require "tempfile"


describe LogStash::Inputs::Kafka do
  let(:common_config) { { 'topics' => ['logstash'] } }
  let(:config) { common_config }
  let(:consumer_double) { double(:consumer) }
  let(:needs_raise) { false }
  let(:payload) {
    10.times.map do
      org.apache.kafka.clients.consumer.ConsumerRecord.new("logstash", 0, 0, "key", "value")
    end
  }
  subject { LogStash::Inputs::Kafka.new(config) }

  describe '#poll' do
    before do
      polled = false
      allow(consumer_double).to receive(:poll) do
        if polled
          []
        else
          polled = true
          payload
        end
      end
    end

    it 'should poll' do
      expect(consumer_double).to receive(:poll)
      expect(subject.do_poll(consumer_double)).to eq(payload)
    end

    it 'should return nil if Kafka Exception is encountered' do
      expect(consumer_double).to receive(:poll).and_raise(org.apache.kafka.common.errors.TopicAuthorizationException.new(''))
      expect(subject.do_poll(consumer_double)).to be_empty
    end

    it 'should not throw if Kafka Exception is encountered' do
      expect(consumer_double).to receive(:poll).and_raise(org.apache.kafka.common.errors.TopicAuthorizationException.new(''))
      expect{subject.do_poll(consumer_double)}.not_to raise_error
    end

    it 'should return no records if Assertion Error is encountered' do
      expect(consumer_double).to receive(:poll).and_raise(java.lang.AssertionError.new(''))
      expect{subject.do_poll(consumer_double)}.to raise_error(java.lang.AssertionError)
    end
  end

  describe '#maybe_commit_offset' do
    context 'with auto commit disabled' do
      let(:config) { common_config.merge('enable_auto_commit' => false) }

      it 'should call commit on the consumer' do
        expect(consumer_double).to receive(:commitSync)
        subject.maybe_commit_offset(consumer_double)
      end
      it 'should not throw if a Kafka Exception is encountered' do
        expect(consumer_double).to receive(:commitSync).and_raise(org.apache.kafka.common.errors.TopicAuthorizationException.new(''))
        expect{subject.maybe_commit_offset(consumer_double)}.not_to raise_error
      end

      it 'should throw if Assertion Error is encountered' do
        expect(consumer_double).to receive(:commitSync).and_raise(java.lang.AssertionError.new(''))
        expect{subject.maybe_commit_offset(consumer_double)}.to raise_error(java.lang.AssertionError)
      end
    end

    context 'with auto commit enabled' do
      let(:config) { common_config.merge('enable_auto_commit' => true) }

      it 'should not call commit on the consumer' do
        expect(consumer_double).not_to receive(:commitSync)
        subject.maybe_commit_offset(consumer_double)
      end
    end
  end

  describe '#register' do
    it "should register" do
      expect { subject.register }.to_not raise_error
    end

    it "raises ConfigurationError when share_group_acknowledgement_on_error is set in consumer_group mode" do
      config['share_group_acknowledgement_on_error'] = 'reject'
      expect { subject.register }.to raise_error(LogStash::ConfigurationError, /share_group_acknowledgement_on_error/)
    end

    context "when the deprecated `default` is specified" do
      let(:config) { common_config.merge('client_dns_lookup' => 'default') }

      it 'should fallback `client_dns_lookup` to `use_all_dns_ips`' do
        subject.register

        expect(subject.client_dns_lookup).to eq('use_all_dns_ips')
      end
    end
  end

  describe '#running' do
    let(:q) { Queue.new }
    let(:config) { common_config.merge('client_id' => 'test') }

    before do
      expect(subject).to receive(:create_consumer).once.and_return(consumer_double)
      allow(consumer_double).to receive(:wakeup)
      allow(consumer_double).to receive(:close)
      allow(consumer_double).to receive(:subscribe)
    end

    context 'when running' do
      before do
        polled = false
        allow(consumer_double).to receive(:poll) do
          if polled
            []
          else
            polled = true
            payload
          end
        end

        subject.register
        t = Thread.new do
          sleep(1)
          subject.do_stop
        end
        subject.run(q)
        t.join
      end

      it 'should process the correct number of events' do
        expect(q.size).to eq(10)
      end

      it 'should set the consumer thread name' do
        expect(subject.instance_variable_get('@runner_threads').first.get_name).to eq("kafka-input-worker-test-0")
      end

      context 'with records value frozen' do
        # boolean, module name & nil .to_s are frozen by default (https://bugs.ruby-lang.org/issues/16150)
        let(:payload) do [
          org.apache.kafka.clients.consumer.ConsumerRecord.new("logstash", 0, 0, "nil", nil),
          org.apache.kafka.clients.consumer.ConsumerRecord.new("logstash", 0, 0, "true", true),
          org.apache.kafka.clients.consumer.ConsumerRecord.new("logstash", 0, 0, "false", false),
          org.apache.kafka.clients.consumer.ConsumerRecord.new("logstash", 0, 0, "frozen", "".freeze)
        ]
        end

        it "should process events" do
          expect(q.size).to eq(4)
        end
      end
    end

    context 'when errors are encountered during poll' do
      before do
        raised, polled = false
        allow(consumer_double).to receive(:poll) do
          unless raised
            raised = true
            raise exception
          end
          if polled
            []
          else
            polled = true
            payload
          end
        end

        subject.register
        t = Thread.new do
          sleep 2
          subject.do_stop
        end
        subject.run(q)
        t.join
      end

      context "when a Kafka exception is raised" do
        let(:exception) { org.apache.kafka.common.errors.TopicAuthorizationException.new('Invalid topic') }

        it 'should poll successfully' do
          expect(q.size).to eq(10)
        end
      end

      context "when a StandardError is raised" do
        let(:exception) { StandardError.new('Standard Error') }

        it 'should retry and poll successfully' do
          expect(q.size).to eq(10)
        end
      end

      context "when a java error is raised" do
        let(:exception) { java.lang.AssertionError.new('Fatal assertion') }

        it "should not retry" do
          expect(q.size).to eq(0)
        end
      end
    end
  end

  it 'uses plain codec by default' do
    expect( subject.codec ).to respond_to :decode
    expect( subject.codec.class ).to be LogStash::Codecs::Plain
  end

  context 'with codec option' do

    let(:config) { super().merge 'codec' => 'line' }

    it 'uses specified codec' do
      expect( subject.codec ).to respond_to :decode
      expect( subject.codec.class ).to be LogStash::Codecs::Line
    end

  end

  context 'when oauth is configured' do
    let(:config) { super().merge(
      'security_protocol' => 'SASL_PLAINTEXT',
      'sasl_mechanism' => 'OAUTHBEARER',
      'sasl_oauthbearer_token_endpoint_url' => 'https://auth.example.com/token',
      'sasl_oauthbearer_scope_claim_name' => 'custom_scope'
    )}

    it "sets oauth properties" do
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).
        to receive(:new).with(hash_including(
          'security.protocol' => 'SASL_PLAINTEXT',
          'sasl.mechanism' => 'OAUTHBEARER',
          'sasl.oauthbearer.token.endpoint.url' => 'https://auth.example.com/token',
          'sasl.oauthbearer.scope.claim.name' => 'custom_scope'
        )).and_return(kafka_client = double('kafka-consumer'))

      expect(subject.send(:create_consumer, 'test-client-1', 'group_instance_id')).to be kafka_client
    end
  end

  context 'when oauth client assertion is configured' do
    let(:assertion_file) { Tempfile.new('assertion') }
    let(:private_key_file) { Tempfile.new('private_key') }
    let(:template_file) { Tempfile.new('template') }

    after { [assertion_file, private_key_file, template_file].each(&:close!) }

    let(:config) { super().merge(
      'security_protocol' => 'SASL_PLAINTEXT',
      'sasl_mechanism' => 'OAUTHBEARER',
      'sasl_oauthbearer_token_endpoint_url' => 'https://auth.example.com/token',
      'sasl_oauthbearer_client_credentials_client_id' => 'logstash-client',
      'sasl_oauthbearer_scope' => 'kafka.read'
    )}

    def expect_consumer_with(props_matcher)
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).
        to receive(:new).with(props_matcher).and_return(kafka_client = double('kafka-consumer'))
      expect(subject.send(:create_consumer, 'test-client-3', 'group_instance_id')).to be kafka_client
    end

    let(:consumer_props) do
      props = nil
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).to receive(:new) { |p| props = p; double('kafka-consumer') }
      subject.send(:create_consumer, 'test-client-3', 'group_instance_id')
      props
    end

    it "uses the Kafka defaults for the locally-generated assertion" do
      expect_consumer_with(hash_including(
        'sasl.oauthbearer.assertion.algorithm' => 'RS256',
        'sasl.oauthbearer.assertion.claim.exp.seconds' => '300',
        'sasl.oauthbearer.assertion.claim.nbf.seconds' => '60',
        'sasl.oauthbearer.assertion.claim.jti.include' => 'false'
      ))
    end

    context 'with a pre-generated assertion file' do
      let(:config) { super().merge('sasl_oauthbearer_assertion_file' => assertion_file.path) }

      it "sets the client id, scope and assertion file" do
        expect_consumer_with(hash_including(
          'sasl.oauthbearer.token.endpoint.url' => 'https://auth.example.com/token',
          'sasl.oauthbearer.client.credentials.client.id' => 'logstash-client',
          'sasl.oauthbearer.scope' => 'kafka.read',
          'sasl.oauthbearer.assertion.file' => assertion_file.path
        ))
      end

      it "does not set a client secret or an assertion issuer" do
        expect(consumer_props.containsKey('sasl.oauthbearer.client.credentials.client.secret')).to be false
        expect(consumer_props.containsKey('sasl.oauthbearer.assertion.claim.iss')).to be false
      end
    end

    context 'with a locally-generated assertion' do
      let(:config) { super().merge(
        'sasl_oauthbearer_jwt_retriever_class' => 'org.apache.kafka.common.security.oauthbearer.JwtBearerJwtRetriever',
        'sasl_oauthbearer_assertion_algorithm' => 'ES256',
        'sasl_oauthbearer_assertion_claim_aud' => 'https://auth.example.com',
        'sasl_oauthbearer_assertion_claim_exp_seconds' => 600,
        'sasl_oauthbearer_assertion_claim_iss' => 'logstash',
        'sasl_oauthbearer_assertion_claim_jti_include' => true,
        'sasl_oauthbearer_assertion_claim_nbf_seconds' => 30,
        'sasl_oauthbearer_assertion_claim_sub' => 'logstash-client',
        'sasl_oauthbearer_assertion_private_key_file' => private_key_file.path,
        'sasl_oauthbearer_assertion_private_key_passphrase' => 'key-secret',
        'sasl_oauthbearer_assertion_template_file' => template_file.path
      )}

      it "sets the assertion properties" do
        expect_consumer_with(hash_including(
          'sasl.oauthbearer.jwt.retriever.class' => 'org.apache.kafka.common.security.oauthbearer.JwtBearerJwtRetriever',
          'sasl.oauthbearer.assertion.algorithm' => 'ES256',
          'sasl.oauthbearer.assertion.claim.aud' => 'https://auth.example.com',
          'sasl.oauthbearer.assertion.claim.exp.seconds' => '600',
          'sasl.oauthbearer.assertion.claim.iss' => 'logstash',
          'sasl.oauthbearer.assertion.claim.jti.include' => 'true',
          'sasl.oauthbearer.assertion.claim.nbf.seconds' => '30',
          'sasl.oauthbearer.assertion.claim.sub' => 'logstash-client',
          'sasl.oauthbearer.assertion.private.key.file' => private_key_file.path,
          'sasl.oauthbearer.assertion.private.key.passphrase' => 'key-secret',
          'sasl.oauthbearer.assertion.template.file' => template_file.path
        ))
      end

      it "does not expose the private key passphrase" do
        expect(subject.sasl_oauthbearer_assertion_private_key_passphrase.inspect).to eq('<password>')
      end
    end

    context 'with a client secret' do
      let(:config) { super().merge('sasl_oauthbearer_client_credentials_client_secret' => 'client-secret') }

      it "sets the client secret" do
        expect_consumer_with(hash_including('sasl.oauthbearer.client.credentials.client.secret' => 'client-secret'))
      end

      it "does not expose the client secret" do
        expect(subject.sasl_oauthbearer_client_credentials_client_secret.inspect).to eq('<password>')
      end
    end
  end

  context 'when sasl is configured' do
    let(:config) { super().merge(
      'security_protocol' => 'SASL_PLAINTEXT',
      'sasl_mechanism' => 'OAUTHBEARER',
      'sasl_login_connect_timeout_ms' => 15000,
      'sasl_login_read_timeout_ms' => 5000,
      'sasl_login_retry_backoff_ms' => 200,
      'sasl_login_retry_backoff_max_ms' => 15000,
      'sasl_login_callback_handler_class' => 'org.example.CustomLoginHandler'
    )}

    it "sets sasl login properties" do
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).
        to receive(:new).with(hash_including(
          'security.protocol' => 'SASL_PLAINTEXT',
          'sasl.mechanism' => 'OAUTHBEARER',
          'sasl.login.connect.timeout.ms' => '15000',
          'sasl.login.read.timeout.ms' => '5000',
          'sasl.login.retry.backoff.ms' => '200',
          'sasl.login.retry.backoff.max.ms' => '15000',
          'sasl.login.callback.handler.class' => 'org.example.CustomLoginHandler'
        )).and_return(kafka_client = double('kafka-consumer'))

      expect(subject.send(:create_consumer, 'test-client-2', 'group_instance_id')).to be kafka_client
    end

    context 'with sasl_jaas_config' do
      shared_examples 'sasl_jaas_config password handling' do
        it "sasl_jaas_config.value returns the original string" do
          subject.register
          expect(subject.sasl_jaas_config.value).to eq(jaas_config_value)
        end

        it "sasl_jaas_config.inspect does not expose the password" do
          subject.register
          expect(subject.sasl_jaas_config.inspect).not_to include('admin-secret')
          expect(subject.sasl_jaas_config.inspect).to eq('<password>')
        end
      end

      context 'with single-line config' do
        let(:jaas_config_value) { 'org.apache.kafka.common.security.plain.PlainLoginModule required username="admin" password="admin-secret";' }
        let(:config) { super().merge('sasl_jaas_config' => jaas_config_value) }

        include_examples 'sasl_jaas_config password handling'
      end

      context 'with multiline config' do
        let(:jaas_config_value) {
          <<~JAAS
            org.apache.kafka.common.security.plain.PlainLoginModule required
              username="admin"
              password="admin-secret"
              user_admin="admin-secret"
              user_alice="alice-secret";
          JAAS
        }
        let(:config) { super().merge('sasl_jaas_config' => jaas_config_value) }

        include_examples 'sasl_jaas_config password handling'
      end
    end
  end

  describe "schema registry" do
    let(:base_config) do {
          'schema_registry_url' => 'http://localhost:8081',
          'topics' => ['logstash'],
          'consumer_threads' => 4
    }
    end

    context "schema_registry_url" do
      let(:config) { base_config }

      it "conflict with value_deserializer_class should fail" do
        config['value_deserializer_class'] = 'my.fantasy.Deserializer'
        expect { subject.register }.to raise_error LogStash::ConfigurationError, /Option schema_registry_url prohibit the customization of value_deserializer_class/
      end

      it "conflict with topics_pattern should fail" do
        config['topics_pattern'] = 'topic_.*'
        expect { subject.register }.to raise_error LogStash::ConfigurationError, /Option schema_registry_url prohibit the customization of topics_pattern/
      end

      it 'switches default codec to json' do
        expect( subject.codec ).to respond_to :decode
        expect( subject.codec.class ).to be LogStash::Codecs::JSON
      end
    end

    context 'when kerberos auth is used' do
      ['SASL_SSL', 'SASL_PLAINTEXT'].each do |protocol|
        context "with #{protocol}" do
          ['auto', 'skip'].each do |vsr|
            context "when validata_schema_registry is #{vsr}" do
              let(:config) { base_config.merge({'security_protocol' => protocol, 'schema_registry_validation' => vsr}) }

              it 'skips verification' do
                expect(subject).not_to receive(:check_for_schema_registry_connectivity_and_subjects)
                expect { subject.register }.not_to raise_error
              end
            end
          end
        end
      end
    end

    context 'when kerberos auth is not used' do
      context "when skip_verify is set to auto" do
        let(:config) { base_config.merge({'schema_registry_validation' => 'auto'})}
        it 'performs verification' do
          expect(subject).to receive(:check_for_schema_registry_connectivity_and_subjects)
          expect { subject.register }.not_to raise_error
        end
      end

      context "when skip_verify is set to default" do
        let(:config) { base_config }
        it 'performs verification' do
          expect(subject).to receive(:check_for_schema_registry_connectivity_and_subjects)
          expect { subject.register }.not_to raise_error
        end
      end

      context "when skip_verify is set to skip" do
        let(:config) { base_config.merge({'schema_registry_validation' => 'skip'})}
        it 'should skip verification' do
          expect(subject).not_to receive(:check_for_schema_registry_connectivity_and_subjects)
          expect { subject.register }.not_to raise_error
        end
      end
    end
  end

  context "decorate_events" do
    let(:config) { { 'decorate_events' => 'extended'} }

    it "should raise error for invalid value" do
      config['decorate_events'] = 'avoid'
      expect { subject.register }.to raise_error LogStash::ConfigurationError, /Something is wrong with your configuration./
    end

    it "should map old true boolean value to :record_props mode" do
      config['decorate_events'] = "true"
      subject.register
      expect(subject.metadata_mode).to include(:record_props)
    end

    context "guards against nil header" do
      let(:header) { double(:value => nil, :key => "k") }
      let(:headers) { [ header ] }
      let(:record) { double(:headers => headers, :topic => "topic", :partition => 0,
                            :offset => 123456789, :key => "someId", :timestamp => nil ) }

      it "does not raise error when key is nil" do
        subject.register
        evt = LogStash::Event.new('message' => 'Hello')
        expect { subject.maybe_set_metadata(evt, record) }.not_to raise_error
      end
    end

    context "headers_encoding" do
      # Application properties of an event sent to Azure Event Hubs over AMQP, as its Kafka endpoint delivers them
      let(:headers) do
        {
          'version' => '5402',                  # smallint 2
          'tenantKey' => 'a104496e666f',        # str8 "Info"
          'batchTimestamp' => '83000001a0ed093a7b',
          'name' => '4a6f686e',                 # plain UTF-8 "John"
          'raw' => 'fffe',                      # neither AMQP nor UTF-8
        }.map { |key, hex| double(:key => key, :value => [hex].pack('H*').to_java_bytes) }
      end
      let(:record) { double(:headers => headers, :topic => "topic", :partition => 0,
                            :offset => 123456789, :key => "someId", :timestamp => nil ) }
      let(:event) { LogStash::Event.new('message' => 'Hello') }

      it "defaults to utf8, keeping only the headers whose bytes are valid UTF-8" do
        subject.register
        subject.maybe_set_metadata(event, record)
        expect(event.get("[@metadata][kafka][headers]")).to eq('version' => "T\u0002", 'name' => 'John')
      end

      context "with amqp" do
        let(:config) { super().merge('headers_encoding' => 'amqp') }

        it "decodes AMQP primitives and falls back to utf8 for the other headers" do
          subject.register
          subject.maybe_set_metadata(event, record)
          expect(event.get("[@metadata][kafka][headers][version]")).to eq(2)
          expect(event.get("[@metadata][kafka][headers][tenantKey]")).to eq('Info')
          expect(event.get("[@metadata][kafka][headers][batchTimestamp]").to_iso8601).to eq('2026-09-29T12:00:00.123Z')
          expect(event.get("[@metadata][kafka][headers][name]")).to eq('John')
          expect(event.include?("[@metadata][kafka][headers][raw]")).to be false
        end

        context "and properties that Event Hubs delivers as plain strings" do
          let(:headers) do
            {
              'message-id' => '616263', # plain UTF-8 "abc", which is also the AMQP short 25187
              'to' => '5553',           # plain UTF-8 "US", which is also the AMQP smalllong 83
              'other' => '5553',
            }.map { |key, hex| double(:key => key, :value => [hex].pack('H*').to_java_bytes) }
          end

          it "keeps them as strings" do
            subject.register
            subject.maybe_set_metadata(event, record)
            expect(event.get("[@metadata][kafka][headers]")).to eq('message-id' => 'abc', 'to' => 'US', 'other' => 83)
          end
        end

        context "and a .NET TimeSpan" do
          # The described type com.microsoft:timespan with a long: the ticks of 1 day, 2 hours, 3 minutes and 4.5 seconds
          let(:headers) do
            hex = '00a316' + 'com.microsoft:timespan'.unpack1('H*') + '81' + [937_845_000_000].pack('q>').unpack1('H*')
            [double(:key => 'elapsed', :value => [hex].pack('H*').to_java_bytes)]
          end

          { 'text' => '1.02:03:04.5000000', 'long' => 93784, 'float' => 93784.5 }.each do |format, expected|
            it "adds #{expected.inspect} with headers_timespan_format => #{format}" do
              config['headers_timespan_format'] = format
              subject.register
              subject.maybe_set_metadata(event, record)
              expect(event.get("[@metadata][kafka][headers][elapsed]")).to eq(expected)
              expect(event.get("[@metadata][kafka][headers][elapsed]")).to be_a(expected.class)
            end
          end

          it "adds the number of seconds as a float by default" do
            subject.register
            subject.maybe_set_metadata(event, record)
            expect(event.get("[@metadata][kafka][headers][elapsed]")).to eq(93784.5)
          end
        end
      end

      context "with header keys that are not valid field references" do
        let(:headers) do
          {
            'tenant[0]' => 'a104496e666f', # str8 "Info"
            'name[0]' => '4a6f686e',       # plain UTF-8 "John"
            '' => '4a6f686e',
            'name' => '4a6f686e',
          }.map { |key, hex| double(:key => key, :value => [hex].pack('H*').to_java_bytes) }
        end

        %w(utf8 amqp).each do |headers_encoding|
          it "skips them and keeps the other headers with #{headers_encoding}" do
            config['headers_encoding'] = headers_encoding
            subject.register
            expect { subject.maybe_set_metadata(event, record) }.not_to raise_error
            expect(event.get("[@metadata][kafka][headers]")).to eq('name' => 'John')
          end
        end
      end

      it "rejects unknown values" do
        config['headers_encoding'] = 'base64'
        expect { subject.register }.to raise_error LogStash::ConfigurationError
      end

      it "rejects unknown headers_timespan_format values" do
        config['headers_timespan_format'] = 'ticks'
        expect { subject.register }.to raise_error LogStash::ConfigurationError
      end
    end
  end

  context 'with client_rack' do
    let(:config) { super().merge('client_rack' => 'EU-R1') }

    it "sets broker rack parameter" do
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).
          to receive(:new).with(hash_including('client.rack' => 'EU-R1')).
              and_return kafka_client = double('kafka-consumer')

      expect( subject.send(:create_consumer, 'sample_client-0', 'group_instance_id') ).to be kafka_client
    end
  end

  context 'auto_offset_reset config' do
    let(:base_props) do
      {
        'bootstrap.servers' => 'localhost:9092',
        'key.deserializer' => 'org.apache.kafka.common.serialization.StringDeserializer',
        'value.deserializer' => 'org.apache.kafka.common.serialization.StringDeserializer'
      }
    end

    %w[earliest latest none by_duration:PT1H by_duration:P1D by_duration:PT30S by_duration:PT15M].each do |value|
      it "accepts '#{value}' as a valid auto.offset.reset value" do
        props = base_props.merge('auto.offset.reset' => value)
        expect { org.apache.kafka.clients.consumer.ConsumerConfig.new(props) }.to_not raise_error
      end
    end

    %w[by_duration: by_duration:INVALID by_duration:-PT1H by_duration:abc].each do |value|
      it "rejects '#{value}' as an invalid auto.offset.reset value" do
        props = base_props.merge('auto.offset.reset' => value)
        expect { org.apache.kafka.clients.consumer.ConsumerConfig.new(props) }.to raise_error(org.apache.kafka.common.config.ConfigException)
      end
    end
  end

  context 'string integer config' do
    let(:config) { super().merge('session_timeout_ms' => '25000',
                                 'max_poll_interval_ms' => '345000',
                                 'reconnect_backoff_max_ms' => '1500') }

    it "sets integer values" do
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).
          to receive(:new).with(hash_including('session.timeout.ms' => '25000',
                                               'max.poll.interval.ms' => '345000',
                                               'reconnect.backoff.max.ms' => '1500')).
              and_return kafka_client = double('kafka-consumer')

      expect( subject.send(:create_consumer, 'sample_client-1', 'group_instance_id') ).to be kafka_client
    end
  end

  context 'integer config' do
    let(:config) { super().merge('session_timeout_ms' => 25200,
                                 'max_poll_interval_ms' => 123_000,
                                 'reconnect_backoff_max_ms' => 1500) }

    it "sets integer values" do
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).
          to receive(:new).with(hash_including('session.timeout.ms' => '25200',
                                               'max.poll.interval.ms' => '123000',
                                               'reconnect.backoff.max.ms' => '1500')).
              and_return kafka_client = double('kafka-consumer')

      expect( subject.send(:create_consumer, 'sample_client-2', 'group_instance_id') ).to be kafka_client
    end
  end

  context 'string boolean config' do
    let(:config) { super().merge('enable_auto_commit' => 'false', 'check_crcs' => 'true') }

    it "sets parameters" do
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).
          to receive(:new).with(hash_including('enable.auto.commit' => 'false', 'check.crcs' => 'true')).
              and_return kafka_client = double('kafka-consumer')

      expect( subject.send(:create_consumer, 'sample_client-3', 'group_instance_id') ).to be kafka_client
      expect( subject.enable_auto_commit ).to be false
    end
  end

  context 'boolean config' do
    let(:config) { super().merge('enable_auto_commit' => true, 'check_crcs' => false) }

    it "sets parameters" do
      expect(org.apache.kafka.clients.consumer.KafkaConsumer).
          to receive(:new).with(hash_including('enable.auto.commit' => 'true', 'check.crcs' => 'false')).
              and_return kafka_client = double('kafka-consumer')

      expect( subject.send(:create_consumer, 'sample_client-4', 'group_instance_id') ).to be kafka_client
      expect( subject.enable_auto_commit ).to be true
    end
  end

  context 'share group mode' do
    let(:share_consumer_double) { double('kafka-share-consumer') }
    let(:config) { common_config.merge('consumer_mode' => 'share_group') }

    before do
      allow(share_consumer_double).to receive(:subscribe)
      allow(share_consumer_double).to receive(:wakeup)
      allow(share_consumer_double).to receive(:close)
    end

    describe '#register' do
      it "registers without error" do
        expect { subject.register }.not_to raise_error
      end

      it "raises ConfigurationError when group_instance_id is set" do
        config['group_instance_id'] = 'my-instance'
        expect { subject.register }.to raise_error(LogStash::ConfigurationError, /group_instance_id/)
      end

      it "raises ConfigurationError when partition_assignment_strategy is set" do
        config['partition_assignment_strategy'] = 'sticky'
        expect { subject.register }.to raise_error(LogStash::ConfigurationError, /partition_assignment_strategy/)
      end

      it "raises ConfigurationError when schema_registry_url is set" do
        config['schema_registry_url'] = 'http://localhost:8081'
        expect { subject.register }.to raise_error(LogStash::ConfigurationError, /schema_registry_url/)
      end

      %w[
        enable_auto_commit
        auto_commit_interval_ms
        heartbeat_interval_ms
        session_timeout_ms
        isolation_level
        auto_offset_reset
        exclude_internal_topics
        group_protocol
      ].each do |opt|
        it "raises ConfigurationError when #{opt} is set in the pipeline config" do
          config[opt] = case opt
                        when 'enable_auto_commit', 'exclude_internal_topics' then 'true'
                        when 'auto_commit_interval_ms', 'heartbeat_interval_ms', 'session_timeout_ms' then '5000'
                        when 'isolation_level' then 'read_committed'
                        when 'auto_offset_reset' then 'earliest'
                        when 'group_protocol' then 'consumer'
                        end
          expect { subject.register }.to raise_error(LogStash::ConfigurationError, /#{opt}/)
        end
      end

      it "accepts check_crcs in share_group mode (supported by KafkaShareConsumer)" do
        config['check_crcs'] = true
        expect { subject.register }.not_to raise_error
      end

      it "accepts auto_create_topics in share_group mode (supported by KafkaShareConsumer)" do
        config['auto_create_topics'] = true
        expect { subject.register }.not_to raise_error
      end
    end

    describe '#create_share_consumer' do
      it "creates a KafkaShareConsumer with correct bootstrap_servers and group_id" do
        expect(org.apache.kafka.clients.consumer.KafkaShareConsumer).
          to receive(:new).with(hash_including(
            'bootstrap.servers' => 'localhost:9092',
            'group.id' => 'logstash'
          )).and_return(share_consumer_double)

        expect(subject.send(:create_share_consumer, 'test-share-client-0')).to be share_consumer_double
      end

      it "does not set enable.auto.commit, isolation.level or auto.offset.reset" do
        expect(org.apache.kafka.clients.consumer.KafkaShareConsumer).
          to receive(:new) do |props|
            expect(props).not_to have_key('enable.auto.commit')
            expect(props).not_to have_key('isolation.level')
            expect(props).not_to have_key('auto.offset.reset')
            share_consumer_double
          end

        subject.send(:create_share_consumer, 'test-share-client-0')
      end

      it "sets share.acknowledgement.mode to explicit" do
        expect(org.apache.kafka.clients.consumer.KafkaShareConsumer).
          to receive(:new).with(hash_including('share.acknowledgement.mode' => 'explicit')).
              and_return(share_consumer_double)

        subject.send(:create_share_consumer, 'test-share-client-0')
      end

      context 'with client_rack' do
        let(:config) { super().merge('client_rack' => 'US-EAST-1') }

        it "passes client.rack to the share consumer" do
          expect(org.apache.kafka.clients.consumer.KafkaShareConsumer).
            to receive(:new).with(hash_including('client.rack' => 'US-EAST-1')).
                and_return(share_consumer_double)

          subject.send(:create_share_consumer, 'test-share-client-0')
        end
      end
    end

    describe '#running in share_group mode' do
      let(:q) { Queue.new }
      let(:payload) do
        5.times.map { org.apache.kafka.clients.consumer.ConsumerRecord.new("logstash", 0, 0, "key", "value") }
      end

      before do
        subject.register
        expect(subject).to receive(:create_share_consumer).once.and_return(share_consumer_double)
        polled = false
        allow(share_consumer_double).to receive(:poll) do
          if polled
            []
          else
            polled = true
            payload
          end
        end
        allow(share_consumer_double).to receive(:acknowledge)
        allow(share_consumer_double).to receive(:commitSync)
      end

      it "processes events and acknowledges each record" do
        expect(share_consumer_double).to receive(:acknowledge).exactly(5).times
        expect(share_consumer_double).to receive(:commitSync).at_least(:once)

        t = Thread.new { sleep(1); subject.do_stop }
        subject.run(q)
        t.join

        expect(q.size).to eq(5)
      end

      it "acknowledges with ACCEPT on successful record processing" do
        ack_accept = org.apache.kafka.clients.consumer.AcknowledgeType::ACCEPT
        expect(share_consumer_double).to receive(:acknowledge).with(anything, ack_accept).exactly(5).times
        allow(share_consumer_double).to receive(:commitSync)

        t = Thread.new { sleep(1); subject.do_stop }
        subject.run(q)
        t.join
      end
    end

    describe '#commit_share_acknowledgements' do
      # `ShareConsumer#commitSync` reports per-partition acknowledgement failures in its
      # return value instead of raising, so they are only visible if the plugin inspects it.
      let(:topic_id_partition) do
        org.apache.kafka.common.TopicIdPartition.new(
          org.apache.kafka.common.Uuid.randomUuid, 3, "logstash")
      end
      let(:rejected) do
        java.util.Optional.of(
          org.apache.kafka.common.errors.InvalidRecordStateException.new("acquisition lock expired"))
      end

      before { subject.register }

      it "warns about acknowledgements the broker rejected" do
        allow(share_consumer_double).to receive(:commitSync).and_return({ topic_id_partition => rejected })

        expect(subject.logger).to receive(:warn).with(
          /rejected/, hash_including(:topic => "logstash", :partition => 3))

        subject.send(:commit_share_acknowledgements, share_consumer_double)
      end

      it "stays quiet when every acknowledgement succeeded" do
        allow(share_consumer_double).to receive(:commitSync).
          and_return({ topic_id_partition => java.util.Optional.empty })

        expect(subject.logger).to_not receive(:warn)

        subject.send(:commit_share_acknowledgements, share_consumer_double)
      end

      it "tolerates the empty map returned when there was nothing to acknowledge" do
        allow(share_consumer_double).to receive(:commitSync).and_return(java.util.Collections.emptyMap)

        expect(subject.logger).to_not receive(:warn)

        expect { subject.send(:commit_share_acknowledgements, share_consumer_double) }.to_not raise_error
      end
    end

    describe 'acknowledgement_on_error' do
      before { subject.register }

      context 'with release strategy (default)' do
        it "uses RELEASE ack type on error" do
          expect(subject.instance_variable_get(:@share_group_ack_error_type)).to eq(
            org.apache.kafka.clients.consumer.AcknowledgeType::RELEASE
          )
        end
      end

      context 'with reject strategy' do
        let(:config) { super().merge('share_group_acknowledgement_on_error' => 'reject') }

        it "uses REJECT ack type on error" do
          expect(subject.instance_variable_get(:@share_group_ack_error_type)).to eq(
            org.apache.kafka.clients.consumer.AcknowledgeType::REJECT
          )
        end
      end
    end
  end
end
