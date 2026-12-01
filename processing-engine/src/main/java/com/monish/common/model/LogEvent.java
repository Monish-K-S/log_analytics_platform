package com.monish.common.model;

import java.time.Instant;
import java.util.UUID;
import lombok.Data;

@Data
public class LogEvent {

    private UUID eventId;
    private String runId;
    private long seq;
    private Instant timestamp;
    private Instant ingestedAt;
    private String service;
    private String level;
    private String message;
    private String host;
}
