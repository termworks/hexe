const std = @import("std");
const posix = std.posix;
const compat = @import("compat.zig");
const build_options = @import("build_options");
const log = std.log.scoped(.wire);

// ─────────────────────────────────────────────────────────────────────────────
// Protocol limits
// ─────────────────────────────────────────────────────────────────────────────

/// Maximum payload size for control messages and VT frames (4MB).
/// Prevents denial-of-service via oversized allocations.
pub const MAX_PAYLOAD_LEN: usize = @import("constants.zig").Sizes.max_payload_len;

/// Current protocol version. Increment when making breaking changes.
/// Sent as second byte after handshake byte.
/// Version 4 adds a per-input-frame (epoch, seq) prefix on the mux→pod payload
/// for exactly-once input delivery across a VT reconnect (dedup at the pod).
/// An older pod would misread that 16-byte prefix as literal input, so the
/// version gate below rejects a v3 pod when a v4 SES dials it.
pub const PROTOCOL_VERSION: u8 = 4;

/// Minimum supported protocol version.
/// Version 2 adds password-mode VT frames; accepting older frontends would
/// silently disable POD-side backlog/observer privacy guarantees.
/// Version 4 changes the mux→pod input payload framing (see above), so a mixed
/// v3/v4 deployment cannot interoperate — MIN tracks CURRENT, matching existing
/// policy (pods from an older binary are unreachable after an upgrade until
/// restarted).
pub const MIN_PROTOCOL_VERSION: u8 = 4;
pub const RUNTIME_EPOCH = build_options.runtime_epoch;
pub const SERVER_HELLO_MAGIC = "HEXEHEL1";

/// Check if a client protocol version is supported.
pub fn isProtocolVersionSupported(version: u8) bool {
    return version >= MIN_PROTOCOL_VERSION and version <= PROTOCOL_VERSION;
}

/// Check if a client protocol version is deprecated (supported but old).
pub fn isProtocolVersionDeprecated(version: u8) bool {
    return version >= MIN_PROTOCOL_VERSION and version < PROTOCOL_VERSION;
}

// ─────────────────────────────────────────────────────────────────────────────
// Handshake bytes — first byte sent on a new connection to identify channel type.
// Second byte is always PROTOCOL_VERSION.
// ─────────────────────────────────────────────────────────────────────────────

/// Sent by a frontend to SES to open the control channel (①).
pub const SES_HANDSHAKE_FRONTEND_CTL: u8 = 0x01;
/// Sent by a frontend to SES to open the VT data channel (②).
pub const SES_HANDSHAKE_FRONTEND_VT: u8 = 0x02;
/// Legacy alias kept while terminal mux call sites are being rewritten.
pub const SES_HANDSHAKE_MUX_CTL: u8 = SES_HANDSHAKE_FRONTEND_CTL;
/// Legacy alias kept while terminal mux call sites are being rewritten.
pub const SES_HANDSHAKE_MUX_VT: u8 = SES_HANDSHAKE_FRONTEND_VT;
/// Sent by POD to SES to open the pod control uplink (④).
/// Followed by 16 raw bytes of UUID (binary, not hex).
pub const SES_HANDSHAKE_POD_CTL: u8 = 0x03;

/// Sent by CLI tool to SES for one-shot requests (focus_move, exit_intent, float).
pub const SES_HANDSHAKE_CLI: u8 = 0x04;
/// Sent by CLI tool to SES to stream raw pod_protocol observer frames for a pane UUID.
pub const SES_HANDSHAKE_CLI_OBSERVE: u8 = 0x05;

/// Sent by SES to POD to open the VT data channel (③).
pub const POD_HANDSHAKE_SES_VT: u8 = 0x01;
/// Sent by SHP to POD to open the shell control channel (⑤).
pub const POD_HANDSHAKE_SHP_CTL: u8 = 0x02;
/// Sent by CLI tools (pod send/attach) for auxiliary input (no backlog, no replace).
pub const POD_HANDSHAKE_AUX_INPUT: u8 = 0x03;
/// Sent by CLI tools for auxiliary output tap (observe-only, no replace).
pub const POD_HANDSHAKE_AUX_OBSERVER: u8 = 0x04;
/// Sent by a CLI tool or frontend to POD to manage who may watch this pane (⑥).
/// Followed by one `PodShareCmd` byte; the pod answers with `PodShareStatus`.
///
/// This is on the pod socket rather than the session API because it is about
/// the pod's own observer list, and because it has to work when the thing that
/// opened those observers has stopped answering. A kill switch routed through
/// the process it kills is not a kill switch.
pub const POD_HANDSHAKE_AUX_CONTROL: u8 = 0x05;

/// Read a pane's text back. Followed by a `PodReadRequest`; the pod answers
/// with a `PodReadReply` and then `text_len` bytes.
///
/// On the pod for the same reason input is: the pod owns the pty and holds the
/// scrollback ring, so it can answer whether or not a frontend is attached. A
/// read routed through the frontend could not see a detached session at all,
/// which is exactly where reading back what a long job printed is most useful.
///
/// The pod keeps raw bytes rather than a parsed screen, so it builds a VT from
/// the ring only when a read arrives and throws it away afterwards. That keeps
/// the cost off the output path entirely -- the pod must never be slowed down
/// draining the pty.
pub const POD_HANDSHAKE_AUX_READ: u8 = 0x06;
pub const POD_HANDSHAKE_AUX_READ_V2: u8 = 0x07;

pub const PodReadMode = enum(u8) {
    /// The last `count` rows that have anything on them.
    lines = 1,
    /// The output of the last `count` commands. Needs OSC 133 marks.
    commands = 2,
};

pub const PodReadModeV2 = enum(u8) {
    lines = 1,
    commands = 2,
    viewport = 3,
    all = 4,
    range = 5,
    prompts = 6,
    current_prompt = 7,
    meta = 8,
};

pub const PodReadFlag = struct {
    pub const truncated: u8 = 1 << 0;
    pub const alt_screen: u8 = 1 << 1;
    pub const command_running: u8 = 1 << 2;
    pub const has_marks: u8 = 1 << 3;
    pub const has_exit_code: u8 = 1 << 4;
    pub const password_mode: u8 = 1 << 5;
};

pub const PodReadRequestV2 = extern struct {
    mode: u8 align(1),
    format: u8 align(1) = 0,
    _pad: u16 align(1) = 0,
    count: u32 align(1) = 0,
    offset: u32 align(1) = 0,
    range_start: i32 align(1) = 0,
    range_end: i32 align(1) = 0,

    pub fn readMode(self: PodReadRequestV2) ?PodReadModeV2 {
        return std.enums.fromInt(PodReadModeV2, self.mode);
    }

    pub fn readFormat(self: PodReadRequestV2) ?PodReadFormat {
        return std.enums.fromInt(PodReadFormat, @as(u4, @truncate(self.format)));
    }
};

pub const PodReadReplyV2 = extern struct {
    outcome: u8 align(1) = 0,
    flags: u8 align(1) = 0,
    status: u8 align(1) = 0,
    _pad: u8 align(1) = 0,
    cols: u16 align(1) = 0,
    rows: u16 align(1) = 0,
    cursor_x: u16 align(1) = 0,
    cursor_y: u16 align(1) = 0,
    total_rows: u32 align(1) = 0,
    prompt_seq: u32 align(1) = 0,
    command_end_seq: u32 align(1) = 0,
    last_exit_code: i32 align(1) = 0,
    text_len: u32 align(1) = 0,

    pub fn hasFlag(self: PodReadReplyV2, bit: u8) bool {
        return (self.flags & bit) != 0;
    }
};

pub const PodReadFormat = enum(u4) {
    plain = 0,
    vt = 1,
    html = 2,
};

