package br.ufrn.imd.imdtravel.dtos.clients;

import java.util.List;

import com.fasterxml.jackson.annotation.JsonIgnoreProperties;

/** Resposta de GET /points?user=. */
@JsonIgnoreProperties(ignoreUnknown = true)
public record PointsResponse(String user, long totalPoints, List<Entry> entries) {

    @JsonIgnoreProperties(ignoreUnknown = true)
    public record Entry(String cid, long bonus) {
    }

    public boolean containsCid(String cid) {
        return cid != null && entries != null
                && entries.stream().anyMatch(entry -> cid.equals(entry.cid()));
    }
}
