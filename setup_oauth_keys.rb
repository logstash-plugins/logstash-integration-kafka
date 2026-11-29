# Creates the RSA key pair for the SASL/OAUTHBEARER integration tests:
#   <dir>/private_key.pem  signs the access tokens that the token endpoint of the specs returns
#   <dir>/jwks.json        the Kafka broker reads it to verify those access tokens
#
# Usage: jruby setup_oauth_keys.rb <dir>
require 'java'
require 'fileutils'
require 'json'

# JRuby returns a java.math.BigInteger as a Ruby Integer. A JWK holds it as unsigned big-endian bytes.
def base64url(integer)
  hex = integer.to_s(16)
  hex = "0#{hex}" if hex.length.odd?
  java.util.Base64.getUrlEncoder.withoutPadding.encodeToString([hex].pack('H*').to_java_bytes)
end

dir = ARGV.fetch(0)
FileUtils.mkdir_p(dir)

generator = java.security.KeyPairGenerator.getInstance('RSA')
generator.java_send(:initialize, [Java::int], 2048)
key_pair = generator.generateKeyPair

pkcs8 = java.util.Base64.getMimeEncoder(64, "\n".to_java_bytes).encodeToString(key_pair.getPrivate.getEncoded)
File.write(File.join(dir, 'private_key.pem'), "-----BEGIN PRIVATE KEY-----\n#{pkcs8}\n-----END PRIVATE KEY-----\n")

public_key = java.security.KeyFactory.getInstance('RSA').
  getKeySpec(key_pair.getPublic, java.security.spec.RSAPublicKeySpec.java_class)
jwk = {
  'kty' => 'RSA',
  'use' => 'sig',
  'alg' => 'RS256',
  'kid' => 'logstash-integration',
  'n' => base64url(public_key.getModulus),
  'e' => base64url(public_key.getPublicExponent)
}
File.write(File.join(dir, 'jwks.json'), JSON.generate('keys' => [jwk]))
