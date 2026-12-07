package com.shopsphere.order;

import java.time.Duration;
import java.util.Map;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.DisposableBean;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import com.azure.core.amqp.AmqpRetryOptions;
import com.azure.identity.DefaultAzureCredentialBuilder;
import com.azure.messaging.servicebus.ServiceBusClientBuilder;
import com.azure.messaging.servicebus.ServiceBusMessage;
import com.azure.messaging.servicebus.ServiceBusSenderClient;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Tags;
import tools.jackson.databind.json.JsonMapper;

/**
 * Publishes domain events to the Service Bus topic `order-events`.
 * Auth: DefaultAzureCredential -> Workload Identity federated token (AKS).
 * If SERVICEBUS_FQDN is empty (local dev, tests) events are only logged.
 *
 * The checkout does not wait for Service Bus: {@link #publish} puts the event
 * in line and returns, and one background thread sends the events in the order
 * they were published. A Service Bus that cannot be reached therefore costs
 * the customer nothing; the order is already stored and answered.
 *
 * What that leaves open: an event is given up when Service Bus refuses it or
 * does not answer (after the retries of its client), when {@value #WAITING_LIMIT}
 * events are already waiting, or when the service stops before its turn. Each
 * of these is logged as `event not published` with the full event, and counted
 * in `order_events_total{result="failed"|"dropped"}`; nothing sends it again.
 * To close that gap use the transactional outbox pattern: write the event to
 * the orders database in the same transaction as the order and relay from there.
 */
@Component
public class EventPublisher implements DisposableBean {

    /** Takes one event to its destination; Service Bus in a deployed environment. */
    interface Sender {
        void send(String messageId, String body);

        default void close() {}
    }

    /** Events waiting for Service Bus beyond this number are dropped: about 200 KB of memory at most. */
    static final int WAITING_LIMIT = 1000;
    /** How long a stopping service keeps sending what is still waiting. With the 20s of the web server it stays inside the pod's 45s. */
    static final Duration DRAIN = Duration.ofSeconds(10);
    /** One attempt to reach Service Bus; its client retries a few times before it gives up (the default is 60s per attempt). */
    static final Duration TRY_TIMEOUT = Duration.ofSeconds(15);

    private static final Logger log = LoggerFactory.getLogger(EventPublisher.class);

    private final JsonMapper json = JsonMapper.builder().build(); // Jackson 3 (Spring Boot 4 default)
    private final Sender sender; // null: no Service Bus configured
    private final MeterRegistry meters;
    private final int waitingLimit;
    private final Duration drain;
    private final ThreadPoolExecutor worker;

    @Autowired
    public EventPublisher(@Value("${servicebus.fqdn:}") String fqdn,
                          @Value("${servicebus.topic:order-events}") String topic,
                          MeterRegistry meters) {
        this(fqdn.isBlank() ? null : serviceBus(fqdn, topic), meters, WAITING_LIMIT, DRAIN);
        if (fqdn.isBlank()) {
            log.warn("SERVICEBUS_FQDN is not set: order events are only logged");
        } else {
            log.info("order events are sent in the background to topic {} of {}", topic, fqdn);
        }
    }

    EventPublisher(Sender sender, MeterRegistry meters, int waitingLimit, Duration drain) {
        this.sender = sender;
        this.meters = meters;
        this.waitingLimit = waitingLimit;
        this.drain = drain;
        BlockingQueue<Runnable> waiting = new ArrayBlockingQueue<>(waitingLimit);
        // one thread: events leave in the order they were published. It is
        // started with the first event and never keeps the JVM from stopping.
        this.worker = new ThreadPoolExecutor(1, 1, 0L, TimeUnit.MILLISECONDS, waiting, task -> {
            Thread thread = new Thread(task, "order-events");
            thread.setDaemon(true);
            return thread;
        });
        meters.gaugeCollectionSize("order_events_waiting", Tags.empty(), waiting);
    }

    private static Sender serviceBus(String fqdn, String topic) {
        // building the client does not connect; the first send does
        ServiceBusSenderClient client = new ServiceBusClientBuilder()
                .fullyQualifiedNamespace(fqdn)
                .credential(new DefaultAzureCredentialBuilder().build())
                .retryOptions(new AmqpRetryOptions().setTryTimeout(TRY_TIMEOUT))
                .sender().topicName(topic).buildClient();
        return new Sender() {
            @Override
            public void send(String messageId, String body) {
                client.sendMessage(new ServiceBusMessage(body).setContentType("application/json")
                        .setMessageId(messageId)); // enables duplicate detection
            }

            @Override
            public void close() {
                client.close();
            }
        };
    }

    /** One event on its way; kept as a class so that what is left at shutdown can be named. */
    private final class Delivery implements Runnable {
        private final String messageId;
        private final String body;

        Delivery(String messageId, String body) {
            this.messageId = messageId;
            this.body = body;
        }

        @Override
        public void run() {
            try {
                sender.send(messageId, body);
                meters.counter("order_events_total", "result", "sent").increment();
            } catch (RuntimeException e) {
                meters.counter("order_events_total", "result", "failed").increment();
                log.error("event not published (Service Bus did not take it): {}", body, e);
            }
        }
    }

    /** Returns at once: the event is sent in the background. Never throws. */
    public void publish(Map<String, Object> event) {
        String body;
        try {
            body = json.writeValueAsString(event);
        } catch (Exception e) {
            log.error("event not published (it could not be written as JSON): {}", event, e);
            return;
        }
        if (sender == null) {
            log.info("event (not published, no Service Bus configured): {}", body);
            return;
        }
        try {
            worker.execute(new Delivery(String.valueOf(event.get("orderId")), body));
        } catch (RejectedExecutionException e) {
            dropped(worker.isShutdown() ? "the service is stopping"
                    : waitingLimit + " events are already waiting for Service Bus", body);
        }
    }

    private void dropped(String reason, String body) {
        meters.counter("order_events_total", "result", "dropped").increment();
        log.error("event not published ({}): {}", reason, body);
    }

    /** Sends what is still waiting, for at most the drain time, then closes the connection. */
    @Override
    public void destroy() {
        worker.shutdown(); // takes no new events; the waiting ones are still sent
        try {
            if (!worker.awaitTermination(drain.toMillis(), TimeUnit.MILLISECONDS)) {
                for (Runnable left : worker.shutdownNow()) { // also interrupts the send under way
                    if (left instanceof Delivery delivery) {
                        dropped("the service stopped before its turn", delivery.body);
                    }
                }
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        if (sender != null) {
            sender.close();
        }
    }
}
