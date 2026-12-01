CREATE TABLE log_entity (
    id           BIGSERIAL   PRIMARY KEY,
    event_id     UUID        NOT NULL,
    run_id       TEXT        NOT NULL,
    seq          BIGINT      NOT NULL,
    "timestamp"  TIMESTAMPTZ NOT NULL,
    ingested_at  TIMESTAMPTZ NOT NULL,
    processed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    service      TEXT        NOT NULL,
    level        TEXT        NOT NULL,
    message      TEXT        NOT NULL,
    host         TEXT        NOT NULL,

    CONSTRAINT uq_log_entity_event_id UNIQUE (event_id),
    CONSTRAINT uq_log_entity_run_seq  UNIQUE (run_id, seq)
);

CREATE INDEX idx_log_entity_level_time   ON log_entity (level, "timestamp");
CREATE INDEX idx_log_entity_service_time ON log_entity (service, "timestamp");
