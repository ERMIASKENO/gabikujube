package com.shopsphere.order;

import static org.assertj.core.api.Assertions.assertThat;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;

import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import org.junit.jupiter.api.Test;

import io.micrometer.core.instrument.simple.SimpleMeterRegistry;

/**
 * The checkout hands its event over and goes on; these tests put a stand-in in
 * the place of Service Bus that can stay silent or refuse.
 */
class EventPublisherTest {

    /** Remembers what it was given. Silent: a send does not return until {@link #answer()}. */
    static class FakeBus implements EventPublisher.Sender {
        final List<String> ids = new CopyOnWriteArrayList<>();
        final List<String> bodies = new CopyOnWriteArrayList<>();
        final AtomicInteger refusals = new AtomicInteger(); // this many sends are refused first
        final CountDownLatch reached = new CountDownLatch(1);
        private final CountDownLatch answered = new CountDownLatch(1);
        volatile boolean silent;
        volatile boolean closed;

        void answer() {
            answered.countDown();
        }

        @Override
        public void send(String messageId, String body) {
            reached.countDown();
            if (silent) {
                try {
                    answered.await();
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    throw new IllegalStateException("gave up waiting for Service Bus", e);
                }
            }
            if (refusals.getAndDecrement() > 0) {
                throw new IllegalStateException("Service Bus refused the event");
            }
            ids.add(messageId);
            bodies.add(body);
        }

        @Override
        public void close() {
            closed = true;
        }
    }

    private final FakeBus bus = new FakeBus();
    private final SimpleMeterRegistry meters = new SimpleMeterRegistry();

    private EventPublisher publisher(int waitingLimit, Duration drain) {
        return new EventPublisher(bus, meters, waitingLimit, drain);
    }

    private static Map<String, Object> placed(String orderId) {
        return Map.of("type", "OrderPlaced", "orderId", orderId, "status", "paid", "totalCents", 2499L, "currency", "EUR");
    }

    private double counted(String result) {
        return meters.counter("order_events_total", "result", result).count();
    }

    @Test
    void publishReturnsWhileServiceBusDoesNotAnswer() throws Exception {
        bus.silent = true;
        EventPublisher events = publisher(10, Duration.ofSeconds(5));

        assertTimeoutPreemptively(Duration.ofSeconds(2), () -> events.publish(placed("ord_1")));

        assertThat(bus.reached.await(5, TimeUnit.SECONDS)).isTrue(); // the send is under way in the background
        assertThat(bus.ids).isEmpty();
        assertThat(counted("sent")).isZero();

        bus.answer();
        events.destroy();
        assertThat(bus.ids).containsExactly("ord_1");
        assertThat(bus.bodies.get(0)).contains("\"type\":\"OrderPlaced\"").contains("\"orderId\":\"ord_1\"");
        assertThat(counted("sent")).isEqualTo(1.0);
        assertThat(bus.closed).isTrue();
    }

    @Test
    void eventsLeaveInTheOrderTheyWerePublished() {
        EventPublisher events = publisher(10, Duration.ofSeconds(5));
        events.publish(placed("ord_1"));
        events.publish(placed("ord_2"));
        events.publish(placed("ord_3"));
        events.destroy(); // waits for what is still in line

        assertThat(bus.ids).containsExactly("ord_1", "ord_2", "ord_3");
        assertThat(counted("sent")).isEqualTo(3.0);
    }

    @Test
    void aRefusedEventIsCountedAndTheNextOneStillLeaves() {
        bus.refusals.set(1);
        EventPublisher events = publisher(10, Duration.ofSeconds(5));
        events.publish(placed("ord_1"));
        events.publish(placed("ord_2"));
        events.destroy();

        assertThat(bus.ids).containsExactly("ord_2");
        assertThat(counted("failed")).isEqualTo(1.0);
        assertThat(counted("sent")).isEqualTo(1.0);
    }

    @Test
    void anEventBeyondTheWaitingLimitIsDroppedWithoutHoldingUpTheCheckout() throws Exception {
        bus.silent = true;
        EventPublisher events = publisher(2, Duration.ofSeconds(5));

        assertTimeoutPreemptively(Duration.ofSeconds(2), () -> {
            events.publish(placed("ord_1")); // on its way, Service Bus is silent
            events.publish(placed("ord_2")); // waiting
            events.publish(placed("ord_3")); // waiting
            events.publish(placed("ord_4")); // one too many
        });
        assertThat(counted("dropped")).isEqualTo(1.0);
        assertThat(meters.get("order_events_waiting").gauge().value()).isEqualTo(2.0);

        bus.answer();
        events.destroy();
        assertThat(bus.ids).containsExactly("ord_1", "ord_2", "ord_3");
    }

    @Test
    void aStoppingServiceGivesUpOnASilentServiceBus() throws Exception {
        bus.silent = true;
        EventPublisher events = publisher(10, Duration.ofMillis(200));
        events.publish(placed("ord_1"));
        events.publish(placed("ord_2"));
        assertThat(bus.reached.await(5, TimeUnit.SECONDS)).isTrue();

        assertTimeoutPreemptively(Duration.ofSeconds(5), () -> events.destroy());

        assertThat(bus.ids).isEmpty();
        assertThat(counted("dropped")).isEqualTo(1.0); // ord_2 never had its turn
        assertThat(bus.closed).isTrue();
    }

    @Test
    void anEventPublishedAfterTheServiceStoppedIsDropped() {
        EventPublisher events = publisher(10, Duration.ofSeconds(5));
        events.destroy();
        events.publish(placed("ord_1"));

        assertThat(bus.ids).isEmpty();
        assertThat(counted("dropped")).isEqualTo(1.0);
    }

    @Test
    void withoutServiceBusEventsAreOnlyLogged() {
        EventPublisher events = new EventPublisher("", "order-events", meters);
        events.publish(placed("ord_1"));
        events.destroy();

        assertThat(counted("sent")).isZero();
        assertThat(counted("dropped")).isZero();
    }
}
