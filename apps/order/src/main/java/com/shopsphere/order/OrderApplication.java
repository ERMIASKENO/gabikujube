package com.shopsphere.order;

import java.time.Duration;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.context.annotation.Bean;
import org.springframework.http.client.SimpleClientHttpRequestFactory;
import org.springframework.web.client.RestClient;

@SpringBootApplication
public class OrderApplication {

    private static final Logger log = LoggerFactory.getLogger(OrderApplication.class);

    public static void main(String[] args) {
        SpringApplication.run(OrderApplication.class, args);
    }

    /**
     * One RestClient with tight timeouts. Retries/circuit-breaking are done by
     * the Istio sidecar (VirtualService retries + DestinationRule outlier
     * detection), so the app does not double-retry and amplify load.
     */
    @Bean
    RestClient restClient(@Value("${clients.connect-timeout:500ms}") Duration connect,
                          @Value("${clients.read-timeout:2s}") Duration read) {
        var factory = new SimpleClientHttpRequestFactory();
        factory.setConnectTimeout(connect);
        factory.setReadTimeout(read);
        return RestClient.builder().requestFactory(factory).build();
    }

    /**
     * PostgreSQL when DATABASE_URL is set (every deployed environment: the value
     * comes from Key Vault), memory otherwise (tests, docker compose).
     * The database store is closed with the application (its close method).
     */
    @Bean
    OrderStore orderStore(@Value("${orders.database-url:}") String databaseUrl) {
        if (databaseUrl.isBlank()) {
            log.warn("DATABASE_URL is not set: orders are kept in memory and are lost at restart");
            return new MemoryOrderStore();
        }
        return new JdbcOrderStore(DatabaseUrl.parse(databaseUrl));
    }
}