pub const PodReadRequest = extern struct {
    /// Low nibble: PodReadMode. High nibble: PodReadFormat (0=plain, 1=vt, 2=html).
    mode: u8 align(1),
    count: u32 align(1),

    pub fn init(mode: PodReadMode, format: PodReadFormat, count: u32) PodReadRequest {
        return .{
            .mode = (@as(u8, @intFromEnum(format)) << 4) | (@intFromEnum(mode) & 0x0f),
            .count = count,
        };
    }

    pub fn readMode(self: PodReadRequest) ?PodReadMode {
        return std.enums.fromInt(PodReadMode, self.mode & 0x0f);
    }

    pub fn readFormat(self: PodReadRequest) ?PodReadFormat {
        return std.enums.fromInt(PodReadFormat, @as(u4, @truncate(self.mode >> 4)));
    }
};

pub const PodReadOutcome = enum(u8) {
    ok = 0,
    /// The pane has no OSC 133 marks, so "the last command" is not a question
    /// its screen can answer. Distinct from an empty answer so the caller can
    /// say to use `-n` or turn on shell integration.
    no_marks = 1,
    /// The pod could not build a screen from its ring.
    unreadable = 2,
};

pub const PodReadReply = extern struct {
    outcome: u8 align(1),
    /// Whether the ring had already dropped its oldest bytes, so the answer may
    /// begin mid-history. Said rather than hidden: a truncated read that looks
    /// complete is worse than one that admits it.
    truncated: u8 align(1),
    text_len: u32 align(1),
};

pub const PodShareCmd = enum(u8) {
    /// Report the current state without changing it.
    query = 0,
    /// Permit observers again. Does not reconnect anyone; they must come back.
    allow = 1,
    /// Disconnect every observer and refuse new ones until `allow`.
    block = 2,
    _,
};

/// The pod's answer on the control channel: who is watching, and whether new
/// observers are being refused.
pub const PodShareStatus = extern struct {
    observers: u16 align(1),
    blocked: u8 align(1),
    _reserved: u8 align(1) = 0,
};

// ─────────────────────────────────────────────────────────────────────────────
// Control message types — carried inside ControlHeader on channels ①④⑤.
// ─────────────────────────────────────────────────────────────────────────────

pub const MsgType = enum(u16) {
    // Channel ① — frontend ↔ SES control
    register = 0x0100,
    registered = 0x0101,
    create_pane = 0x0102,
    pane_created = 0x0103,
    destroy_pane = 0x0104,
    detach = 0x0105,
    reattach = 0x0106,
    session_state = 0x0107,
    notify = 0x0109,
    pop_confirm = 0x010A,
    pop_choose = 0x010B,
    pop_response = 0x010C,
    disconnect = 0x010D,
    orphan_pane = 0x010F,
    list_orphaned = 0x0110,
    adopt_pane = 0x0111,
    kill_pane = 0x0112,
    set_sticky = 0x0113,
    find_sticky = 0x0114,
    pane_info = 0x0115,
    update_pane_aux = 0x0116,
    update_pane_name = 0x0117,
    update_pane_shell = 0x0118,
    get_pane_cwd = 0x0119,
    list_sessions = 0x011A,
    ping = 0x011B,
    pong = 0x011C,
    ok = 0x011D,
    @"error" = 0x011E,
    pane_found = 0x011F,
    pane_not_found = 0x0120,
    orphaned_panes = 0x0121,
    sessions_list = 0x0122,
    session_reattached = 0x0123,
    session_detached = 0x0124,
    send_keys = 0x0125,
    broadcast_notify = 0x0126,
    targeted_notify = 0x0127,
    status = 0x0128,
    focus_move = 0x0129,
    exit_intent = 0x012A,
    exit_intent_result = 0x012B,
    float_request = 0x012C,
    float_created = 0x012D,
    float_result = 0x012E,
    pane_exited = 0x012F,
    replay_backlogs = 0x0130, // frontend tells SES it's ready for backlog replay
    kill_session = 0x0131, // CLI → SES: kill a detached session
    clear_sessions = 0x0132, // CLI → SES: kill all detached sessions
    clear_orphaned_panes = 0x0133, // CLI → SES: kill all orphaned/sticky panes
    get_layout = 0x0134, // CLI → SES: get layout export JSON for layout save
    apply_layout = 0x0135, // CLI → SES → terminal frontend: apply saved layout tree
    get_session_state = 0x0136, // CLI → SES: export detached session to JSON
    session_stolen = 0x0137, // SES → MUX: this session was attached elsewhere
    session_add_tab = 0x0138,
    session_remove_tab = 0x0139,
    session_sync_float = 0x013A,
    session_remove_float = 0x013B,
    session_split_pane = 0x013D,
    // 0x013E (session_close_split_pane) reserved — removed 2026-05;
    // live split close is represented by kill_pane, dead pane cleanup by SES.
    session_replace_split_pane = 0x013F,
    session_set_split_ratio = 0x0140,
    session_rename_tab = 0x0141, // MUX → SES: rename a tab in the canonical snapshot
    kill_target = 0x0142, // CLI → SES: kill a session (detached or attached) or a single pane/float by name/uuid prefix
    update_pane_palette = 0x0143, // MUX → SES: park a pane's palette namespaces as session metadata
    get_pane_palette = 0x0144, // MUX → SES: fetch them back when attaching
    set_name_pool = 0x0145, // MUX → SES: the vocabulary panes are named from
    resolve_pane_target = 0x0146, // CLI → SES: (session?, pane name | uuid prefix) → one pane uuid
    detach_session = 0x0147, // CLI → SES: detach an attached session by name/uuid prefix (or sole/env session)
    pane_read = 0x0148, // CLI → SES → POD: proxy POD_HANDSHAKE_AUX_READ_V2
    pane_send = 0x0149, // CLI → SES → POD: proxy POD_HANDSHAKE_AUX_INPUT
    session_move_tab = 0x014A, // MUX → SES: reorder a tab in the canonical snapshot

    // Channel ④ — POD → SES control
    cwd_changed = 0x0400,
    fg_changed = 0x0401,
    shell_event = 0x0402,
    // 0x0403 (title_changed) reserved — removed 2026-04, never implemented.
    bell = 0x0404,
    exited = 0x0405,
    // 0x0406 (query_state) reserved — removed 2026-04, never implemented.
    // 0x0407 (pod_register) reserved — removed 2026-04, POD registration
    // happens via the initial handshake instead.
    observers_changed = 0x0408,

    // Channel ⑤ — SHP → POD control
    shp_shell_event = 0x0500,
    // 0x0501/0x0502 (shp_prompt_req/resp) reserved — removed 2026-04,
    // shell prompt metadata flows through shell_event instead.

    _,
};

// ─────────────────────────────────────────────────────────────────────────────
// Headers
// ─────────────────────────────────────────────────────────────────────────────

/// 10-byte control message header (all control channels).
///
/// `request_id == 0` means an unsolicited async event or a legacy-style
/// fire-and-forget command. Non-zero request ids are reserved for request /
/// response matching so future web/syslink clients can safely overlap multiple
/// frontend actions without sync readers stealing each other's responses.
pub const ControlHeader = extern struct {
    msg_type: u16 align(1),
    request_id: u32 align(1) = 0,
    payload_len: u32 align(1),
};

/// 7-byte multiplexed VT header (channel ②: MUX↔SES, many panes on one fd).
pub const MuxVtHeader = extern struct {
    pane_id: u16 align(1),
    frame_type: u8 align(1),
    len: u32 align(1),
};

// ─────────────────────────────────────────────────────────────────────────────
// Channel ① payloads — frontend ↔ SES control
// ─────────────────────────────────────────────────────────────────────────────

pub const FrontendKind = enum(u8) {
    terminal = 1,
    web = 2,
    desktop = 3,
};

pub const FrontendTransportKind = enum(u8) {
    local_ipc = 1,
    preconnected = 3,
};

pub const FrontendCapabilityFlag = struct {
    pub const interactive_input: u32 = 1 << 0;
    pub const cell_render: u32 = 1 << 1;
    pub const pixel_render: u32 = 1 << 2;
    pub const mouse: u32 = 1 << 3;
    pub const clipboard: u32 = 1 << 4;
    pub const desktop_notify: u32 = 1 << 5;
    pub const reconnect: u32 = 1 << 6;
    pub const remote_transport: u32 = 1 << 7;
    pub const ext_osc_44200: u32 = 1 << 8;
    pub const ext_osc_44205: u32 = 1 << 9;
    pub const ext_osc_44300: u32 = 1 << 10;
    pub const ext_osc_44600: u32 = 1 << 11;
    pub const ext_osc_44104: u32 = 1 << 12;
    pub const ext_osc_44500: u32 = 1 << 13;
};

