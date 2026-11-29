package br.ufrn.imd.imdtravel.client;

import br.ufrn.imd.imdtravel.dtos.clients.BonusResponse;
import br.ufrn.imd.imdtravel.dtos.clients.PointsResponse;

/** Chamada 4 ao Fidelity e consulta de reconciliação. */
public interface FidelityClient {

    /** POST /bonus { user, bonus } */
    BonusResponse bonus(String user, int bonus);

    /** GET /points?user= */
    PointsResponse getPoints(String user);
}
