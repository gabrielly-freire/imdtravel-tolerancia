package br.ufrn.imd.imdtravel.client;

import java.net.ConnectException;
import java.net.http.HttpConnectTimeoutException;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;
import org.springframework.web.client.HttpClientErrorException;
import org.springframework.web.client.RestClient;

import br.ufrn.imd.imdtravel.config.ResilienceProperties;
import br.ufrn.imd.imdtravel.config.RestClientConfig;
import br.ufrn.imd.imdtravel.dtos.clients.BonusRequest;
import br.ufrn.imd.imdtravel.dtos.clients.BonusResponse;
import br.ufrn.imd.imdtravel.dtos.clients.PointsResponse;
import br.ufrn.imd.imdtravel.exceptions.DeadlineExceededException;
import io.github.resilience4j.circuitbreaker.CallNotPermittedException;
import io.github.resilience4j.circuitbreaker.CircuitBreaker;
import io.github.resilience4j.circuitbreaker.CircuitBreakerRegistry;

@Component
public class FidelityHttpClient implements FidelityClient {

    private final RestClient http;
    private final CircuitBreaker bonusCb;

    public FidelityHttpClient(
            RestClientConfig restClientConfig,
            ResilienceProperties resilienceProperties,
            CircuitBreakerRegistry circuitBreakerRegistry,
            @Value("${imdtravel.fidelity-url}") String baseUrl) {
        this.http = restClientConfig.createClient(baseUrl, resilienceProperties.timeoutBonusMs());
        this.bonusCb = circuitBreakerRegistry.circuitBreaker("bonus");
    }

    @Override
    public BonusResponse bonus(String user, int bonus) {
        return bonusCb.executeSupplier(() -> http.post()
                .uri("/bonus")
                .body(new BonusRequest(user, bonus))
                .retrieve()
                .body(BonusResponse.class));
    }

    @Override
    public PointsResponse getPoints(String user) {
        return bonusCb.executeSupplier(() -> http.get()
                .uri(u -> u.path("/points").queryParam("user", user).build())
                .retrieve()
                .body(PointsResponse.class));
    }

    /**
     * Indica quando há certeza de que a requisição não creditou o bônus no Fidelity
     * (circuito aberto, prazo expirado antes da chamada, conexão recusada ou erro 4xx).
     */
    public static boolean isDefinitelyNotCredited(Throwable t) {
        return hasCause(t, CallNotPermittedException.class)
                || hasCause(t, DeadlineExceededException.class)
                || neverConnected(t)
                || hasCause(t, HttpClientErrorException.class);
    }

    /** Indica quando o Fidelity segue inacessível (circuito aberto ou conexão recusada). */
    public static boolean isFidelityUnavailable(Throwable t) {
        return hasCause(t, CallNotPermittedException.class) || neverConnected(t);
    }

    private static boolean neverConnected(Throwable t) {
        return hasCause(t, ConnectException.class) || hasCause(t, HttpConnectTimeoutException.class);
    }

    private static boolean hasCause(Throwable t, Class<? extends Throwable> type) {
        for (Throwable cur = t; cur != null; cur = cur.getCause()) {
            if (type.isInstance(cur)) {
                return true;
            }
        }
        return false;
    }
}
