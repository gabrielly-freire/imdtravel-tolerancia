package br.ufrn.imd.imdtravel.repositories;

import java.util.List;

import br.ufrn.imd.imdtravel.models.PendingBonus;

public interface PendingBonusRepository {

    void enqueue(PendingBonus item);

    List<PendingBonus> findAll();

    void update(PendingBonus item);

    void remove(String transactionId);

    int count();
}