/// Register: session_id[32] + keepalive(u8) + frontend_kind(u8) +
/// transport_kind(u8) + capability_flags(u32) + name_len(u16) + base_root_len(u16)
/// + frontend_pid(i32)
/// Followed by: name bytes, then base_root bytes.
///
/// `frontend_pid` lets SES read the registering frontend's environment from
/// `/proc/<pid>/environ` and use it as the base environment for every pane this
/// session spawns. Without it SES falls back to its own environ — which is
/// whatever shell happened to start the daemon, possibly days and several
/// projects ago, so panes came up with a foreign PATH and a foreign direnv. A
/// session is the unit that owns an environment; tabs, splits and floats
/// inherit it from there.
///
/// The pid travels instead of the environment itself because reading it from
/// `/proc` keeps the session's environment in one place rather than copying it
/// into every message. Size is not the reason: an earlier comment here claimed
/// a 64KiB CTL payload ceiling, and there is none -- `constants.zig`
/// `max_payload_len` is 4 MiB, against a measured nix+direnv environment of
/// 13 KB. It is meaningful
/// only for same-host transports; remote frontends send 0 and keep the
/// fallback. `/proc/<pid>/environ` is readable only within the same uid, and
/// the SES socket is already uid-scoped, so a client cannot reach an
/// environment it could not read directly.
pub const FrontendRegister = extern struct {
    session_id: [32]u8 align(1),
    keepalive: u8 align(1),
    frontend_kind: u8 align(1),
    transport_kind: u8 align(1),
    capability_flags: u32 align(1),
    name_len: u16 align(1),
    base_root_len: u16 align(1),
    frontend_pid: i32 align(1) = 0,
};
pub const Register = FrontendRegister;

/// Registered (response to Register).
/// Trailing data: resolved session_name (may differ from requested if collision).
pub const FrontendRegistered = extern struct {
    name_len: u16 align(1) = 0,
};
pub const Registered = FrontendRegistered;

/// Internal marker env entry understood by SES on `create_pane`.
///
/// A float's `add_path` directories ride along in the normal env list as
/// `HEXE_PATH_PREPEND=/a:/b` instead of getting their own CreatePane field:
/// only SES knows the base environment the pane will actually spawn with
/// (the parent pane's environ for `inherit_env`, else its own), so PATH has
/// to be composed there. SES consumes and strips these entries — they never
/// reach the pane's process.
pub const path_prepend_env_key = "HEXE_PATH_PREPEND";

/// CreatePane: lengths of variable fields.
/// Followed by: shell bytes, cwd bytes, sticky_pwd bytes, isolation_profile bytes,
/// optionally inherit_env_parent_uuid bytes (32 bytes when inherit_env_parent_uuid_len > 0),
/// then env_count entries each prefixed with u16 len.
pub const CreatePane = extern struct {
    shell_len: u16 align(1),
    cwd_len: u16 align(1),
    sticky_key: u8 align(1),
    sticky_pwd_len: u16 align(1),
    isolation_profile_len: u8 align(1),
    inherit_env_parent_uuid_len: u8 align(1) = 0,
    env_count: u16 align(1) = 0,
};

/// PaneCreated (response to CreatePane).
/// Followed by: socket_path bytes (socket_path_len).
pub const PaneCreated = extern struct {
    uuid: [32]u8 align(1),
    pid: i32 align(1),
    pane_id: u16 align(1),
    socket_path_len: u16 align(1),
};

/// DestroyPane / KillPane / OrphanPane. No trailing data.
pub const PaneUuid = extern struct {
    uuid: [32]u8 align(1),
};

/// Detach: session_id only. SES detaches using its own canonical session snapshot.
pub const Detach = extern struct {
    session_id: [32]u8 align(1),
};

/// Reattach: prefix of session_id to match.
/// Followed by: session_id bytes (id_len).
pub const Reattach = extern struct {
    id_len: u16 align(1),
};

/// SessionReattached response.
/// Followed by: canonical session snapshot bytes (state_len), then pane_count * 32 bytes of UUIDs.
pub const SessionReattached = extern struct {
    state_len: u32 align(1),
    pane_count: u16 align(1),
};

/// Disconnect mode for a frontend that is still able to notify SES before its
/// control fd closes.
pub const DisconnectMode = enum(u8) {
    shutdown = 0,
    crash = 1,
};

/// Structured disconnect reason. This is advisory metadata for logs/policy; the
/// authoritative lifecycle action remains `DisconnectMode`.
pub const DisconnectReason = enum(u8) {
    unspecified = 0,
    user_exit = 1,
    explicit_detach = 2,
    host_closed = 3,
    transport_lost = 4,
    frontend_io_error = 5,
};

/// Disconnect.
pub const Disconnect = extern struct {
    mode: u8 align(1), // DisconnectMode
    preserve_sticky: u8 align(1),
    reason: u8 align(1), // DisconnectReason
};

/// SessionAddTab: add a new tab with a single split pane to the canonical snapshot.
/// Followed by: tab name bytes (name_len).
pub const SessionAddTab = extern struct {
    tab_uuid: [32]u8 align(1),
    pane_uuid: [32]u8 align(1),
    tab_index: u16 align(1),
    name_len: u16 align(1),
};

/// SessionRemoveTab: remove a tab from the canonical snapshot.
pub const SessionRemoveTab = extern struct {
    tab_uuid: [32]u8 align(1),
    active_tab: u16 align(1),
    has_active_tab: u8 align(1),
};

/// SessionSyncFloat: upsert a float record in the canonical snapshot.
pub const SessionSyncFloat = extern struct {
    pane_uuid: [32]u8 align(1),
    active_tab: u16 align(1),
    parent_tab: u16 align(1),
    tab_visible: u64 align(1),
    has_active_tab: u8 align(1),
    has_parent_tab: u8 align(1),
    visible: u8 align(1),
    sticky: u8 align(1),
    is_pwd: u8 align(1),
    float_key: u8 align(1),
    width_pct: u8 align(1),
    height_pct: u8 align(1),
    pos_x_pct: u8 align(1),
    pos_y_pct: u8 align(1),
    pad_x: u8 align(1),
    pad_y: u8 align(1),
    active: u8 align(1),
    /// The family this float belongs to: its parent's uuid, and which chip it
    /// is. `has_parent_float` is 0 for a top-level float, whose
    /// `parent_float` bytes are then meaningless rather than a uuid of zeros.
    parent_float: [32]u8 align(1) = @splat(0),
    has_parent_float: u8 align(1) = 0,
    family_index: u8 align(1) = 0,
};

/// SessionRemoveFloat: remove a float record from the canonical snapshot.
pub const SessionRemoveFloat = extern struct {
    pane_uuid: [32]u8 align(1),
};

/// SessionSplitPane: split one canonical split pane into a 50/50 split.
pub const SessionSplitPane = extern struct {
    tab_uuid: [32]u8 align(1),
    source_pane_uuid: [32]u8 align(1),
    new_pane_uuid: [32]u8 align(1),
    focused_pane_uuid: [32]u8 align(1),
    active_tab: u16 align(1),
    dir: u8 align(1),
    has_focused_pane: u8 align(1),
};

/// SessionReplaceSplitPane: replace one split pane UUID in the canonical split tree.
pub const SessionReplaceSplitPane = extern struct {
    tab_uuid: [32]u8 align(1),
    old_pane_uuid: [32]u8 align(1),
    new_pane_uuid: [32]u8 align(1),
    focused_pane_uuid: [32]u8 align(1),
    active_tab: u16 align(1),
    has_focused_pane: u8 align(1),
};

/// SessionSetSplitRatio: update one split divider by child anchor panes.
pub const SessionSetSplitRatio = extern struct {
    tab_uuid: [32]u8 align(1),
    first_anchor_uuid: [32]u8 align(1),
    second_anchor_uuid: [32]u8 align(1),
    active_tab: u16 align(1),
    ratio: f32 align(1),
};

