gateway:
  host: "0.0.0.0"
  port: 50051

transports:
  mode: "websocket"
  websocket:
    host: "0.0.0.0"
    port: 8765
    first_message_timeout_seconds: 10
    discovery_idle_timeout_seconds: 5
    terminal_flush_timeout_seconds: 2
    terminal_peer_close_timeout_seconds: 30
    queue_maxsize: 100
    queue_put_timeout_seconds: 1
    max_message_bytes: 131072
    connector_max_workers: 8
    connector_max_pending: 8
    output_chunk_bytes: 8000
    allow_unauthenticated_local_dev: false

voice_activity_detection:
  threshold: 0.5
  start_debounce_ms: 96
  end_silence_ms: 1000
  speech_end_grace_ms: 1000
  fallback_sample_rate_hertz: 8000

connectors:
  aws_lex_websocket_connector:
    type: "aws_lex_websocket_connector"
    class: "AWSLexWebSocketConnector"
    module: "connectors.aws_lex_websocket_connector"
    supported_transports: ["websocket"]
    config:
      region_name: "REGION_VALUE"
      initial_trigger_text: "hello"
      barge_in_enabled: false
      audio_logging:
        enabled: false

monitoring:
  enabled: false

authentication:
  enabled: false

jwt_validation:
  enabled: false

websocket_jwt_validation:
  enabled: true
  datasource_url: "wss://HOSTNAME_VALUE"
  datasource_schema_uuid: "a38a10b7-43e4-4676-a076-a7d6dce9387d"
  cache_duration_minutes: 60

data_source:
  enabled: false

websocket_data_source:
  enabled: false

logging:
  gateway:
    level: "INFO"
    file: ""
  web:
    level: "WARNING"
    file: ""
