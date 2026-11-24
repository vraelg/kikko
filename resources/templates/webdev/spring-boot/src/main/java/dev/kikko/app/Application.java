package dev.kikko.app;

import java.util.Map;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

@SpringBootApplication
@RestController
public class Application {
  public static void main(String[] args) {
    SpringApplication.run(Application.class, args);
  }

  @GetMapping("/")
  public Map<String, String> root() {
    return Map.of("service", "kikko-spring-boot", "status", "ok");
  }

  @GetMapping("/healthz")
  public String healthz() {
    return "ok";
  }
}
