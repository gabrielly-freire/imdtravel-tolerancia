package br.ufrn.imd.imdtravel.repositories;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.AtomicMoveNotSupportedException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.locks.ReentrantReadWriteLock;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Repository;

import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.ObjectMapper;

import br.ufrn.imd.imdtravel.models.PendingBonus;

/**
 * Grava bônus pendentes em JSON Lines dentro de SALES_DIR (volume nomeado),
 * usando escrita atômica via arquivo temporário + SYNC para sobreviver a reinícios.
 */
@Repository
public class FilePendingBonusRepository implements PendingBonusRepository {

    private static final String FILE_NAME = "pending-bonuses.jsonl";
    private static final String TMP_FILE_NAME = "pending-bonuses.jsonl.tmp";
    private static final TypeReference<Map<String, String>> MAP_TYPE = new TypeReference<>() { };

    private final ObjectMapper mapper = new ObjectMapper();
    private final ReentrantReadWriteLock lock = new ReentrantReadWriteLock();
    private final Path file;
    private final Path tmpFile;

    public FilePendingBonusRepository(@Value("${imdtravel.sales-dir:/data}") String salesDir) {
        Path dir = Path.of(salesDir);
        this.file = dir.resolve(FILE_NAME);
        this.tmpFile = dir.resolve(TMP_FILE_NAME);
    }

    @Override
    public void enqueue(PendingBonus item) {
        lock.writeLock().lock();
        try {
            List<PendingBonus> items = readUnlocked();
            boolean exists = items.stream()
                    .anyMatch(existing -> existing.transactionId().equals(item.transactionId()));
            if (exists) {
                return;
            }
            items.add(item);
            writeAllUnlocked(items);
        } finally {
            lock.writeLock().unlock();
        }
    }

    @Override
    public List<PendingBonus> findAll() {
        lock.readLock().lock();
        try {
            return List.copyOf(readUnlocked());
        } finally {
            lock.readLock().unlock();
        }
    }

    @Override
    public void update(PendingBonus item) {
        lock.writeLock().lock();
        try {
            List<PendingBonus> items = readUnlocked();
            boolean updated = false;
            for (int i = 0; i < items.size(); i++) {
                if (items.get(i).transactionId().equals(item.transactionId())) {
                    items.set(i, item);
                    updated = true;
                    break;
                }
            }
            if (updated) {
                writeAllUnlocked(items);
            }
        } finally {
            lock.writeLock().unlock();
        }
    }

    @Override
    public void remove(String transactionId) {
        lock.writeLock().lock();
        try {
            List<PendingBonus> items = readUnlocked();
            if (items.removeIf(item -> item.transactionId().equals(transactionId))) {
                writeAllUnlocked(items);
            }
        } finally {
            lock.writeLock().unlock();
        }
    }

    @Override
    public int count() {
        lock.readLock().lock();
        try {
            return readUnlocked().size();
        } finally {
            lock.readLock().unlock();
        }
    }

    private List<PendingBonus> readUnlocked() {
        if (!Files.exists(file)) {
            return new ArrayList<>();
        }
        try {
            List<PendingBonus> items = new ArrayList<>();
            for (String line : Files.readAllLines(file, StandardCharsets.UTF_8)) {
                if (line.isBlank()) {
                    continue;
                }
                Map<String, String> row = mapper.readValue(line, MAP_TYPE);
                String lastAttempt = row.get("lastAttemptAt");
                items.add(new PendingBonus(
                        row.get("correlationId"),
                        row.get("transactionId"),
                        row.get("user"),
                        Integer.parseInt(row.get("bonus")),
                        Boolean.parseBoolean(row.get("verifyBeforeRetry")),
                        Integer.parseInt(row.get("attempts")),
                        Instant.parse(row.get("createdAt")),
                        (lastAttempt == null || lastAttempt.isBlank()) ? null : Instant.parse(lastAttempt)));
            }
            return items;
        } catch (IOException e) {
            throw new UncheckedIOException("falha ao ler os bônus pendentes", e);
        }
    }

    private void writeAllUnlocked(List<PendingBonus> items) {
        try {
            Files.createDirectories(file.getParent());
            StringBuilder content = new StringBuilder();
            for (PendingBonus item : items) {
                Map<String, String> row = new LinkedHashMap<>();
                row.put("correlationId", item.correlationId());
                row.put("transactionId", item.transactionId());
                row.put("user", item.user());
                row.put("bonus", Integer.toString(item.bonus()));
                row.put("verifyBeforeRetry", Boolean.toString(item.verifyBeforeRetry()));
                row.put("attempts", Integer.toString(item.attempts()));
                row.put("createdAt", item.createdAt().toString());
                if (item.lastAttemptAt() != null) {
                    row.put("lastAttemptAt", item.lastAttemptAt().toString());
                }
                content.append(mapper.writeValueAsString(row)).append(System.lineSeparator());
            }
            Files.writeString(tmpFile, content.toString(), StandardCharsets.UTF_8,
                    StandardOpenOption.CREATE, StandardOpenOption.TRUNCATE_EXISTING,
                    StandardOpenOption.WRITE, StandardOpenOption.SYNC);
            try {
                Files.move(tmpFile, file, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
            } catch (AtomicMoveNotSupportedException e) {
                Files.move(tmpFile, file, StandardCopyOption.REPLACE_EXISTING);
            }
        } catch (IOException e) {
            throw new UncheckedIOException("falha ao gravar os bônus pendentes", e);
        }
    }
}
