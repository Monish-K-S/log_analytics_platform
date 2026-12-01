package com.monish.producer.load;

import java.util.Map;
import org.springframework.http.HttpStatus;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.server.ResponseStatusException;

@RestController
@RequestMapping("/load")
public class LoadController {

    private final LoadRunner loadRunner;

    public LoadController(LoadRunner loadRunner) {
        this.loadRunner = loadRunner;
    }

    @PostMapping("/start")
    public Map<String, Object> start(
            @RequestParam double rate,
            @RequestParam long count,
            @RequestParam(required = false) String runId) {
        try {
            return loadRunner.start(rate, count, runId);
        } catch (IllegalStateException e) {
            throw new ResponseStatusException(HttpStatus.CONFLICT, e.getMessage());
        } catch (IllegalArgumentException e) {
            throw new ResponseStatusException(HttpStatus.BAD_REQUEST, e.getMessage());
        }
    }

    @PostMapping("/stop")
    public Map<String, Object> stop() {
        return loadRunner.stop();
    }

    @GetMapping("/status")
    public Map<String, Object> status() {
        return loadRunner.status();
    }
}
