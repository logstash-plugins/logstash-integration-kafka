#!/bin/bash
# Setup Kafka and create test topics

set -ex

# download DEST URL
# Downloads URL to DEST, retrying transient failures
# (e.g. archive.apache.org timing out or failing the TLS handshake).
download() {
  local dest="$1" url="$2"
  local attempt
  for attempt in 1 2 3 4 5; do
    if curl -fsSL --connect-timeout 60 --max-time 900 -o "$dest" "$url"; then
      return 0
    fi
    echo "Downloading $url failed (attempt $attempt/5)"
    if [ "$attempt" -lt 5 ]; then sleep 20; fi
  done
  rm -f "$dest"
  echo "Could not download $dest"
  return 1
}

# check if KAFKA_VERSION env var is set
if [ -n "${KAFKA_VERSION+1}" ]; then
  echo "KAFKA_VERSION is $KAFKA_VERSION"
else
   KAFKA_VERSION=4.3.2
fi

KAFKA_MAJOR_VERSION="${KAFKA_VERSION%%.*}"

export _JAVA_OPTIONS="-Djava.net.preferIPv4Stack=true"

rm -rf build
mkdir build

echo "Setup Kafka version $KAFKA_VERSION"
if [ ! -e "kafka_2.13-$KAFKA_VERSION.tgz" ]; then
  echo "Kafka not present locally, downloading"
  download "kafka_2.13-$KAFKA_VERSION.tgz" "https://archive.apache.org/dist/kafka/$KAFKA_VERSION/kafka_2.13-$KAFKA_VERSION.tgz"
fi
cp "kafka_2.13-$KAFKA_VERSION.tgz" "build/kafka.tgz"
mkdir "build/kafka" && tar xzf "build/kafka.tgz" -C "build/kafka" --strip-components 1

if [ -f "build/kafka/bin/zookeeper-server-start.sh" ]; then
  echo "Starting ZooKeeper"
  build/kafka/bin/zookeeper-server-start.sh -daemon "build/kafka/config/zookeeper.properties"
  sleep 10
else
  echo "Use KRaft for Kafka version $KAFKA_VERSION"

  echo "log.dirs=${PWD}/build/kafka-logs" >> build/kafka/config/server.properties

  build/kafka/bin/kafka-storage.sh format \
    --cluster-id $(build/kafka/bin/kafka-storage.sh random-uuid) \
    --config build/kafka/config/server.properties \
    --ignore-formatted \
    --standalone
fi

echo "Setting up TLS keystores and truststore"
rm -Rf tls_repository
mkdir tls_repository
./setup_keystore_and_truststore.sh

echo "Setting up the signing key and the JWKS file for SASL/OAUTHBEARER"
jruby setup_oauth_keys.rb build/oauth
OAUTH_JWKS_URL="file://${PWD}/build/oauth/jwks.json"

echo "Configuring SASL_PLAINTEXT listener on port 9094 and SASL_SSL listener on port 9095"
cat spec/fixtures/kafka_sasl_config.properties >> build/kafka/config/server.properties
echo "sasl.oauthbearer.jwks.endpoint.url=${OAUTH_JWKS_URL}" >> build/kafka/config/server.properties
echo "ssl.keystore.location=${PWD}/tls_repository/kafka_broker.jks" >> build/kafka/config/server.properties
echo "ssl.keystore.password=changeit" >> build/kafka/config/server.properties
echo "ssl.key.password=changeit" >> build/kafka/config/server.properties

echo "Starting Kafka broker"
# The broker reads the JWKS file only when its URL is in the allowed.urls system property
KAFKA_OPTS="-Dorg.apache.kafka.sasl.oauthbearer.allowed.urls=${OAUTH_JWKS_URL}" build/kafka/bin/kafka-server-start.sh -daemon "build/kafka/config/server.properties" --override advertised.host.name=127.0.0.1 --override log.dirs="${PWD}/build/kafka-logs"
sleep 10

echo "Creating SCRAM credentials for logstash user"
build/kafka/bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config 'SCRAM-SHA-256=[iterations=8192,password=logstash-secret]' --entity-type users --entity-name logstash
build/kafka/bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config 'SCRAM-SHA-512=[iterations=8192,password=logstash-secret]' --entity-type users --entity-name logstash

echo "Setup Confluent Platform"
# check if CONFLUENT_VERSION env var is set
if [ -n "${CONFLUENT_VERSION+1}" ]; then
  echo "CONFLUENT_VERSION is $CONFLUENT_VERSION"
else
   CONFLUENT_VERSION=8.3.1
