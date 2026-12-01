package br.ufrn.imd.imdtravel.client;

import java.net.ConnectException;
import java.net.http.HttpConnectTimeoutException;

/** Utilitários compartilhados pelos clientes HTTP para inspecionar causas de falha. */
final class ClientExceptions {

    private ClientExceptions() {
    }

    static boolean neverConnected(Throwable t) {
        return hasCause(t, ConnectException.class)
                || hasCause(t, HttpConnectTimeoutException.class);
    }

    static boolean hasCause(Throwable t, Class<? extends Throwable> type) {
        for (Throwable cur = t; cur != null; cur = cur.getCause()) {
            if (type.isInstance(cur)) {
                return true;
            }
        }
        return false;
    }
}
