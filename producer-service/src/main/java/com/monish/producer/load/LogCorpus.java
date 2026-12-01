package com.monish.producer.load;

import java.util.Random;

public final class LogCorpus {

    public record Line(String level, String service, String host, String message) {}

    private static final String[] SERVICES = {
        "auth-service", "payment-service", "order-service", "notification-service",
    };

    private static final String[] HOSTS = {
        "server-01", "server-02", "api-gateway-01", "worker-node-01",
    };

    private static final String[] INFO = {
        "GET /api/orders/%d completed in %d ms",
        "POST /api/payments/%d accepted in %d ms",
        "user session refreshed for account %d in %d ms",
        "cache hit for order %d after %d ms",
        "notification dispatched to device %d in %d ms",
        "inventory reservation confirmed for order %d in %d ms",
        "token validated for client %d in %d ms",
        "health probe answered for pod %d in %d ms",
    };

    private static final String[] DEBUG = {
        "resolved datasource pool slot %d in %d ms",
        "serialized payload of %d bytes in %d ms",
        "partition assignment refreshed, generation %d, %d ms",
        "retry budget remaining %d for request %d",
    };

    private static final String[] WARN = {
        "connection pool at 85%% capacity after %d waits, %d ms",
        "slow query on order %d exceeded budget by %d ms",
        "retrying downstream call %d, attempt %d",
        "queue depth %d above soft limit for %d ms",
    };

    private static final String[] ERROR = {
        "payment gateway rejected order %d with status %d",
        "database query execution failed for order %d after %d ms",
        "upstream timeout calling inventory for order %d, %d ms",
        "kafka publish failed for batch %d, code %d",
    };

    private LogCorpus() {}

    public static Line sample(Random random) {
        double p = random.nextDouble();
        String level;
        String message;

        if (p < 0.02) {
            level = "ERROR";
            message = pick(ERROR, random);
        } else if (p < 0.10) {
            level = "WARN";
            message = pick(WARN, random);
        } else if (p < 0.22) {
            level = "DEBUG";
            message = pick(DEBUG, random);
        } else {
            level = "INFO";
            message = pick(INFO, random);
        }

        return new Line(
            level,
            pick(SERVICES, random),
            pick(HOSTS, random),
            message.formatted(random.nextInt(90_000) + 1, random.nextInt(400) + 1)
        );
    }

    private static String pick(String[] values, Random random) {
        return values[random.nextInt(values.length)];
    }
}
