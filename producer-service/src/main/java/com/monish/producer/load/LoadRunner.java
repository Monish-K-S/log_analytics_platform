package com.monish.producer.load;

import com.monish.common.model.LogEvent;
import com.monish.producer.service.KafkaProducerService;
import jakarta.annotation.PreDestroy;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Random;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.locks.LockSupport;
import org.springframework.stereotype.Component;

@Component
public class LoadRunner {

    private final KafkaProducerService kafkaProducerService;

    private final AtomicLong seq = new AtomicLong();
    private final AtomicBoolean benchMode = new AtomicBoolean(false);
    private final AtomicBoolean running = new AtomicBoolean(false);

    private Thread worker;
    private String runId;
    private long target;
    private long startedAtMillis;

    public LoadRunner(KafkaProducerService kafkaProducerService) {
        this.kafkaProducerService = kafkaProducerService;
    }

    /** True once any bench run has started; the demo generator uses this to stand down. */
    public boolean isBenchMode() {
        return benchMode.get();
    }

    public synchronized Map<String, Object> start(double rate, long count, String requestedRunId) {
        if (running.get()) {
            throw new IllegalStateException("a load run is already in progress");
        }
        if (rate <= 0) {
            throw new IllegalArgumentException("rate must be > 0");
        }
        if (count <= 0) {
            throw new IllegalArgumentException("count must be > 0");
        }

        this.runId = (requestedRunId == null || requestedRunId.isBlank())
            ? "run-" + Instant.now().getEpochSecond()
            : requestedRunId;
        this.target = count;
        this.startedAtMillis = System.currentTimeMillis();
        this.seq.set(0);
        this.benchMode.set(true);
        this.running.set(true);

        worker = new Thread(() -> runLoop(rate), "load-runner-" + this.runId);
        worker.setDaemon(true);
        worker.start();

        return status();
    }

    private void runLoop(double rate) {
        Random random = new Random();
        long lastTickMillis = System.currentTimeMillis();
        double budget = 0;
        long sent = 0;

        while (sent < target && running.get()) {
            long now = System.currentTimeMillis();
            budget += rate * (now - lastTickMillis) / 1000.0;
            lastTickMillis = now;

            int due = (int) Math.min(target - sent, (long) budget);
            budget -= due;

            for (int i = 0; i < due && running.get(); i++) {
                sendOne(random);
                sent++;
            }

            if (sent < target && running.get()) {
                LockSupport.parkNanos(50_000_000L);
            }
        }

        running.set(false);
    }

    private void sendOne(Random random) {
        LogCorpus.Line line = LogCorpus.sample(random);

        Instant now = Instant.now();

        LogEvent event = new LogEvent();
        event.setEventId(UUID.randomUUID());
        event.setRunId(runId);
        event.setSeq(seq.incrementAndGet());
        event.setTimestamp(now);
        event.setIngestedAt(now);
        event.setService(line.service());
        event.setLevel(line.level());
        event.setMessage(line.message());
        event.setHost(line.host());

        kafkaProducerService.sendLog(event);
    }

    public synchronized Map<String, Object> stop() {
        running.set(false);
        if (worker != null) {
            worker.interrupt();
        }
        return status();
    }

    public Map<String, Object> status() {
        Map<String, Object> status = new LinkedHashMap<>();
        status.put("runId", runId);
        status.put("running", running.get());
        status.put("sent", seq.get());
        status.put("target", target);
        status.put("elapsedMs", runId == null ? 0L : System.currentTimeMillis() - startedAtMillis);
        return status;
    }

    @PreDestroy
    public void shutdown() {
        stop();
    }
}
