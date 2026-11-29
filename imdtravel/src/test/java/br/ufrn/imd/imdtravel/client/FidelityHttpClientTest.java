package br.ufrn.imd.imdtravel.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicReference;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.web.client.ResourceAccessException;

import com.sun.net.httpserver.HttpServer;

import br.ufrn.imd.imdtravel.config.CorrelationContext;
import br.ufrn.imd.imdtravel.config.JsonLogger;
import br.ufrn.imd.imdtravel.config.ResilienceConfig;
import br.ufrn.imd.imdtravel.config.ResilienceProperties;
import br.ufrn.imd.imdtravel.config.RestClientConfig;
import br.ufrn.imd.imdtravel.dtos.clients.BonusResponse;
import br.ufrn.imd.imdtravel.dtos.clients.PointsResponse;
import br.ufrn.imd.imdtravel.exceptions.DeadlineExceededException;
import io.github.resilience4j.circuitbreaker.CallNotPermittedException;
import io.github.resilience4j.circuitbreaker.CircuitBreakerRegistry;

class FidelityHttpClientTest {

    private HttpServer server;

    @AfterEach
    void tearDown() {
        CorrelationContext.clear();
        if (server != null) {
            server.stop(0);
        }
    }

    private FidelityHttpClient clientFor(String baseUrl, CircuitBreakerRegistry registry, long timeoutMs) {
        ResilienceProperties props = new ResilienceProperties(
                1000L, 500L, 2000L, timeoutMs, 4500L, 50, 6, 3, 5000L, 1, 2000L);
        return new FidelityHttpClient(new RestClientConfig(), props, registry, baseUrl);
    }

    private FidelityHttpClient clientFor(String baseUrl, long timeoutMs) {
        ResilienceProperties props = new ResilienceProperties(
                1000L, 500L, 2000L, timeoutMs, 4500L, 50, 6, 3, 5000L, 1, 2000L);
        return clientFor(baseUrl, new ResilienceConfig().circuitBreakerRegistry(props, new JsonLogger("imdtravel")), timeoutMs);
    }

    @Test
    void shouldPropagateCorrelationIdAndParsePointsAndBonus() throws IOException {
        AtomicReference<String> bonusCid = new AtomicReference<>();
        AtomicReference<String> pointsCid = new AtomicReference<>();

        server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
        server.createContext("/bonus", ex -> {
            bonusCid.set(ex.getRequestHeaders().getFirst("X-Correlation-Id"));
            byte[] bytes = "{\"user\":\"ana\",\"totalPoints\":350}".getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().set("Content-Type", "application/json");
            ex.sendResponseHeaders(201, bytes.length);
            ex.getResponseBody().write(bytes);
            ex.close();
        });
        server.createContext("/points", ex -> {
            pointsCid.set(ex.getRequestHeaders().getFirst("X-Correlation-Id"));
            byte[] bytes = "{\"user\":\"ana\",\"totalPoints\":350,\"entries\":[{\"cid\":\"cid-1\",\"bonus\":350}]}"
                    .getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().set("Content-Type", "application/json");
            ex.sendResponseHeaders(200, bytes.length);
            ex.getResponseBody().write(bytes);
            ex.close();
        });
        server.start();

        String baseUrl = "http://" + server.getAddress().getAddress().getHostAddress() + ":" + server.getAddress().getPort();
        FidelityHttpClient client = clientFor(baseUrl, 1000L);

        CorrelationContext.setCid("cid-1");
        BonusResponse bonus = client.bonus("ana", 350);
        PointsResponse points = client.getPoints("ana");

        assertEquals(350L, bonus.totalPoints());
        assertEquals("cid-1", bonusCid.get());
        assertEquals("cid-1", pointsCid.get());
        assertTrue(points.containsCid("cid-1"));
        assertFalse(points.containsCid("cid-other"));
    }

    @Test
    void shouldClassifyConnectionRefusedAsDefinitelyNotCreditedAndUnavailable() throws IOException {
        int unusedPort;
        try (ServerSocket ss = new ServerSocket(0, 1, InetAddress.getLoopbackAddress())) {
            unusedPort = ss.getLocalPort();
        }
        FidelityHttpClient client = clientFor("http://127.0.0.1:" + unusedPort, 500L);

        ResourceAccessException ex = assertThrows(ResourceAccessException.class, () -> client.bonus("ana", 350));
        assertTrue(FidelityHttpClient.isDefinitelyNotCredited(ex));
        assertTrue(FidelityHttpClient.isFidelityUnavailable(ex));
    }

    @Test
    void shouldClassifyReadTimeoutAsUncertainAndNotUnavailable() throws IOException {
        try (ServerSocket ss = new ServerSocket(0, 5, InetAddress.getLoopbackAddress())) {
            Thread acceptor = new Thread(() -> {
                try (Socket ignored = ss.accept()) {
                    Thread.sleep(600L);
                } catch (Exception ignored) {
                }
            });
            acceptor.setDaemon(true);
            acceptor.start();

            String baseUrl = "http://" + ss.getInetAddress().getHostAddress() + ":" + ss.getLocalPort();
            FidelityHttpClient client = clientFor(baseUrl, 150L);

            ResourceAccessException ex = assertThrows(ResourceAccessException.class, () -> client.bonus("ana", 350));
            assertFalse(FidelityHttpClient.isDefinitelyNotCredited(ex));
            assertFalse(FidelityHttpClient.isFidelityUnavailable(ex));
        }
    }

    @Test
    void shouldClassifyOpenCircuitBreakerAndDeadlineCorrectly() {
        ResilienceProperties props = ResilienceProperties.defaults();
        CircuitBreakerRegistry registry = new ResilienceConfig().circuitBreakerRegistry(props, new JsonLogger("imdtravel"));
        registry.circuitBreaker("bonus").transitionToOpenState();
        FidelityHttpClient client = clientFor("http://127.0.0.1:8080", registry, 500L);

        CallNotPermittedException cbEx = assertThrows(CallNotPermittedException.class, () -> client.bonus("ana", 100));
        assertTrue(FidelityHttpClient.isDefinitelyNotCredited(cbEx));
        assertTrue(FidelityHttpClient.isFidelityUnavailable(cbEx));

        DeadlineExceededException deadlineEx = new DeadlineExceededException("bonus", 4600L);
        assertTrue(FidelityHttpClient.isDefinitelyNotCredited(deadlineEx));
        assertFalse(FidelityHttpClient.isFidelityUnavailable(deadlineEx));
    }
}
