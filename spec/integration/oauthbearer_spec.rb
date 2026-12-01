# encoding: utf-8
require "logstash/devutils/rspec/spec_helper"
require "logstash/inputs/kafka"
require "logstash/outputs/kafka"
require "rspec/wait"
require "base64"
require "json"
require "tempfile"
require "uri"

# Please run kafka_test_setup.sh prior to executing this integration test.
# The setup creates build/oauth/private_key.pem and build/oauth/jwks.json. The Kafka broker verifies
# access tokens with the JWKS file. The token endpoint of this spec signs them with the private key.
describe "SASL/OAUTHBEARER authentication", :integration => true do
  let(:allowed_urls_property) { "org.apache.kafka.sasl.oauthbearer.allowed.urls" }
  let(:allowed_files_property) { "org.apache.kafka.sasl.oauthbearer.allowed.files" }

  def base64url(data)
    Base64.urlsafe_encode64(data, padding: false)
  end

  def rs256_jwt(claims)
    header = { 'alg' => 'RS256', 'typ' => 'JWT', 'kid' => @jwk['kid'] }
    signing_input = "#{base64url(header.to_json)}.#{base64url(claims.to_json)}"
    signer = java.security.Signature.getInstance("SHA256withRSA")
    signer.initSign(@private_key)
    signer.update(signing_input.to_java_bytes)
    "#{signing_input}.#{base64url(String.from_java_bytes(signer.sign))}"
  end

  def signed_with_test_key?(jwt)
    header, payload, signature = jwt.split('.')
    verifier = java.security.Signature.getInstance("SHA256withRSA")
    verifier.initVerify(@public_key)
    verifier.update("#{header}.#{payload}".to_java_bytes)
    verifier.verify(Base64.urlsafe_decode64(signature).to_java_bytes)
  end

  def claims_of(jwt)
    JSON.parse(Base64.urlsafe_decode64(jwt.split('.')[1]))
  end

  before(:all) do
    @private_key_path = File.join(Dir.pwd, 'build/oauth/private_key.pem')
    @jwk = JSON.parse(File.read(File.join(Dir.pwd, 'build/oauth/jwks.json')))['keys'].first

    key_factory = java.security.KeyFactory.getInstance("RSA")
    pkcs8 = Base64.decode64(File.read(@private_key_path).lines.reject { |line| line.start_with?('-----') }.join)
    @private_key = key_factory.generatePrivate(java.security.spec.PKCS8EncodedKeySpec.new(pkcs8.to_java_bytes))
    to_integer = ->(value) { Base64.urlsafe_decode64(value).unpack1('H*').to_i(16) }
    @public_key = key_factory.generatePublic(
      java.security.spec.RSAPublicKeySpec.new(to_integer.(@jwk['n']), to_integer.(@jwk['e'])))

    @requests = requests = []
    now = Time.now.to_i
    # The broker expects this issuer and this audience, see spec/fixtures/kafka_sasl_config.properties
    access_token = rs256_jwt(
      'iss' => 'logstash-integration-tests',
      'aud' => 'logstash-kafka-broker',
      'sub' => 'logstash',
      'iat' => now,
      'exp' => now + 3600,
      'scope' => 'kafka'
    )
    response = { 'access_token' => access_token, 'token_type' => 'Bearer', 'expires_in' => 3600 }.to_json.to_java_bytes

    @token_endpoint = com.sun.net.httpserver.HttpServer.create(java.net.InetSocketAddress.new("127.0.0.1", 0), 0)
    @token_endpoint.createContext("/token") do |exchange|
      requests << {
        :authorization => exchange.getRequestHeaders.getFirst("Authorization"),
        :params => URI.decode_www_form(String.from_java_bytes(exchange.getRequestBody.readAllBytes)).to_h
      }
      exchange.getResponseHeaders.add("Content-Type", "application/json")
      exchange.sendResponseHeaders(200, response.length)
      body = exchange.getResponseBody
      body.write(response)
      body.close
    end
    @token_endpoint.start
    @token_endpoint_url = "http://127.0.0.1:#{@token_endpoint.getAddress.getPort}/token"
  end

  after(:all) { @token_endpoint.stop(0) }

  let(:assertion) { rs256_jwt('iss' => 'logstash-client', 'sub' => 'logstash-client', 'exp' => Time.now.to_i + 300) }
  let(:assertion_file) { Tempfile.new('assertion').tap { |file| file.write(assertion); file.flush } }

  let(:topic) { 'logstash_integration_oauth_topic' }
  let(:timeout_seconds) { 30 }
  let(:num_events) { 10 }
  # Each example has its own marker, so events that are already in the topic do not count.
  let(:marker) { "oauth-#{rand(36**8).to_s(36)}" }

  let(:oauth_config) {{
    'bootstrap_servers' => 'localhost:9094',
    'security_protocol' => 'SASL_PLAINTEXT',
    'sasl_mechanism' => 'OAUTHBEARER',
    'sasl_jaas_config' => 'org.apache.kafka.common.security.oauthbearer.OAuthBearerLoginModule required;',
    'sasl_login_callback_handler_class' => 'org.apache.kafka.common.security.oauthbearer.OAuthBearerLoginCallbackHandler',
    'sasl_oauthbearer_token_endpoint_url' => @token_endpoint_url,
    'sasl_oauthbearer_client_credentials_client_id' => 'logstash-client',
    'sasl_oauthbearer_scope' => 'kafka'
  }}

  before do
    @requests.clear
    java.lang.System.setProperty(allowed_urls_property, @token_endpoint_url)
    java.lang.System.setProperty(allowed_files_property, [assertion_file.path, @private_key_path].join(','))
  end

  after do
    java.lang.System.clearProperty(allowed_urls_property)
    java.lang.System.clearProperty(allowed_files_property)
    assertion_file.close!
  end

  def send_events(config)
    output = LogStash::Outputs::Kafka.new(config.merge('topic_id' => topic))
    output.register
    output.multi_receive(num_events.times.map { |i| LogStash::Event.new('message' => "#{marker} #{i}") })
    output.close
  end

  def read_events(config)
    input = LogStash::Inputs::Kafka.new(config.merge('topics' => [topic], 'group_id' => marker, 'auto_offset_reset' => 'earliest'))
    input.register
    queue = Queue.new
    events = []
    thread = Thread.new { input.run(queue) }
    begin
      wait(timeout_seconds).for {
        events << queue.pop until queue.empty?
        events.count { |event| event.get('message').include?(marker) }
      }.to eq(num_events)
    ensure
      input.do_stop
      thread.kill
      thread.join(30)
    end
  end

  # The output sends events and the input reads them back. Both must log in at the token endpoint
  # and then authenticate at the broker with the access token.
  def send_and_read_events(credentials)
    config = oauth_config.merge(credentials)
    send_events(config)
    read_events(config)
    expect(@requests).not_to be_empty
  end

  it "authenticates with a client assertion file" do
    send_and_read_events('sasl_oauthbearer_assertion_file' => assertion_file.path)

    @requests.each do |request|
      expect(request[:authorization]).to be_nil
      expect(request[:params]).to eq(
        'grant_type' => 'client_credentials',
        'client_assertion_type' => 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer',
        'client_assertion' => assertion,
        'client_id' => 'logstash-client',
        'scope' => 'kafka'
      )
    end
  end

  it "authenticates with a client assertion that the client signs" do
    send_and_read_events(
      'sasl_oauthbearer_assertion_private_key_file' => @private_key_path,
      'sasl_oauthbearer_assertion_claim_iss' => 'logstash-client',
      'sasl_oauthbearer_assertion_claim_sub' => 'logstash-client',
      'sasl_oauthbearer_assertion_claim_aud' => 'https://auth.example.com'
    )

    @requests.each do |request|
      expect(request[:authorization]).to be_nil
      expect(request[:params]).to include(
        'grant_type' => 'client_credentials',
        'client_assertion_type' => 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
      )
      client_assertion = request[:params]['client_assertion']
      expect(signed_with_test_key?(client_assertion)).to be true
      expect(claims_of(client_assertion)).to include(
        'iss' => 'logstash-client',
        'sub' => 'logstash-client',
        'aud' => 'https://auth.example.com'
      )
    end
  end

  it "authenticates with a client secret" do
    send_and_read_events('sasl_oauthbearer_client_credentials_client_secret' => 'logstash-secret')

    @requests.each do |request|
      expect(request[:authorization]).to eq("Basic " + Base64.strict_encode64("logstash-client:logstash-secret"))
      expect(request[:params]).to eq('grant_type' => 'client_credentials', 'scope' => 'kafka')
    end
  end
end
