package br.ufrn.imd.imdtravel.services;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import java.net.ConnectException;
import java.net.http.HttpTimeoutException;
import java.nio.file.Path;
import java.util.List;
import java.util.concurrent.atomic.AtomicReference;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.springframework.web.client.ResourceAccessException;

import br.ufrn.imd.imdtravel.config.CorrelationContext;
import br.ufrn.imd.imdtravel.config.JsonLogger;
import br.ufrn.imd.imdtravel.client.FidelityClient;
import br.ufrn.imd.imdtravel.dtos.clients.BonusResponse;
import br.ufrn.imd.imdtravel.dtos.clients.PointsResponse;
import br.ufrn.imd.imdtravel.models.PendingBonus;
import br.ufrn.imd.imdtravel.repositories.FilePendingBonusRepository;

class BonusRetryWorkerTest {

    @TempDir
    Path dir;

    private FilePendingBonusRepository repo;
    private FidelityClient fidelity;
    private BonusRetryWorker worker;

    @BeforeEach
    void setUp() {
        repo = new FilePendingBonusRepository(dir.toString());
        fidelity = mock(FidelityClient.class);
        worker = new BonusRetryWorker(repo, fidelity, new JsonLogger("imdtravel"), true);
    }

    @AfterEach
    void tearDown() {
        CorrelationContext.clear();
    }

    @Test
    void shouldRetryDirectlyWithoutCheckingPointsWhenVerifyFlagIsFalse() {
        repo.enqueue(PendingBonus.create("cid-orig", "tx-1", "ana", 350, false));
        AtomicReference<String> cidDuringCall = new AtomicReference<>();
        when(fidelity.bonus("ana", 350)).thenAnswer(inv -> {
            cidDuringCall.set(CorrelationContext.getCid());
            return new BonusResponse("ana", 350);
        });

        worker.drainPending();

        verify(fidelity, never()).getPoints(anyString());
        verify(fidelity).bonus("ana", 350);
        assertEquals("cid-orig", cidDuringCall.get());
        assertEquals(0, repo.count());
        assertNull(CorrelationContext.getCid());
    }

    @Test
    void shouldNotDuplicateBonusWhenPointsAlreadyContainsCorrelationId() {
        repo.enqueue(PendingBonus.create("cid-dup", "tx-2", "ana", 350, true));
        when(fidelity.getPoints("ana")).thenReturn(
                new PointsResponse("ana", 350, List.of(new PointsResponse.Entry("cid-dup", 350))));

        worker.drainPending();

        verify(fidelity).getPoints("ana");
        verify(fidelity, never()).bonus(anyString(), anyInt());
        assertEquals(0, repo.count());
    }

    @Test
    void shouldRetryBonusWhenVerifyFlagIsTrueAndPointsDoesNotContainCid() {
        repo.enqueue(PendingBonus.create("cid-miss", "tx-3", "ana", 350, true));
        when(fidelity.getPoints("ana")).thenReturn(new PointsResponse("ana", 0, List.of()));
        when(fidelity.bonus("ana", 350)).thenReturn(new BonusResponse("ana", 350));

        worker.drainPending();

        verify(fidelity).getPoints("ana");
        verify(fidelity).bonus("ana", 350);
        assertEquals(0, repo.count());
    }

    @Test
    void shouldMarkVerifyBeforeRetryAfterTimeoutDuringRetry() {
        repo.enqueue(PendingBonus.create("cid-to", "tx-4", "ana", 350, false));
        when(fidelity.bonus("ana", 350))
                .thenThrow(new ResourceAccessException("read timeout", new HttpTimeoutException("read timed out")));

        worker.drainPending();

        assertEquals(1, repo.count());
        PendingBonus updated = repo.findAll().get(0);
        assertTrue(updated.verifyBeforeRetry());
        assertEquals(1, updated.attempts());
    }

    @Test
    void shouldStopCurrentRoundAndKeepVerifyFlagFalseWhenConnectionRefused() {
        repo.enqueue(PendingBonus.create("cid-1", "tx-1", "ana", 350, false));
        repo.enqueue(PendingBonus.create("cid-2", "tx-2", "bia", 420, false));
        when(fidelity.bonus("ana", 350))
                .thenThrow(new ResourceAccessException("refused", new ConnectException("Connection refused")));

        worker.drainPending();

        verify(fidelity).bonus("ana", 350);
        verify(fidelity, never()).bonus("bia", 420);
        assertEquals(2, repo.count());
        PendingBonus first = repo.findAll().get(0);
        assertFalse(first.verifyBeforeRetry());
        assertEquals(1, first.attempts());
    }
}