/// Notify: message for the owning MUX.
/// Followed by: message bytes (msg_len).
pub const Notify = extern struct {
    msg_len: u16 align(1),
};

/// TargetedNotify: notification targeted at a specific UUID.
/// Followed by: message bytes (msg_len).
pub const TargetedNotify = extern struct {
    uuid: [32]u8 align(1),
    timeout_ms: i32 align(1), // 0 = use default duration
    msg_len: u16 align(1),
};

/// SendKeys: input to send to a pane.
/// uuid all-zeros = broadcast to all panes.
/// Followed by: key data bytes (data_len).
pub const PaneReadProxy = extern struct {
    uuid: [32]u8 align(1),
    req: PodReadRequestV2 align(1),
};

pub const PaneSendProxy = extern struct {
    uuid: [32]u8 align(1),
    data_len: u32 align(1),
};

pub const SendKeys = extern struct {
    uuid: [32]u8 align(1),
    data_len: u16 align(1),
};

/// SetSticky: mark a pane as sticky for a pwd+key.
/// Followed by: pwd bytes (pwd_len).
pub const SetSticky = extern struct {
    uuid: [32]u8 align(1),
    key: u8 align(1),
    pwd_len: u16 align(1),
};

/// FindSticky: look up a sticky pane by pwd+key.
/// Followed by: pwd bytes (pwd_len).
/// claim_free=0: claim the pane even if it must be stolen from a live owner
/// or pulled out of a detached session (explicit user-driven handoff).
/// claim_free=1: only claim the pane when no live client owns it and it is
/// not parked inside a detached session; otherwise reply pane_not_found with
/// no side effects (speculative reconciliation must never steal).
pub const FindSticky = extern struct {
    key: u8 align(1),
    claim_free: u8 align(1),
    pwd_len: u16 align(1),
};

/// PaneFound (response to FindSticky/AdoptPane).
/// Followed by: socket_path bytes (socket_path_len).
pub const PaneFound = extern struct {
    uuid: [32]u8 align(1),
    pid: i32 align(1),
    pane_id: u16 align(1),
    socket_path_len: u16 align(1),
};

/// OrphanedPanes response.
/// Followed by: pane_count entries of OrphanedPaneEntry.
pub const OrphanedPanes = extern struct {
    pane_count: u16 align(1),
};

pub const OrphanedPaneEntry = extern struct {
    uuid: [32]u8 align(1),
    pid: i32 align(1),
    name_len: u16 align(1),
};

/// SessionsList response.
/// Followed by: session_count entries of SessionEntry.
pub const SessionsList = extern struct {
    session_count: u16 align(1),
};

pub const SessionEntry = extern struct {
    session_id: [32]u8 align(1),
    pane_count: u16 align(1),
    name_len: u16 align(1),
    base_root_len: u16 align(1),
    /// 1 when the session is currently attached to a live frontend. Listed so
    /// `attach .` can resolve a session whose frontend just died but whose
    /// disconnect the daemon has not processed yet (attaching force-detaches
    /// the stale owner) — without this the dot-attach raced disconnect
    /// detection and "sometimes" found nothing.
    attached: u8 align(1) = 0,
    // Followed by: name bytes, then base_root bytes.
};

/// Error response.
/// Followed by: message bytes (msg_len).
pub const Error = extern struct {
    msg_len: u16 align(1),
};

/// UpdatePaneName: MUX syncs pane name to SES.
/// Followed by: name bytes (name_len). name_len=0 means clear.
pub const UpdatePaneName = extern struct {
    uuid: [32]u8 align(1),
    name_len: u16 align(1),
};

/// SessionRenameTab: MUX renames a tab in the canonical session snapshot.
/// Followed by: name bytes (name_len).
pub const SessionRenameTab = extern struct {
    tab_uuid: [32]u8 align(1),
    name_len: u16 align(1),
};

/// SessionMoveTab: MUX moves a tab to `target_idx` in the canonical session snapshot.
pub const SessionMoveTab = extern struct {
    tab_uuid: [32]u8 align(1),
    target_idx: u16 align(1),
};

/// UpdatePaneAux: MUX syncs auxiliary pane info to SES.
/// Followed by: cwd bytes (cwd_len), fg_process bytes (fg_len), layout path
/// bytes (layout_len).
///
/// The frontend has always passed cursor position, screen mode, size, cwd, fg
/// process and layout path to `updatePaneAux`; only focus tracking reached the
/// wire, so `hexe com <pane> info` answered from never-written struct defaults
/// (cursor 0,0 / 0x0 / primary screen).
pub const UpdatePaneAux = extern struct {
    uuid: [32]u8 align(1),
    created_from: [32]u8 align(1),
    focused_from: [32]u8 align(1),
    active_tab: u16 align(1),
    has_created_from: u8 align(1),
    has_focused_from: u8 align(1),
    has_active_tab: u8 align(1),
    is_focused: u8 align(1),
    cursor_x: u16 align(1) = 0,
    cursor_y: u16 align(1) = 0,
    has_cursor: u8 align(1) = 0,
    cursor_style: u8 align(1) = 0,
    has_cursor_style: u8 align(1) = 0,
    cursor_visible: u8 align(1) = 0,
    has_cursor_visible: u8 align(1) = 0,
    alt_screen: u8 align(1) = 0,
    has_alt_screen: u8 align(1) = 0,
    cols: u16 align(1) = 0,
    rows: u16 align(1) = 0,
    has_size: u8 align(1) = 0,
    pane_type: u8 align(1) = 0,
    is_floating: u8 align(1) = 0,
    fg_pid: i32 align(1) = 0,
    has_fg_pid: u8 align(1) = 0,
    cwd_len: u16 align(1) = 0,
    fg_len: u16 align(1) = 0,
    layout_len: u16 align(1) = 0,
};

/// UpdatePaneShell: MUX syncs shell metadata to SES.
/// Followed by: cmd bytes (cmd_len), then cwd bytes (cwd_len).
pub const UpdatePaneShell = extern struct {
    uuid: [32]u8 align(1),
    status: i32 align(1),
    has_status: u8 align(1),
    duration_ms: i64 align(1),
    has_duration: u8 align(1),
    jobs: u16 align(1),
    has_jobs: u8 align(1),
    cmd_len: u16 align(1),
    cwd_len: u16 align(1),
};

/// GetPaneCwd: request CWD for a pane.
pub const GetPaneCwd = extern struct {
    uuid: [32]u8 align(1),
};

/// SetNamePool: MUX → SES — the dictionary panes are named from.
///
/// SES creates panes but never reads the config, so the vocabulary has to
/// arrive from the frontend that did. Sent once after attaching; SES keeps the
/// last pool it was given and falls back to its built-in pool without one.
///
/// Followed by: suffix bytes (suffix_len), then `count` entries, each a u16
/// length followed by that many bytes.
pub const SetNamePool = extern struct {
    /// 0 = random, 1 = sequential.
    order: u8 align(1),
    suffix_len: u8 align(1),
    count: u16 align(1),
};

/// UpdatePanePalette: MUX → SES — park a pane's palette colours.
/// Followed by: blob bytes (blob_len).
///
/// SES stores and returns the blob without interpreting a byte of it: the
/// invariant is that the daemon never learns what VT bytes mean, and this is
/// structured palette data rather than a captured sequence (PLAN.md §2).
pub const UpdatePanePalette = extern struct {
    uuid: [32]u8 align(1),
    blob_len: u32 align(1),
};

/// GetPanePalette request, and the response carrying the blob back.
pub const GetPanePalette = extern struct {
    uuid: [32]u8 align(1),
};

pub const PanePalette = extern struct {
    uuid: [32]u8 align(1),
    blob_len: u32 align(1),
};

/// PopConfirm: SES → MUX — show confirm dialog.
/// Followed by: message bytes (msg_len).
pub const PopConfirm = extern struct {
    uuid: [32]u8 align(1), // target UUID (all zeros = mux level)
    timeout_ms: i32 align(1), // 0 = no timeout
    msg_len: u16 align(1),
};

