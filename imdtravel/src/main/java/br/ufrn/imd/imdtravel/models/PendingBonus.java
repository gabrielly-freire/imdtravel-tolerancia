package br.ufrn.imd.imdtravel.models;

import java.time.Instant;

/**
 * Bônus pendente de crédito no Fidelity, persistido no volume local para reenvio
 * em segundo plano com semântica exatamente-uma-vez.
 */
public record PendingBonus(
        String correlationId,
        String transactionId,
        String user,
        int bonus,
        boolean verifyBeforeRetry,
        int attempts,
        Instant createdAt,
        Instant lastAttemptAt) {

    public static PendingBonus create(
            String correlationId,
            String transactionId,
            String user,
            int bonus,
            boolean verifyBeforeRetry) {
        return new PendingBonus(
                correlationId,
                transactionId,
                user,
                bonus,
                verifyBeforeRetry,
                0,
                Instant.now(),
                null);
    }

    public PendingBonus withAttempt(boolean nextVerifyBeforeRetry) {
        return new PendingBonus(
                correlationId,
                transactionId,
                user,
                bonus,
                verifyBeforeRetry || nextVerifyBeforeRetry,
                attempts + 1,
                createdAt,
                Instant.now());
    }
}