fi
if [ ! -e "confluent-community-$CONFLUENT_VERSION.tar.gz" ]; then
  echo "Confluent Platform not present locally, downloading"
  CONFLUENT_MINOR=$(echo "$CONFLUENT_VERSION" | sed -n 's/^\([[:digit:]]*\.[[:digit:]]*\)\.[[:digit:]]*$/\1/p')
  echo "CONFLUENT_MINOR is $CONFLUENT_MINOR"
  download "confluent-community-$CONFLUENT_VERSION.tar.gz" "http://packages.confluent.io/archive/$CONFLUENT_MINOR/confluent-community-$CONFLUENT_VERSION.tar.gz"
fi
cp "confluent-community-$CONFLUENT_VERSION.tar.gz" "build/confluent_platform.tar.gz"
mkdir "build/confluent_platform" && tar xzf "build/confluent_platform.tar.gz" -C "build/confluent_platform" --strip-components 1

echo "Configuring TLS on Schema registry"
# configure schema-registry to handle https on 8083 port
if [[ "$OSTYPE" == "darwin"* ]]; then
  sed -i '' 's/http:\/\/0.0.0.0:8081/http:\/\/0.0.0.0:8081, https:\/\/0.0.0.0:8083/g' "build/confluent_platform/etc/schema-registry/schema-registry.properties"
else
  sed -i 's/http:\/\/0.0.0.0:8081/http:\/\/0.0.0.0:8081, https:\/\/0.0.0.0:8083/g' "build/confluent_platform/etc/schema-registry/schema-registry.properties"
fi
echo "ssl.keystore.location=`pwd`/tls_repository/schema_reg.jks" >> "build/confluent_platform/etc/schema-registry/schema-registry.properties"
echo "ssl.keystore.password=changeit" >> "build/confluent_platform/etc/schema-registry/schema-registry.properties"
echo "ssl.key.password=changeit" >> "build/confluent_platform/etc/schema-registry/schema-registry.properties"

cp "build/confluent_platform/etc/schema-registry/schema-registry.properties" "build/confluent_platform/etc/schema-registry/authed-schema-registry.properties"
echo "authentication.method=BASIC" >> "build/confluent_platform/etc/schema-registry/authed-schema-registry.properties"
echo "authentication.roles=admin,developer,user,sr-user" >> "build/confluent_platform/etc/schema-registry/authed-schema-registry.properties"
echo "authentication.realm=SchemaRegistry-Props" >> "build/confluent_platform/etc/schema-registry/authed-schema-registry.properties"
cp spec/fixtures/jaas.config "build/confluent_platform/etc/schema-registry"
if [[ "$KAFKA_MAJOR_VERSION" -eq 3 ]]; then
  cp "spec/fixtures/jaas$KAFKA_MAJOR_VERSION.config" "build/confluent_platform/etc/schema-registry/jaas.config"
fi

cp spec/fixtures/pwd "build/confluent_platform/etc/schema-registry"

echo "Setting up test topics with test data"
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_topic_plain --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_topic_plain_with_headers --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_topic_plain_with_headers_badly --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_topic_snappy --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_topic_lz4 --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 1 --replication-factor 1 --topic logstash_integration_topic1 --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 2 --replication-factor 1 --topic logstash_integration_topic2 --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_topic3 --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 1 --replication-factor 1 --topic logstash_integration_gzip_topic --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 1 --replication-factor 1 --topic logstash_integration_snappy_topic --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 1 --replication-factor 1 --topic logstash_integration_lz4_topic --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 1 --replication-factor 1 --topic logstash_integration_zstd_topic --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_partitioner_topic --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_static_membership_topic --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_sasl_topic --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 3 --replication-factor 1 --topic logstash_integration_sasl_output_topic --bootstrap-server localhost:9092
build/kafka/bin/kafka-topics.sh --create --partitions 1 --replication-factor 1 --topic logstash_integration_oauth_topic --bootstrap-server localhost:9092
download build/apache_logs.txt https://s3.amazonaws.com/data.elasticsearch.org/apache_logs/apache_logs.txt
cat build/apache_logs.txt | build/kafka/bin/kafka-console-producer.sh --topic logstash_integration_topic_plain --bootstrap-server localhost:9092
cat build/apache_logs.txt | build/kafka/bin/kafka-console-producer.sh --topic logstash_integration_topic_snappy --bootstrap-server localhost:9092 --compression-codec snappy
cat build/apache_logs.txt | build/kafka/bin/kafka-console-producer.sh --topic logstash_integration_topic_lz4 --bootstrap-server localhost:9092 --compression-codec lz4
cat build/apache_logs.txt | build/kafka/bin/kafka-console-producer.sh --topic logstash_integration_sasl_topic --bootstrap-server localhost:9092

echo "Setup complete, running specs"