/// PopChoose: SES → MUX — show picker dialog.
/// Followed by: title bytes (title_len), then item_count items.
/// Each item is: u16 len + text bytes.
pub const PopChoose = extern struct {
    uuid: [32]u8 align(1), // target pane (all-zeros = mux level)
    timeout_ms: i32 align(1), // 0 = no timeout
    title_len: u16 align(1),
    item_count: u16 align(1),
};

/// PopResponse: MUX → SES — user's response to a popup.
pub const PopResponse = extern struct {
    response_type: u8 align(1), // 0=cancelled, 1=confirmed, 2=selected
    selected_idx: u16 align(1), // For picker: which item was selected
};

// ─────────────────────────────────────────────────────────────────────────────
// CLI → SES request payloads
// ─────────────────────────────────────────────────────────────────────────────

/// FocusMove: move focus in the given direction.
pub const FocusMove = extern struct {
    uuid: [32]u8 align(1), // pane UUID to identify which MUX
    dir: u8 align(1), // 0=left, 1=right, 2=up, 3=down
};

/// ExitIntent: shell asks mux permission before exiting.
pub const ExitIntent = extern struct {
    uuid: [32]u8 align(1),
};

/// ExitIntentResult: mux responds to exit_intent.
pub const ExitIntentResult = extern struct {
    allow: u8 align(1), // 0=deny, 1=allow
};

/// FloatRequest: create a floating pane.
/// Followed by: cmd (cmd_len), title (title_len), cwd (cwd_len),
/// result_path (result_path_len), exit_key (exit_key_len), then env_count entries each prefixed with u16 len.
pub const FloatRequest = extern struct {
    flags: u8 align(1), // bit 0: wait_for_exit, bit 1: isolated, bit 2: no_shell, bit 3: focus
    cmd_len: u16 align(1),
    title_len: u16 align(1),
    cwd_len: u16 align(1),
    result_path_len: u16 align(1),
    exit_key_len: u8 align(1), // length of exit key string (e.g., "Esc", "q")
    isolation_profile_len: u8 align(1), // length of isolation profile string (e.g., "sandbox", "full")
    env_count: u16 align(1),
    // Size parameters (0 = use default)
    size_width: u16 align(1), // width percentage (0 = default)
    size_height: u16 align(1), // height percentage (0 = default)
    shift_x: i16 align(1), // horizontal shift from center (-50 to 50)
    shift_y: i16 align(1), // vertical shift from center (-50 to 50)
    // Source session ID as 32-char hex (zeroed if not called from within a mux session)
    source_session_id: [32]u8 align(1),
    /// The float this one is a sub-float of, as 32-char hex; zeroed for a
    /// top-level float.
    ///
    /// A sub-float joins its parent's family: it shares the parent's toggle
    /// key and geometry, takes the next free chip number, and is closed when
    /// the parent is. SES forwards this request to the owning frontend
    /// unchanged, and the frontend owns float state, so the parent only has to
    /// be named here — no daemon-side handling at all.
    parent_pane: [32]u8 align(1) = @splat(0),
};

/// FloatCreated: response when float is created (no wait).
pub const FloatCreated = extern struct {
    uuid: [32]u8 align(1),
};

/// FloatResult: response when waited float exits.
pub const FloatResult = extern struct {
    uuid: [32]u8 align(1),
    exit_code: i32 align(1),
    output_len: u32 align(1),
};

/// KillSession: kill a specific detached session by name or UUID prefix.
/// Followed by: id bytes (id_len).
pub const KillSession = extern struct {
    id_len: u16 align(1),
};

/// DetachSession: CLI → SES request to detach an attached session.
/// Followed by: id bytes (id_len). Empty id detaches the only attached session if unambiguous.
pub const DetachSession = extern struct {
    id_len: u16 align(1),
};

/// DetachSessionResult: response to detach_session.
/// Followed by: session name bytes (name_len), then error message bytes (error_len).
pub const DetachSessionResult = extern struct {
    success: u8 align(1),
    session_id: [32]u8 align(1) = @splat(0),
    pane_count: u16 align(1) = 0,
    name_len: u16 align(1) = 0,
    error_len: u16 align(1) = 0,
};

/// KillSessionResult: response to kill_session.
/// If success=0, followed by error message bytes (error_len).
pub const KillSessionResult = extern struct {
    success: u8 align(1),
    killed_panes: u16 align(1),
    error_len: u16 align(1),
};

/// KillTarget request: id_len bytes of session name / uuid prefix / pane uuid
/// prefix follow. Resolution order: detached session, attached session, pane.
pub const KillTarget = extern struct {
    id_len: u16 align(1),
};

/// What kill_target resolved to.
pub const KillTargetKind = enum(u8) {
    none = 0,
    detached_session = 1,
    attached_session = 2,
    pane = 3,
};

pub const KillTargetResult = extern struct {
    success: u8 align(1),
    kind: u8 align(1),
    killed_panes: u16 align(1),
    error_len: u16 align(1),
};

/// ResolvePaneTarget request: the session selector then the pane selector
/// follow, `session_len` bytes and `pane_len` bytes.
///
/// Names are unique per SESSION, so a pane name needs the session to be
/// unambiguous; a uuid prefix does not, and an empty session means "any". The
/// daemon answers rather than the CLI because only the daemon sees every
/// session, attached or detached — the control socket exists only while a
/// frontend is attached, and panes outlive that.
pub const ResolvePaneTarget = extern struct {
    session_len: u16 align(1),
    /// The pane selector: a name, or a uuid prefix when `pane_is_uuid` is 1.
    pane_len: u16 align(1),
    pane_is_uuid: u8 align(1),
};

/// Why a resolve failed, so the CLI can pick an exit code without parsing prose.
pub const ResolvePaneOutcome = enum(u8) {
    ok = 0,
    no_such_session = 1,
    no_such_pane = 2,
    ambiguous_session = 3,
    ambiguous_pane = 4,
};

/// Followed by `error_len` bytes of message when `outcome != ok`.
pub const ResolvePaneTargetResult = extern struct {
    outcome: u8 align(1),
    uuid: [32]u8 align(1),
    /// Whether the owning session has a frontend attached. Typing reaches a pane
    /// either way (it goes to the pod), but keys, focus and screen reads need a
    /// frontend, so the caller has to be able to say why it refused.
    attached: u8 align(1),
    error_len: u16 align(1),
};

/// ClearSessionsResult: response to clear_sessions.
pub const ClearSessionsResult = extern struct {
    killed_sessions: u16 align(1),
    killed_panes: u16 align(1),
};

/// ClearOrphanedPanesResult: response to clear_orphaned_panes.
pub const ClearOrphanedPanesResult = extern struct {
    killed_panes: u16 align(1),
};

/// ApplyLayout: CLI → SES: apply a saved layout tree to the session owning uuid.
/// SES mutates canonical session state, then pushes a session snapshot event.
/// Followed by: tree_json bytes (tree_json_len).
pub const ApplyLayout = extern struct {
    uuid: [32]u8 align(1),
    tree_json_len: u32 align(1),
};

// ─────────────────────────────────────────────────────────────────────────────
// Channel ④ payloads — POD → SES control
// ─────────────────────────────────────────────────────────────────────────────

/// PodRegister: first message after handshake byte 0x03.
/// The 16-byte binary UUID is sent as part of the handshake, not in this struct.
/// This is a no-payload ack placeholder.
pub const PodRegister = extern struct {
    _pad: u8 align(1) = 0,
};

/// CwdChanged: pod detected cwd change.
/// Followed by: cwd bytes (cwd_len).
pub const CwdChanged = extern struct {
    uuid: [32]u8 align(1),
    cwd_len: u16 align(1),
};

/// FgChanged: pod detected foreground process change.
/// Followed by: process name bytes (name_len).
pub const FgChanged = extern struct {
    uuid: [32]u8 align(1),
    pid: i32 align(1),
    name_len: u16 align(1),
};

/// Exited: child process exited.
pub const Exited = extern struct {
    uuid: [32]u8 align(1),
    status: i32 align(1),
};

