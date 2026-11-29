package br.ufrn.imd.imdtravel.repositories;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.nio.file.Path;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.stream.IntStream;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import br.ufrn.imd.imdtravel.models.PendingBonus;

class FilePendingBonusRepositoryTest {

    @TempDir
    Path dir;

    private PendingBonus pending(int i, boolean verifyBeforeRetry) {
        return PendingBonus.create("cid-" + i, "tx-" + i, "user" + i, 350, verifyBeforeRetry);
    }

    @Test
    void shouldReturnEmptyWhenNoPendingBonusesExist() {
        var repo = new FilePendingBonusRepository(dir.toString());
        assertTrue(repo.findAll().isEmpty());
        assertEquals(0, repo.count());
    }

    @Test
    void shouldEnqueuePersistAcrossInstancesUpdateAndRemove() {
        var repo = new FilePendingBonusRepository(dir.toString());
        PendingBonus item = pending(1, false);
        repo.enqueue(item);
        repo.enqueue(item); // duplicado pelo mesmo transactionId deve ser ignorado

        var reloaded = new FilePendingBonusRepository(dir.toString());
        assertEquals(1, reloaded.count());
        PendingBonus loaded = reloaded.findAll().get(0);
        assertEquals("cid-1", loaded.correlationId());
        assertEquals("tx-1", loaded.transactionId());
        assertEquals("user1", loaded.user());
        assertEquals(350, loaded.bonus());
        assertFalse(loaded.verifyBeforeRetry());
        assertEquals(0, loaded.attempts());
        assertNull(loaded.lastAttemptAt());

        PendingBonus updated = loaded.withAttempt(true);
        reloaded.update(updated);

        PendingBonus afterUpdate = new FilePendingBonusRepository(dir.toString()).findAll().get(0);
        assertTrue(afterUpdate.verifyBeforeRetry());
        assertEquals(1, afterUpdate.attempts());
        assertNotNull(afterUpdate.lastAttemptAt());

        reloaded.remove("tx-1");
        assertEquals(0, new FilePendingBonusRepository(dir.toString()).count());
    }

    @Test
    void shouldKeepAllItemsUnderConcurrentEnqueueAndRemove() throws Exception {
        var repo = new FilePendingBonusRepository(dir.toString());
        ExecutorService ex = Executors.newFixedThreadPool(16);
        IntStream.range(0, 20).forEach(i -> ex.submit(() -> repo.enqueue(pending(i, i % 2 == 0))));
        ex.shutdown();
        assertTrue(ex.awaitTermination(30, TimeUnit.SECONDS));
        assertEquals(20, repo.count());

        ExecutorService rem = Executors.newFixedThreadPool(10);
        IntStream.range(0, 10).forEach(i -> rem.submit(() -> repo.remove("tx-" + i)));
        rem.shutdown();
        assertTrue(rem.awaitTermination(30, TimeUnit.SECONDS));
        assertEquals(10, repo.count());
    }
}
