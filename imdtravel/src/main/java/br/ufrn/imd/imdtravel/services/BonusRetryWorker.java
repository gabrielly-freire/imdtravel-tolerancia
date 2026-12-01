package br.ufrn.imd.imdtravel.services;

import java.util.List;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

import br.ufrn.imd.imdtravel.client.FidelityClient;
import br.ufrn.imd.imdtravel.client.FidelityHttpClient;
import br.ufrn.imd.imdtravel.config.CorrelationContext;
import br.ufrn.imd.imdtravel.config.JsonLogger;
import br.ufrn.imd.imdtravel.dtos.clients.PointsResponse;
import br.ufrn.imd.imdtravel.models.PendingBonus;
import br.ufrn.imd.imdtravel.repositories.PendingBonusRepository;

/**
 * Drena periodicamente a fila persistida de bônus pendentes em segundo plano.
 * Reenvia direto quando há certeza de que o crédito não aconteceu e confere
 * previamente em {@code GET /points} quando há dúvida.
 */
@Component
public class BonusRetryWorker {

    private final PendingBonusRepository pendingBonuses;
    private final FidelityClient fidelity;
    private final JsonLogger logger;
    private final boolean enabled;

    public BonusRetryWorker(
            PendingBonusRepository pendingBonuses,
            FidelityClient fidelity,
            JsonLogger logger,
            @Value("${imdtravel.resilience.bonus-retry-enabled:true}") boolean enabled) {
        this.pendingBonuses = pendingBonuses;
        this.fidelity = fidelity;
        this.logger = logger;
        this.enabled = enabled;
    }

    @Scheduled(fixedDelayString = "${imdtravel.resilience.bonus-retry-interval-ms:2000}")
    public void scheduledDrain() {
        if (!enabled) {
            return;
        }
        drainPending();
    }

    public void drainPending() {
        List<PendingBonus> items = pendingBonuses.findAll();
        for (PendingBonus item : items) {
            long startNs = System.nanoTime();
            CorrelationContext.setCid(item.correlationId());
            try {
                if (item.verifyBeforeRetry()) {
                    PointsResponse points = fidelity.getPoints(item.user());
                    if (points != null && points.containsCid(item.correlationId())) {
                        pendingBonuses.remove(item.transactionId());
                        long ms = (System.nanoTime() - startNs) / 1_000_000L;
                        logger.logBonusAlreadyCredited(item.correlationId(), item.transactionId(),
                                item.user(), item.bonus(), item.attempts() + 1, ms);
                        continue;
                    }
                }

                fidelity.bonus(item.user(), item.bonus());
                pendingBonuses.remove(item.transactionId());
                long ms = (System.nanoTime() - startNs) / 1_000_000L;
                logger.logBonusRetried(item.correlationId(), item.transactionId(),
                        item.user(), item.bonus(), item.attempts() + 1, ms);
            } catch (RuntimeException e) {
                boolean uncertain = !FidelityHttpClient.isDefinitelyNotCredited(e);
                PendingBonus updated = item.withAttempt(uncertain);
                pendingBonuses.update(updated);
                logger.logBonusRetryFailed(item.correlationId(), item.transactionId(),
                        item.user(), item.bonus(), updated.attempts(), updated.verifyBeforeRetry(),
                        e.getClass().getSimpleName());
                if (FidelityHttpClient.isFidelityUnavailable(e)) {
                    break;
                }
            } finally {
                CorrelationContext.clear();
            }
        }
    }
}