/// ObserversChanged: the set of programs watching this pane's output changed,
/// or the pane started/stopped refusing them.
///
/// Edge-triggered from the pod, which is the only process that knows: the
/// observer list lives in its memory and nothing else could see it. Without
/// this, hexe cannot honestly tell a user their pane is being watched.
pub const ObserversChanged = extern struct {
    uuid: [32]u8 align(1),
    count: u16 align(1),
    blocked: u8 align(1),
    _reserved: u8 align(1) = 0,
};

// ─────────────────────────────────────────────────────────────────────────────
// Channel ⑤ payloads — SHP ↔ POD control
// ─────────────────────────────────────────────────────────────────────────────

/// ShpShellEvent: shell integration metadata.
/// Followed by: cmd bytes (cmd_len), then cwd bytes (cwd_len).
pub const ShpShellEvent = extern struct {
    phase: u8 align(1), // 0=end, 1=start
    status: i32 align(1),
    duration_ms: i64 align(1),
    started_at: i64 align(1),
    jobs: u16 align(1),
    running: u8 align(1),
    cmd_len: u16 align(1),
    cwd_len: u16 align(1),
};

// ─────────────────────────────────────────────────────────────────────────────
// Channel ① — SES → MUX forwarded events
// ─────────────────────────────────────────────────────────────────────────────

/// ForwardedShellEvent: SES forwards shell event from POD to MUX.
/// Uses MsgType.shell_event on the MUX ctl channel.
/// Followed by: cmd bytes (cmd_len), then cwd bytes (cwd_len).
pub const ForwardedShellEvent = extern struct {
    uuid: [32]u8 align(1),
    phase: u8 align(1), // 0=end, 1=start
    status: i32 align(1),
    duration_ms: i64 align(1),
    started_at: i64 align(1),
    jobs: u16 align(1),
    running: u8 align(1),
    cmd_len: u16 align(1),
    cwd_len: u16 align(1),
};

/// PaneCwd response.
/// Followed by: cwd bytes (cwd_len).
pub const PaneCwd = extern struct {
    uuid: [32]u8 align(1),
    cwd_len: u16 align(1),
};

/// PaneInfo response (for get_pane_info queries).
/// Followed by: name (name_len), fg_process (fg_len), cwd (cwd_len),
///   tty (tty_len), socket_path (socket_path_len), session_name (session_name_len),
///   layout_path (layout_path_len), last_cmd (last_cmd_len),
///   base_process (base_process_len), sticky_pwd (sticky_pwd_len).
pub const PaneInfoResp = extern struct {
    uuid: [32]u8 align(1),
    pid: i32 align(1),
    fg_pid: i32 align(1),
    base_pid: i32 align(1),
    pane_id: u16 align(1),
    cols: u16 align(1),
    rows: u16 align(1),
    cursor_x: u16 align(1),
    cursor_y: u16 align(1),
    cursor_style: u8 align(1),
    cursor_visible: u8 align(1),
    alt_screen: u8 align(1),
    is_focused: u8 align(1),
    pane_type: u8 align(1), // 0=split, 1=float
    state: u8 align(1), // 0=attached, 1=detached, 2=sticky, 3=orphaned
    last_status: i32 align(1),
    has_last_status: u8 align(1),
    last_duration_ms: i64 align(1),
    has_last_duration: u8 align(1),
    last_jobs: u16 align(1),
    has_last_jobs: u8 align(1),
    created_at: i64 align(1),
    sticky_key: u8 align(1),
    has_sticky_key: u8 align(1),
    created_from: [32]u8 align(1),
    focused_from: [32]u8 align(1),
    has_created_from: u8 align(1),
    has_focused_from: u8 align(1),
    // Variable-length field lengths
    name_len: u16 align(1),
    fg_len: u16 align(1),
    cwd_len: u16 align(1),
    tty_len: u16 align(1),
    socket_path_len: u16 align(1),
    session_name_len: u16 align(1),
    layout_path_len: u16 align(1),
    last_cmd_len: u16 align(1),
    base_process_len: u16 align(1),
    sticky_pwd_len: u16 align(1),
};

/// StatusResp header for the status/list response.
/// Followed by: client_count StatusClient entries, detached_count DetachedSessionEntry,
///   orphaned_count StatusPaneEntry, sticky_count StickyPaneEntry.
pub const StatusResp = extern struct {
    client_count: u16 align(1),
    detached_count: u16 align(1),
    orphaned_count: u16 align(1),
    sticky_count: u16 align(1),
    full_mode: u8 align(1),
};

/// StatusClient entry (connected mux).
/// Followed by: name bytes (name_len), session snapshot bytes (session_state_len),
///   then pane_count StatusPaneEntry entries.
pub const StatusClient = extern struct {
    id: u16 align(1),
    session_id: [32]u8 align(1),
    has_session_id: u8 align(1),
    name_len: u16 align(1),
    pane_count: u16 align(1),
    session_state_len: u32 align(1),
};

/// StatusPaneEntry (pane within a client or orphaned pane).
/// Followed by: name bytes (name_len), sticky_pwd bytes (sticky_pwd_len).
pub const StatusPaneEntry = extern struct {
    uuid: [32]u8 align(1),
    pid: i32 align(1),
    name_len: u16 align(1),
    sticky_pwd_len: u16 align(1),
};

/// DetachedSessionEntry.
/// Followed by: name bytes (name_len), session snapshot bytes (session_state_len).
pub const DetachedSessionEntry = extern struct {
    session_id: [32]u8 align(1),
    name_len: u16 align(1),
    pane_count: u16 align(1),
    session_state_len: u32 align(1),
};

/// StickyPaneEntry.
/// Followed by: name bytes (name_len), pwd bytes (pwd_len).
pub const StickyPaneEntry = extern struct {
    uuid: [32]u8 align(1),
    pid: i32 align(1),
    key: u8 align(1),
    name_len: u16 align(1),
    pwd_len: u16 align(1),
};

// ─────────────────────────────────────────────────────────────────────────────
// I/O helpers
// ─────────────────────────────────────────────────────────────────────────────

/// Write a control message (header + struct payload + optional trailing bytes).
pub fn writeControl(fd: posix.fd_t, msg_type: MsgType, payload: []const u8) !void {
    try writeControlWithRequestId(fd, msg_type, 0, payload);
}

/// Write a control message with an explicit request id.
pub fn writeControlWithRequestId(fd: posix.fd_t, msg_type: MsgType, request_id: u32, payload: []const u8) !void {
    var hdr: ControlHeader = .{
        .msg_type = @intFromEnum(msg_type),
        .request_id = request_id,
        .payload_len = @intCast(payload.len),
    };
    const hdr_bytes = std.mem.asBytes(&hdr);
    try writeAll(fd, hdr_bytes);
    if (payload.len > 0) {
        try writeAll(fd, payload);
    }
}

/// Write a control message with a fixed struct followed by trailing variable data.
pub fn writeControlWithTrail(fd: posix.fd_t, msg_type: MsgType, fixed: []const u8, trail: []const u8) !void {
    try writeControlWithTrailAndRequestId(fd, msg_type, 0, fixed, trail);
}

/// Write a control message with an explicit request id, fixed struct, and trail.
pub fn writeControlWithTrailAndRequestId(fd: posix.fd_t, msg_type: MsgType, request_id: u32, fixed: []const u8, trail: []const u8) !void {
    var hdr: ControlHeader = .{
        .msg_type = @intFromEnum(msg_type),
        .request_id = request_id,
        .payload_len = @intCast(fixed.len + trail.len),
    };
    const hdr_bytes = std.mem.asBytes(&hdr);
    try writeAll(fd, hdr_bytes);
    if (fixed.len > 0) {
        try writeAll(fd, fixed);
    }
    if (trail.len > 0) {
        try writeAll(fd, trail);
    }
}

/// Write a control message composed of a fixed struct + up to 3 trailing slices.
pub fn writeControlMsg(fd: posix.fd_t, msg_type: MsgType, fixed: []const u8, trails: []const []const u8) !void {
    try writeControlMsgWithRequestId(fd, msg_type, 0, fixed, trails);
}

