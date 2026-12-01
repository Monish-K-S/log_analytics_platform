package com.monish.processing.entity;

import jakarta.persistence.Entity;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.Column;
import jakarta.persistence.Table;
import java.time.Instant;
import java.util.UUID;

@Entity
@Table(name = "log_entity")
public class LogEntity {

    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    private Long id;

    private String service;
    private String level;
    private String message;

    private String host;
    @Column(name = "event_id", nullable = false, unique = true)
    private UUID eventId;

    @Column(name = "run_id", nullable = false)
    private String runId;

    @Column(nullable = false)
    private long seq;

    @Column(nullable = false)
    private Instant timestamp;

    @Column(name = "ingested_at", nullable = false)
    private Instant ingestedAt;

    @Column(name = "processed_at", nullable = false, insertable = false, updatable = false)
    private Instant processedAt;

    public LogEntity() {}
    public void setId(Long id) {
        this.id = id;
    }

    public void setTimestamp(Instant timestamp) {
        this.timestamp = timestamp;
    }

    public void setService(String service) {
        this.service = service;
    }

    public void setHost(String host) {
        this.host = host;
    }

    public void setLevel(String level) {
        this.level = level;
    }

    public void setMessage(String message) {
        this.message = message;
    }

    public void setEventId(UUID eventId) {
        this.eventId = eventId;
    }

    public void setRunId(String runId) {
        this.runId = runId;
    }

    public void setSeq(long seq) {
        this.seq = seq;
    }

    public void setIngestedAt(Instant ingestedAt) {
        this.ingestedAt = ingestedAt;
    }

    public Long getId() {
        return this.id;
    }

    public Instant getTimestamp() {
        return this.timestamp;
    }

    public String getService() {
        return this.service;
    }

    public String getHost() {
        return this.host;
    }

    public String getLevel() {
        return this.level;
    }

    public String getMessage() {
        return this.message;
    }

    public UUID getEventId() {
        return this.eventId;
    }

    public String getRunId() {
        return this.runId;
    }

    public long getSeq() {
        return this.seq;
    }

    public Instant getIngestedAt() {
        return this.ingestedAt;
    }

    public Instant getProcessedAt() {
        return this.processedAt;
    }
}
