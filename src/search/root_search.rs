use crate::{
    EngineEvent, GameState,
    position::{
        DrawReason::Stalemate,
        Position,
        PositionStatus::{Checkmate, Draw, Ongoing},
    },
    search::{
        DRAW, MATE, MAX_PLY,
        negamax::negamax,
        ordermoves::ordermoves,
        search_types::{
            SearchContext,
            SearchType::{FullSearch, Scout},
        },
    },
    transposition::{Bound, TTEntry},
    types::Move,
};

#[derive(Copy, Clone, Debug)]
pub struct RootSearch {
    pub score: i32,
    pub pv: [Option<Move>; MAX_PLY as usize],
}

pub fn root_search(
    gs: &mut GameState,
    depth: u32,
    ctx: &mut SearchContext,
    line: Option<RootSearch>,
    mut callback: Option<&mut dyn FnMut(EngineEvent)>,
) -> RootSearch {
    let mut alpha = -MATE;
    let mut beta = MATE;
    let org_alpha = alpha;
    ctx.search_stats.search_counters.nodes += 1;

    if let Some(entry) = ctx.tt.probe(gs.zobrist, 0, Some(depth)) {
        match entry.bound {
            Bound::Exact => {}
            Bound::Lower => {
                alpha = alpha.max(entry.score);
            }
            Bound::Upper => {
                beta = beta.min(entry.score);
            }
        }
    }

    let position = Position::analyse(gs);
    let mut legal = position.legal_moves.expect("No legal lines");

    if legal.is_empty() {
        match position.status {
            Checkmate => {
                ctx.tt.store(
                    gs.zobrist,
                    0,
                    TTEntry {
                        key: gs.zobrist,
                        depth,
                        score: -MATE,
                        best_move: None,
                        bound: Bound::Exact,
                    },
                );
                return RootSearch {
                    score: -MATE,
                    pv: [None; MAX_PLY as usize],
                };
            }
            Draw(Stalemate) => {
                ctx.tt.store(
                    gs.zobrist,
                    0,
                    TTEntry {
                        key: gs.zobrist,
                        depth,
                        score: DRAW,
                        best_move: None,
                        bound: Bound::Exact,
                    },
                );
                return RootSearch {
                    score: DRAW,
                    pv: [None; MAX_PLY as usize],
                };
            }
            Draw(_) | Ongoing => {}
        }
    }

    let tt_best_move = ctx
        .tt
        .probe(gs.zobrist, 0, None)
        .and_then(|entry| entry.best_move);
    let pv_best_move = line.and_then(|line| line.pv.first().copied()).flatten();

    ordermoves(
        &mut legal,
        gs.turn,
        tt_best_move,
        pv_best_move,
        ctx.history_heuristics,
    );

    let total_moves = legal.len();
    ctx.search_stats.search_counters.available_moves += total_moves as u64;

    let mut searched_quiets = vec![];

    let mut search_result = RootSearch {
        score: -MATE,
        pv: [None; MAX_PLY as usize],
    };

    for (i, &m) in legal.iter().enumerate() {
        if ctx.should_stop() {
            ctx.stopped = true;
            return search_result;
        }
        if depth >= 10 {
            callback.as_mut().and_then(|callback| {
                callback(EngineEvent::CurrentMove {
                    depth,
                    move_: m,
                    number: i + 1,
                });
                Some(())
            });
        }
        let undo = gs.make_move(m);
        let pv = line.map(|l| l.pv);
        let pv = pv.as_ref().map(|p| p.as_slice());
        if i > 0 && depth > 2 {
            let reduction = if depth >= 8 && i >= 8 && m.captured.is_none() {
                2
            } else if depth >= 4 && i >= 6 && m.captured.is_none() {
                1
            } else {
                0
            };
            let result = negamax(
                gs,
                depth - 1 - reduction,
                1,
                -alpha - 1,
                -alpha,
                pv,
                pv_best_move.is_some_and(|bm| bm == m),
                Scout,
                ctx,
            );

            if reduction > 0 {
                ctx.search_stats.search_counters.reduced_searches += 1;
            }

            if -result.score <= alpha {
                if reduction > 0 {
                    ctx.search_stats.search_counters.reduced_fail_low += 1;
                }
                gs.unmake_move(undo);
                continue;
            }

            if reduction > 0 {
                ctx.search_stats.search_counters.reduced_fail_high += 1;
                let result = negamax(
                    gs,
                    depth - 1,
                    1,
                    -alpha - 1,
                    -alpha,
                    pv,
                    pv_best_move.is_some_and(|bm| bm == m),
                    Scout,
                    ctx,
                );

                if -result.score <= alpha {
                    ctx.search_stats.search_counters.verified_fail_low += 1;
                    gs.unmake_move(undo);
                    continue;
                }

                ctx.search_stats.search_counters.verified_fail_high += 1;
            }
        }
        let mut result = negamax(
            gs,
            depth - 1,
            1,
            -beta,
            -alpha,
            pv,
            pv_best_move.is_some_and(|bm| bm == m),
            FullSearch,
            ctx,
        );
        gs.unmake_move(undo);

        if ctx.stopped {
            return search_result;
        }

        result.score = -result.score;

        if result.score > search_result.score {
            search_result.score = result.score;
            ctx.pv_table.table[0][0] = Some(m);
            ctx.pv_table.length[0] = ctx.pv_table.length[1] + 1;
            for i in 1..ctx.pv_table.length[0] {
                ctx.pv_table.table[0][i as usize] = ctx.pv_table.table[1][i as usize];
            }
        }
        alpha = alpha.max(search_result.score);
        ctx.search_stats.search_counters.examined_moves += 1;
        if alpha >= beta {
            if i == 0 {
                ctx.search_stats.search_counters.first_move_cutoffs += 1;
            }
            if m.captured.is_none() {
                ctx.history_heuristics
                    .reward(gs.turn.opponent(), &m, depth as u16);

                for m in searched_quiets {
                    ctx.history_heuristics
                        .penalize(gs.turn.opponent(), &m, depth as u16);
                }
            }
            ctx.search_stats.search_counters.cutoffs += 1;
            break;
        }
        if m.captured.is_none() {
            searched_quiets.push(m);
        }
    }

    ctx.tt.store(
        gs.zobrist,
        0,
        TTEntry {
            key: gs.zobrist,
            depth,
            score: search_result.score,
            best_move: search_result.pv[0],
            bound: if search_result.score >= beta {
                Bound::Lower
            } else if search_result.score <= org_alpha {
                Bound::Upper
            } else {
                Bound::Exact
            },
        },
    );

    search_result
}