/// Write a control message with an explicit request id and multiple trails.
pub fn writeControlMsgWithRequestId(fd: posix.fd_t, msg_type: MsgType, request_id: u32, fixed: []const u8, trails: []const []const u8) !void {
    var total: usize = fixed.len;
    for (trails) |t| total += t.len;

    var hdr: ControlHeader = .{
        .msg_type = @intFromEnum(msg_type),
        .request_id = request_id,
        .payload_len = @intCast(total),
    };
    const hdr_bytes = std.mem.asBytes(&hdr);
    try writeAll(fd, hdr_bytes);
    if (fixed.len > 0) {
        try writeAll(fd, fixed);
    }
    for (trails) |t| {
        if (t.len > 0) try writeAll(fd, t);
    }
}

/// Control-message writers with an explicit stall budget, for single-threaded
/// event loops: a wedged peer (e.g. a SIGSTOPped frontend with a full socket
/// buffer) must cost the daemon a bounded stall, not the 10s writeAll default.
pub fn writeControlTimeout(fd: posix.fd_t, msg_type: MsgType, payload: []const u8, timeout_ms: i32) !void {
    try writeControlWithRequestIdTimeout(fd, msg_type, 0, payload, timeout_ms);
}

pub fn writeControlWithRequestIdTimeout(fd: posix.fd_t, msg_type: MsgType, request_id: u32, payload: []const u8, timeout_ms: i32) !void {
    try writeControlMsgWithRequestIdTimeout(fd, msg_type, request_id, payload, &.{}, timeout_ms);
}

pub fn writeControlWithTrailTimeout(fd: posix.fd_t, msg_type: MsgType, fixed: []const u8, trail: []const u8, timeout_ms: i32) !void {
    try writeControlMsgWithRequestIdTimeout(fd, msg_type, 0, fixed, &.{trail}, timeout_ms);
}

pub fn writeControlMsgTimeout(fd: posix.fd_t, msg_type: MsgType, fixed: []const u8, trails: []const []const u8, timeout_ms: i32) !void {
    try writeControlMsgWithRequestIdTimeout(fd, msg_type, 0, fixed, trails, timeout_ms);
}

pub fn writeControlMsgWithRequestIdTimeout(fd: posix.fd_t, msg_type: MsgType, request_id: u32, fixed: []const u8, trails: []const []const u8, timeout_ms: i32) !void {
    var total: usize = fixed.len;
    for (trails) |t| total += t.len;

    var hdr: ControlHeader = .{
        .msg_type = @intFromEnum(msg_type),
        .request_id = request_id,
        .payload_len = @intCast(total),
    };
    try writeAllTimeout(fd, std.mem.asBytes(&hdr), timeout_ms);
    if (fixed.len > 0) {
        try writeAllTimeout(fd, fixed, timeout_ms);
    }
    for (trails) |t| {
        if (t.len > 0) try writeAllTimeout(fd, t, timeout_ms);
    }
}

/// Read a ControlHeader from fd. Blocks until 6 bytes arrive.
pub fn readControlHeader(fd: posix.fd_t) !ControlHeader {
    var buf: [@sizeOf(ControlHeader)]u8 = undefined;
    try readExact(fd, &buf);
    return std.mem.bytesToValue(ControlHeader, &buf);
}

/// Timeout-bounded ControlHeader read.
pub fn readControlHeaderTimeout(fd: posix.fd_t, timeout_ms: i32) !ControlHeader {
    var buf: [@sizeOf(ControlHeader)]u8 = undefined;
    try readExactTimeout(fd, &buf, timeout_ms);
    return std.mem.bytesToValue(ControlHeader, &buf);
}

