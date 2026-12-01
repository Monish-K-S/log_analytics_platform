package com.monish.processing.analytics;

import com.monish.common.model.LogEvent;
import com.monish.processing.entity.LogEntity;
import com.monish.processing.repository.LogRepository;
import com.monish.processing.service.LuceneIndexService;

import java.io.IOException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;

@Service
public class LogAnalyticsService {

    private final Map<String, Integer> levelCounts = new HashMap<>();
    private final Map<String, Integer> serviceCounts = new HashMap<>();
    private static final int ERROR_THRESHOLD = 10;

    private final LogRepository logRepository;
    private final LuceneIndexService luceneIndexService;

    public LogAnalyticsService(LogRepository logRepository, LuceneIndexService luceneIndexService) {
        this.logRepository = logRepository;
        this.luceneIndexService = luceneIndexService;
    }

    public List<Map<String, Object>> getLevelMetrics() {
        List<Map<String, Object>> metrics = new ArrayList<>();
        for (Map.Entry<String, Integer> entry : levelCounts.entrySet()) {
            Map<String, Object> metric = new HashMap<>();
            metric.put("level", entry.getKey());
            metric.put("count", entry.getValue());

            metrics.add(metric);
        }
        return metrics;
    }

    public void processLog(LogEvent logEvent) {
        levelCounts.put(
            logEvent.getLevel(),
            levelCounts.getOrDefault(logEvent.getLevel(), 0) + 1
        );
        serviceCounts.put(
            logEvent.getService(),
            serviceCounts.getOrDefault(logEvent.getService(), 0) + 1
        );

        LogEntity logEntity = new LogEntity();
        logEntity.setEventId(logEvent.getEventId());
        logEntity.setRunId(logEvent.getRunId());
        logEntity.setSeq(logEvent.getSeq());
        logEntity.setTimestamp(logEvent.getTimestamp());
        logEntity.setIngestedAt(logEvent.getIngestedAt());
        logEntity.setHost(logEvent.getHost());
        logEntity.setLevel(logEvent.getLevel());
        logEntity.setService(logEvent.getService());
        logEntity.setMessage(logEvent.getMessage());
        logRepository.save(logEntity);
        try{
        luceneIndexService.indexLog(logEntity);
        }catch(IOException e){
            e.printStackTrace();
        }
    }


    @Scheduled(fixedRate = 10000)
    public void printAnalytics() {
        System.out.println("===== Analytics Snapshot =====");
        System.out.println(" Level Counts:   ");
        System.out.println(levelCounts);
        System.out.println(" Service Counts:   ");
        System.out.println(serviceCounts);
        int errorCount = levelCounts.getOrDefault("ERROR", 0);
        if (errorCount > ERROR_THRESHOLD) {
            System.out.println("ALERT: HIGH ERROR volume detected");
            System.out.println("Current Error Count: " + errorCount);
        }
    }

    public Map<String, Integer> getLevelCounts() {
        return this.levelCounts;
    }

    public Map<String, Integer> getServiceCounts() {
        return this.serviceCounts;
    }

    public List<Map.Entry<String, Integer>> getTopServices() {
        List<Map.Entry<String, Integer>> sortedServices = serviceCounts
            .entrySet()
            .stream()
            .sorted(Map.Entry.<String, Integer>comparingByValue().reversed())
            .toList();

        return sortedServices;
    }

    public Map<String, Object> getErrorSummary() {
        Map<String, Object> summary = new HashMap<>();
        int errorCount = levelCounts.getOrDefault("ERROR", 0);
        int totalLogs = levelCounts
            .values()
            .stream()
            .mapToInt(Integer::intValue)
            .sum();
        double errorPercentage = (totalLogs > 0)
            ? ((double) errorCount / totalLogs) * 100
            : 0.0;

        summary.put("errorCount", errorCount);
        summary.put("totalLogs", totalLogs);
        summary.put("errorPercentage", errorPercentage);
        return summary;
    }

    public List<Map<String, String>> getAnomalies() {
        List<Map<String, String>> anomalies = new ArrayList<>();
        int errorCount = levelCounts.getOrDefault("ERROR", 0);
        int totalLogs = levelCounts
            .values()
            .stream()
            .mapToInt(Integer::intValue)
            .sum();
        double errorPercentage = (totalLogs > 0)
            ? ((double) errorCount / totalLogs) * 100
            : 0.0;

        if (errorPercentage > 40) {
            Map<String, String> anomaly = new HashMap<>();
            anomaly.put("type", "HIGH ERROR RATE");
            anomaly.put("message", "Error percentage exceeded 40");
            anomalies.add(anomaly);
        }

        return anomalies;
    }
}
