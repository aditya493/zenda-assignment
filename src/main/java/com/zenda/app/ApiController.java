package com.zenda.app;

import java.net.InetAddress;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.Map;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/api")
public class ApiController {

    @Value("${app.version:1.0.0}")
    private String version;

    @GetMapping("/health")
    public Map<String, Object> health() {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("status", "UP");
        body.put("timestamp", Instant.now().toString());
        return body;
    }

    @GetMapping("/info")
    public Map<String, Object> info() throws Exception {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("app", "zenda-app");
        body.put("version", version);
        body.put("pod", InetAddress.getLocalHost().getHostName());
        return body;
    }
}
