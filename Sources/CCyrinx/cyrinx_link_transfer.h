/* The live link's stand-in for role election, association and message
 * transfer (docs/LIVE_LINK.md). Internal: included once, by cyrinx_link.c.
 *
 * This version is the stub the link's core is built and reviewed with: it
 * elects no role, opens no connection and refuses every send, so the link does
 * only what the session engine does (lifecycle and discovery), over the
 * selected bearer. The next change replaces it with the stand-in itself.
 *
 * What cyrinx_link.c calls here:
 *   conn_live, try_elect, conn_end        election and the connection's end
 *   apply_send, apply_cancel              the send and cancel commands
 *   handle_link_bytes, beacon_heard       a received control message
 *   handle_data_frame                     a received bulk frame of kind data
 *   data_first_sample, data_frame_done    the transmitter's events for a fragment
 *   link_message_done                     a CONNECT, ACCEPT or RECEIPT was rendered
 *   pump_message, holds_beacons           turn-taking for messages and beacons
 *   transfer_timers                       connection, receipt and reassembly deadlines
 */
#ifndef CYRINX_LINK_TRANSFER_H
#define CYRINX_LINK_TRANSFER_H

/* Empty unless cyrinx_link.c includes it: tools that parse every header in the
 * target on its own (the API inventory) must see nothing here. */
#ifdef CYRINX_LINK_TRANSFER_INCLUDED_BY_LINK

static bool conn_live(const cyrinx_link_t *link) {
    return link->conn.state == CYRINX_LINK_CONNECTION_ESTABLISHING ||
           link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE;
}

static void try_elect(cyrinx_link_t *link) {
    (void)link;
    /* Used by the stand-in; referenced here so the stub builds without warnings. */
    (void)splitmix;
    (void)emit_connection;
    (void)conn_live;
}

static void conn_end(cyrinx_link_t *link, uint32_t state, uint32_t reason) {
    (void)link;
    (void)state;
    (void)reason;
}

static void apply_send(cyrinx_link_t *link, command_t *cmd) {
    emit_reject(link, cmd->id, CYRINX_STATUS_ERR_STATE, CYRINX_LINK_REASON_NOT_CONNECTED);
}

static void apply_cancel(cyrinx_link_t *link, command_t *cmd) {
    emit_reject(link, cmd->id, CYRINX_STATUS_ERR_NOT_FOUND, CYRINX_LINK_REASON_UNKNOWN_TRANSFER);
}

static void handle_link_bytes(cyrinx_link_t *link, const uint8_t *body, size_t len) {
    (void)body;
    (void)len;
    link->stats.frames_ignored++;
    engine_control_received(link, NULL, 0, 0);
}

static void beacon_heard(cyrinx_link_t *link, const session_beacon_t *beacon) {
    (void)link;
    (void)beacon;
}

static void handle_data_frame(cyrinx_link_t *link, const uint8_t *p, uint64_t payload_bytes, uint32_t blocks,
                              uint64_t airtime_ticks) {
    (void)p;
    (void)payload_bytes;
    (void)blocks;
    (void)airtime_ticks;
    link->stats.frames_ignored++;
    channel_activity(link, 0);
    engine_control_received(link, NULL, 0, 0);
}

static void data_first_sample(cyrinx_link_t *link, uint32_t slot, uint64_t first) {
    (void)link;
    (void)slot;
    (void)first;
}

static void data_frame_done(cyrinx_link_t *link, uint32_t slot, bool ok, uint64_t first,
                            uint64_t rendered_end, uint64_t completed_end) {
    (void)link;
    (void)slot;
    (void)ok;
    (void)first;
    (void)rendered_end;
    (void)completed_end;
}

static void link_message_done(cyrinx_link_t *link, uint32_t link_type, bool ok) {
    (void)link;
    (void)link_type;
    (void)ok;
}

static bool pump_message(cyrinx_link_t *link) {
    (void)link;
    return false;
}

static bool holds_beacons(const cyrinx_link_t *link) {
    (void)link;
    return false;
}

static void transfer_timers(cyrinx_link_t *link) {
    (void)link;
}

#endif /* CYRINX_LINK_TRANSFER_INCLUDED_BY_LINK */
#endif /* CYRINX_LINK_TRANSFER_H */