/// Read a ControlHeader with NO time budget — blocks until the bytes arrive.
///
/// For a caller waiting on an external event of genuinely unbounded duration:
/// the `hexe mux float` CLI blocks here until the user CLOSES the float, which
/// for an interactive float (yazi, an editor, a long build) is far longer than
/// any I/O timeout. The plain readControlHeader (10s default) gave up after 10s
/// and returned "No response", so `dir=$(hexe mux float … yazi …)` came back
/// empty. This poll()s indefinitely on WouldBlock regardless of any SO_RCVTIMEO.
pub fn readControlHeaderBlocking(fd: posix.fd_t) !ControlHeader {
    var buf: [@sizeOf(ControlHeader)]u8 = undefined;
    var off: usize = 0;
    while (off < buf.len) {
        const n = posix.read(fd, buf[off..]) catch |err| switch (err) {
            error.WouldBlock => {
                var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
                _ = posix.poll(&pfd, -1) catch return error.ConnectionClosed; // wait forever
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        off += n;
    }
    return std.mem.bytesToValue(ControlHeader, &buf);
}

/// Non-blocking variant: returns WouldBlock if no data available on first byte,
/// but waits on remaining bytes (header in-flight).
pub fn tryReadControlHeader(fd: posix.fd_t) !ControlHeader {
    var buf: [@sizeOf(ControlHeader)]u8 = undefined;
    // First byte: propagate WouldBlock (no data available).
    const first = posix.read(fd, buf[0..1]) catch |err| return err;
    if (first == 0) return error.ConnectionClosed;
    // Remaining bytes: wait with a TIMEOUT (header in-flight).
    //
    // A bare `continue` here was a pure busy-spin: once the first byte of the
    // 10-byte header had arrived, the remaining 9 were waited for by hot-looping
    // read() on a non-blocking fd, pinning a core. `writeAllTimeout` splits a
    // header across two writes whenever the peer's socket buffer is briefly
    // full under VT load, so this was reachable in normal operation — and if
    // the peer stalled mid-header (SIGSTOP, a long GC-like pause) the frontend
    // spun forever with the UI frozen. The sibling tryReadMuxVtHeader already
    // does exactly this; it was simply missed here.
    var off: usize = 1;
    while (off < buf.len) {
        const n = posix.read(fd, buf[off..]) catch |err| switch (err) {
            error.WouldBlock => {
                waitReadableTimeout(fd, DEFAULT_IO_TIMEOUT_MS) catch |wait_err| return wait_err;
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        off += n;
    }
    return std.mem.bytesToValue(ControlHeader, &buf);
}

/// Read exactly `T` from the fd (fixed-size struct).
pub fn readStruct(comptime T: type, fd: posix.fd_t) !T {
    var buf: [@sizeOf(T)]u8 = undefined;
    try readExact(fd, &buf);
    return std.mem.bytesToValue(T, &buf);
}

/// readStruct with an explicit stall budget. Event-loop handlers must use
/// this (or readExactTimeout) with a SHORT budget: a single-threaded daemon
/// blocked on one stalled peer's payload stalls every other session's I/O
/// for the whole timeout.
pub fn readStructTimeout(comptime T: type, fd: posix.fd_t, timeout_ms: i32) !T {
    var buf: [@sizeOf(T)]u8 = undefined;
    try readExactTimeout(fd, &buf, timeout_ms);
    return std.mem.bytesToValue(T, &buf);
}

/// Write a MuxVtHeader + payload.
pub fn writeMuxVt(fd: posix.fd_t, pane_id: u16, frame_type: u8, payload: []const u8) !void {
    var hdr: MuxVtHeader = .{
        .pane_id = pane_id,
        .frame_type = frame_type,
        .len = @intCast(payload.len),
    };
    const hdr_bytes = std.mem.asBytes(&hdr);
    try writeAll(fd, hdr_bytes);
    if (payload.len > 0) {
        try writeAll(fd, payload);
    }
}

/// Non-blocking variant: returns error.WouldBlock if no data available.
/// Once the first byte arrives, waits for the remaining header bytes.
pub fn tryReadMuxVtHeader(fd: posix.fd_t) !MuxVtHeader {
    var buf: [@sizeOf(MuxVtHeader)]u8 = undefined;
    // First byte: propagate WouldBlock (no frame available).
    const first = posix.read(fd, buf[0..1]) catch |err| return err;
    if (first == 0) return error.ConnectionClosed;
    // Remaining bytes: wait with timeout (frame is in-flight from SES).
    var off: usize = 1;
    while (off < buf.len) {
        const n = posix.read(fd, buf[off..]) catch |err| switch (err) {
            error.WouldBlock => {
                // Wait for more data with timeout
                waitReadableTimeout(fd, DEFAULT_IO_TIMEOUT_MS) catch |wait_err| return wait_err;
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        off += n;
    }
    return std.mem.bytesToValue(MuxVtHeader, &buf);
}

// ─────────────────────────────────────────────────────────────────────────────
// Low-level I/O
// ─────────────────────────────────────────────────────────────────────────────

/// Default timeout for network I/O operations (10 seconds).
pub const DEFAULT_IO_TIMEOUT_MS: i32 = 10_000;

/// Wait for fd readability with timeout. Returns error.Timeout on expiry.
/// Wait until `fd` is readable, or the budget runs out.
///
/// This used to build a whole new xev.Loop (an io_uring instance) plus a Timer,
/// and run it — on EVERY partial read. That is a nested event loop re-entered
/// from inside a callback of the outer one, an io_uring_setup + mmap + teardown
/// per EAGAIN on the hot CTL/VT path, and a hard failure near the fd limit
/// (EMFILE would turn a merely-slow read into a dropped connection).
///
/// A single poll() does the same job. `waitWritableTimeout` below always did.
fn waitForReadable(fd: posix.fd_t, timeout_ms: i32) !void {
    if (timeout_ms <= 0) return error.Timeout;
    var pfds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = try posix.poll(&pfds, timeout_ms);
    if (n == 0) return error.Timeout;
    // POLLHUP/POLLERR also mean "stop waiting" — the read that follows will
    // surface EOF or the real error rather than spinning here.
    return;
}

pub fn waitReadableTimeout(fd: posix.fd_t, timeout_ms: i32) !void {
    return waitForReadable(fd, timeout_ms);
}

pub fn waitWritableTimeout(fd: posix.fd_t, timeout_ms: i32) !void {
    if (timeout_ms <= 0) return error.Timeout;
    var pfds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    const n = try posix.poll(&pfds, timeout_ms);
    if (n == 0) return error.Timeout;
    const bad = posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL;
    if (pfds[0].revents & bad != 0) return error.ConnectionClosed;
}

pub fn writeAll(fd: posix.fd_t, data: []const u8) !void {
    return writeAllTimeout(fd, data, DEFAULT_IO_TIMEOUT_MS);
}

pub fn writeAllTimeout(fd: posix.fd_t, data: []const u8, timeout_ms: i32) !void {
    const deadline_ms = compat.milliTimestamp() + timeout_ms;
    var off: usize = 0;
    while (off < data.len) {
        const n = compat.writeFd(fd, data[off..]) catch |err| switch (err) {
            error.WouldBlock => {
                const remaining_ms = deadline_ms - compat.milliTimestamp();
                if (remaining_ms <= 0) return error.Timeout;
                waitWritableTimeout(fd, @intCast(@min(remaining_ms, @as(i64, std.math.maxInt(i32))))) catch |wait_err| return wait_err;
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        off += n;
    }
}

pub fn readExact(fd: posix.fd_t, buf: []u8) !void {
    return readExactTimeout(fd, buf, DEFAULT_IO_TIMEOUT_MS);
}

pub fn readExactTimeout(fd: posix.fd_t, buf: []u8, timeout_ms: i32) !void {
    var off: usize = 0;
    const deadline_ms = compat.milliTimestamp() + @as(i64, timeout_ms);

    while (off < buf.len) {
        const n = posix.read(fd, buf[off..]) catch |err| switch (err) {
            error.WouldBlock => {
                const remaining_ms = deadline_ms - compat.milliTimestamp();
                if (remaining_ms <= 0) return error.Timeout;
                waitReadableTimeout(fd, @intCast(@min(remaining_ms, @as(i64, std.math.maxInt(i32))))) catch |wait_err| return wait_err;
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        off += n;
    }
}

/// Safely parse a struct from a byte buffer. Returns null if buffer is too small.
/// This avoids unsafe @ptrCast/@alignCast on potentially misaligned buffers.
pub fn bytesToStruct(comptime T: type, buf: []const u8) ?T {
    if (buf.len < @sizeOf(T)) return null;
    return std.mem.bytesToValue(T, buf[0..@sizeOf(T)]);
}

// ─────────────────────────────────────────────────────────────────────────────
// Versioned Handshake Helpers
// ─────────────────────────────────────────────────────────────────────────────

/// Send a versioned handshake: [channel_type, PROTOCOL_VERSION].
pub fn sendHandshake(fd: posix.fd_t, channel_type: u8) !void {
    const handshake = [_]u8{ channel_type, PROTOCOL_VERSION };
    try writeAll(fd, &handshake);
}

/// Send the server's runtime identity after the initial client handshake.
/// Clients validate this before sending stateful requests to avoid talking to
/// a stale daemon from a previous dev build.
pub fn sendServerHello(fd: posix.fd_t) !void {
    try writeAll(fd, SERVER_HELLO_MAGIC);
    try writeAll(fd, RUNTIME_EPOCH);
}

/// Read the server's identity, telling "wrong build" apart from "refused".
///
/// A daemon that refuses the connection — the rate limiter does this — replies
/// with an `error` control frame instead of a hello and hangs up. Those bytes
/// are not the magic, so this used to report `RuntimeEpochMismatch`: the one
/// diagnosis guaranteed to be wrong, and one that sends you off rebuilding and
/// restarting daemons. A refusal is now its own error.
///
/// The two are told apart by the `HEXE` prefix rather than by parsing the frame:
/// every hello begins with it whatever the generation, and a control header
/// begins with a small integer, so no endianness or msg_type detail is relied
/// on here.
pub fn readAndValidateServerHello(fd: posix.fd_t) !void {
    var magic: [SERVER_HELLO_MAGIC.len]u8 = undefined;
    try readExact(fd, &magic);
    if (!std.mem.eql(u8, magic[0..], SERVER_HELLO_MAGIC)) {
        if (!std.mem.eql(u8, magic[0..4], SERVER_HELLO_MAGIC[0..4])) {
            return error.ServerRefusedConnection;
        }
        return error.RuntimeEpochMismatch;
    }

    var epoch: [RUNTIME_EPOCH.len]u8 = undefined;
    try readExact(fd, &epoch);
    if (!std.mem.eql(u8, epoch[0..], RUNTIME_EPOCH)) return error.RuntimeEpochMismatch;
}

/// Validate server hello magic without enforcing identical local source-tree RUNTIME_EPOCH (for remote links).
pub fn readAndValidateServerHelloAllowEpochDiff(fd: posix.fd_t) !void {
    var magic: [SERVER_HELLO_MAGIC.len]u8 = undefined;
    try readExact(fd, &magic);
    if (!std.mem.eql(u8, magic[0..], SERVER_HELLO_MAGIC)) {
        if (!std.mem.eql(u8, magic[0..4], SERVER_HELLO_MAGIC[0..4])) {
            return error.ServerRefusedConnection;
        }
        return error.RuntimeEpochMismatch;
    }
    var epoch: [RUNTIME_EPOCH.len]u8 = undefined;
    try readExact(fd, &epoch);
}

test "a refused connection is not reported as a wrong build" {
    const t = std.testing;
    // The magic's first four bytes are what every hello generation shares, so
    // they are what separates "a hello I do not understand" from "not a hello".
    try t.expectEqualStrings("HEXE", SERVER_HELLO_MAGIC[0..4]);

    // A control header starts with msg_type, a small integer, so its first four
    // bytes cannot spell HEXE whichever way it is encoded.
    const hdr: ControlHeader = .{ .msg_type = 0x0002, .payload_len = 48 };
    const bytes = std.mem.asBytes(&hdr);
    try t.expect(!std.mem.eql(u8, bytes[0..4], SERVER_HELLO_MAGIC[0..4]));
}

pub fn sendCliHandshake(fd: posix.fd_t) !void {
    const timeout = posix.timeval{ .sec = 3, .usec = 0 };
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch {};
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&timeout)) catch {};
    try sendHandshake(fd, SES_HANDSHAKE_CLI);
    try readAndValidateServerHello(fd);
}
