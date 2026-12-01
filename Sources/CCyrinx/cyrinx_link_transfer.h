/* The live link's stand-in for role election, association and message
 * transfer (docs/LIVE_LINK.md). Internal: included once, by cyrinx_link.c.
 *
 * This version is the stub the link's core is built and reviewed with: it
 * elects no role, opens no connection and refuses every send, so the link does
 * only what the session engine does (lifecycle and discovery), over the
 * selected bearer. The next change replaces it with the stand-in itself, whose
 * header lists what cyrinx_link.c calls here.
 */
#ifndef CYRINX_LINK_TRANSFER_H
#define CYRINX_LINK_TRANSFER_H

/* Empty unless cyrinx_link.c includes it (the API inventory parses headers alone). */
#ifdef CYRINX_LINK_TRANSFER_INCLUDED_BY_LINK

static bool conn_live(const cyrinx_link_t *link) {
    return link->conn.state == CYRINX_LINK_CONNECTION_ESTABLISHING ||
           link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE;
}

static void try_elect(cyrinx_link_t *link) {
    /* Used by the stand-in; referenced here so the stub builds without warnings. */
    (void)splitmix;
    (void)emit_connection;
    (void)conn_live;
}

static void conn_end(cyrinx_link_t *link, uint32_t state, uint32_t reason) {}

static void apply_send(cyrinx_link_t *link, command_t *cmd) {
    emit_reject(link, cmd->id, CYRINX_STATUS_ERR_STATE, CYRINX_LINK_REASON_NOT_CONNECTED);
}

static void apply_cancel(cyrinx_link_t *link, command_t *cmd) {
    emit_reject(link, cmd->id, CYRINX_STATUS_ERR_NOT_FOUND, CYRINX_LINK_REASON_UNKNOWN_TRANSFER);
}

static void handle_link_bytes(cyrinx_link_t *link, const uint8_t *body, size_t len) {
    link->stats.frames_ignored++;
    engine_control_received(link, NULL, 0, 0);
}

static void beacon_heard(cyrinx_link_t *link, const session_beacon_t *beacon) {}

static void handle_data_frame(cyrinx_link_t *link, const uint8_t *p, uint64_t payload_bytes, uint32_t blocks,
                              uint64_t airtime_ticks) {
    link->stats.frames_ignored++;
    channel_activity(link, 0);
    engine_control_received(link, NULL, 0, 0);
}

static void data_first_sample(cyrinx_link_t *link, uint32_t slot, uint64_t first) {}

static void data_frame_done(cyrinx_link_t *link, uint32_t slot, bool ok, uint64_t first,
                            uint64_t rendered_end, uint64_t completed_end) {}

static void link_message_done(cyrinx_link_t *link, uint32_t link_type, bool ok) {}

static bool pump_message(cyrinx_link_t *link) {
    return false;
}

static bool holds_beacons(const cyrinx_link_t *link) {
    return false;
}

static void transfer_timers(cyrinx_link_t *link) {}

#endif /* CYRINX_LINK_TRANSFER_INCLUDED_BY_LINK */
#endif /* CYRINX_LINK_TRANSFER_H */
