// Package state holds the data the picker works on: one snapshot of the
// tmux server, and the interface for the picker's tmux side effects. The
// tmuxio package fills it, the main package renders it. See
// docs/notes/tmux-agent-sessions.md, "Picker".
package state

import "strings"

// State is a pane's agent state as the picker shows it. StateNone means
// the pane has no live agent.
type State string

const (
	StateNone     State = ""
	StateAwaiting State = "awaiting"
	StateDone     State = "finished" // shown as "Done" in the UI (D19)
	StateWorking  State = "working"
	StateIdle     State = "idle"
	// StateDisconnected: a remote pane's agent while the laptop cannot see
	// the worker. rw's side channel mirrors a remote agent's @agent_*
	// onto its laptop pane and writes this value when the channel is lost
	// (follow-up R1, docs/tasks/remote-owned-directories.md), so a stale
	// Working never stays up. Only remote panes carry it.
	StateDisconnected State = "disconnected"
)

// StateOrder is the order of aggregated status chips (D21).
var StateOrder = []State{StateAwaiting, StateDone, StateWorking, StateIdle}

// Pane is one tmux pane.
type Pane struct {
	ID          string // "%12"
	Index       int
	Active      bool
	PID         int
	Command     string // #{pane_current_command}
	LastCommand string // @workspace-last-command, the last shell command line
	// Remote: @remote-host is set (D3), or @rw-root-id names a root an rw
	// ownership record says a worker holds (D10). Remote panes have no
	// memory. Their agent fields are the worker agent's, mirrored onto the
	// laptop pane by rw (R1), so they read like a local agent's.
	Remote   bool
	RootID   string // @rw-root-id, the rw root the pane was handed off or opened in
	MemKB    int64  // pane-mem footprint of the pane's process tree
	HasMem   bool   // false for remote panes and when pane-mem gave no value
	Path     string // #{pane_current_path}
	AgentCwd string // @agent_cwd, the agent's own working directory as its hooks last reported it
	FocusAt  int64  // @pane_focus_at, epoch seconds the pane last gained focus, 0 if unset
	// Worktree is the worktree whose session holds the pane, nil when the
	// session is named after no worktree.
	Worktree *Worktree

	// Agent fields are zero unless a live agent publishes into the pane.
	// An agent whose @agent_pid is gone counts as no agent.
	AgentKind  string // @agent_kind: "claude" or "pi"
	AgentName  string // @agent_name
	AgentEmpty bool   // @agent_empty is 1: the chat has no messages yet (D59)
	State      State  // StateNone without an agent, otherwise one of StateOrder or StateDisconnected
	AgentAt    int64  // @agent_at, epoch seconds of the last agent event (D15)
	StateAt    int64  // @agent_state_at, epoch seconds the state began (D29), 0 if unset
	Subs       string // @agent_subs

	Window *Window
}

// StateSince is when the pane's state began: @agent_state_at, else
// @agent_at.
func (p *Pane) StateSince() int64 {
	if p.StateAt != 0 {
		return p.StateAt
	}
	return p.AgentAt
}

// Dir is the pane's effective directory: a live agent's @agent_cwd when it
// published one, since an agent can move away from where its pane started,
// else #{pane_current_path}.
func (p *Pane) Dir() string {
	if p.State != StateNone && p.AgentCwd != "" {
		return p.AgentCwd
	}
	return p.Path
}

// Row is one list row: a worktree, or a session no worktree has. Both
// order, aggregate and pick their default card from their member panes.
type Row interface {
	// RowID identifies the row across reloads: the session id, or the
	// worktree root.
	RowID() string
	// Members are the panes the row's chips and agents count.
	Members() []*Pane
	// IsCurrent reports the invoking client's own row, listed last.
	IsCurrent() bool
	// Recency is the row's last access, its only ordering key.
	Recency() int64
}

// Window is one tmux window. Panes are in ascending pane index.
type Window struct {
	ID      string // "@3"
	Index   int
	Name    string
	Active  bool
	Panes   []*Pane
	Session *Session
}

// HasRemote reports whether any pane of the window is remote: its card
// shows `remote` in a mixed session (D10).
func (w *Window) HasRemote() bool {
	for _, p := range w.Panes {
		if p.Remote {
			return true
		}
	}
	return false
}

// Session is one tmux session. Windows are in ascending window index.
type Session struct {
	ID           string // "$1"
	Name         string
	LastAttached int64 // #{session_last_attached}, 0 if never attached
	Attached     bool  // #{session_attached}: at least one client shows it
	Current      bool  // the invoking client's session
	Windows      []*Window
}

func (s *Session) RowID() string   { return s.ID }
func (s *Session) IsCurrent() bool { return s.Current }

// Recency is the session's last activity: the newest of its last attach,
// its panes' @pane_focus_at and its agents' state changes (StateSince).
// Agent events count because a session restored from a snapshot has no
// attach and no focus stamps until it is visited, yet its agents keep
// working and finishing (D95).
func (s *Session) Recency() int64 {
	at := s.LastAttached
	for _, w := range s.Windows {
		for _, p := range w.Panes {
			at = max(at, p.FocusAt, p.StateSince())
		}
	}
	return at
}

// AllRemote reports whether every pane of the session is remote, so the
// whole row shows `remote` (D10). A session without panes is not.
func (s *Session) AllRemote() bool {
	n := 0
	for _, w := range s.Windows {
		for _, p := range w.Panes {
			if !p.Remote {
				return false
			}
			n++
		}
	}
	return n > 0
}

// Members is every pane of the session, in window and pane order.
func (s *Session) Members() []*Pane {
	var out []*Pane
	for _, w := range s.Windows {
		out = append(out, w.Panes...)
	}
	return out
}

// Worktree is one git worktree found under the discovery root (V5),
// whether or not a session has it. A session has it when the session's
// name is the worktree directory's basename (V1, SessionName); its windows
// and panes are then the worktree's, and pane directories play no part.
type Worktree struct {
	Root     string // worktree root directory, the row's id
	Name     string // basename of Root
	Repo     string // source repo directory name
	Branch   string // "" when HEAD is detached
	Head     string // 7-char commit id when detached
	Main     bool   // the repo's main checkout
	Locked   bool   // git worktree lock
	Missing  bool   // the directory is gone (prunable)
	ActiveAt int64  // newest mtime of its HEAD and index, the last-active key without a session
	// Remote: an rw ownership record says a worker holds Root (D10, P1).
	// The row shows `remote` with or without a session, and new windows
	// for it open on the worker.
	Remote  bool
	Current bool // its session is the invoking client's
	// Session is the session named after the worktree, nil for none: the
	// row is then dim and has no cards.
	Session *Session
	Windows []*Window // Session's windows
	Panes   []*Pane   // every pane of Session, in window and pane order
}

func (t *Worktree) RowID() string    { return t.Root }
func (t *Worktree) IsCurrent() bool  { return t.Current }
func (t *Worktree) Members() []*Pane { return t.Panes }
func (t *Worktree) Detached() bool   { return t.Branch == "" }

// AllRemote is the row-level `remote` fact (D10): the root is held by a
// worker, or every pane of its session is remote.
func (t *Worktree) AllRemote() bool {
	return t.Remote || (t.Session != nil && t.Session.AllRemote())
}

// Recency is the worktree's last activity: its session's last access
// (newest focus stamp or attach), else the newest mtime of its HEAD and
// index (V5).
func (t *Worktree) Recency() int64 {
	if t.Session != nil {
		if at := t.Session.Recency(); at != 0 {
			return at
		}
	}
	return t.ActiveAt
}

// SessionName is the session name a worktree's session has: the
// directory's basename with the characters tmux rewrites in session names
// ('.' and ':') turned into '_', as tmux itself does.
func SessionName(base string) string {
	return strings.NewReplacer(".", "_", ":", "_").Replace(base)
}

// ListRows merges worktrees and the sessions no worktree has into one list
// (V3, V5). Both inputs are in display order already (sorted by last
// access, the current row last); the merge keeps each one's order and
// interleaves them by Recency, a worktree first on a tie. The current row
// stays last.
func ListRows(worktrees []*Worktree, sessions []*Session) []Row {
	owned := map[*Session]bool{}
	for _, t := range worktrees {
		if t.Session != nil {
			owned[t.Session] = true
		}
	}
	var plain []*Session
	for _, s := range sessions {
		if !owned[s] {
			plain = append(plain, s)
		}
	}
	out := make([]Row, 0, len(worktrees)+len(plain))
	i, j := 0, 0
	for i < len(worktrees) || j < len(plain) {
		switch {
		case j == len(plain):
			out = append(out, worktrees[i])
			i++
		case i == len(worktrees):
			out = append(out, plain[j])
			j++
		case rowBefore(plain[j], worktrees[i]):
			out = append(out, plain[j])
			j++
		default:
			out = append(out, worktrees[i])
			i++
		}
	}
	return out
}

// rowBefore is the display order: the current row last, the rest by last
// access, oldest first.
func rowBefore(a, b Row) bool {
	if a.IsCurrent() != b.IsCurrent() {
		return b.IsCurrent()
	}
	return a.Recency() < b.Recency()
}

// RemoteThread is one agent thread another host controls, read from the
// laptop client's feed.json (thread-mirror-v2, D14). It has no pane on this
// server: the row is an inspection row. Only a view is offered in P2; take
// and attach are P3 (D15, D17). It is a Row so the list can hold it, but it
// never counts as a session: it has no members and is never the current row.
type RemoteThread struct {
	ID         string // thread_id, the row's stable id
	Provider   string // "claude" or "pi"
	Root       string // home-relative root as the feed gives it, "" when none
	RootID     string
	Controller string // host alias that runs the agent
	// Status is the canonical thread status as a picker State (Working,
	// Awaiting, Done), StateNone when the thread has none yet. StateAt is
	// the epoch second it began: the feed's status_age_seconds counted back
	// from when the client received it, so the age shown grows by the time
	// since then (a stale feed does not look fresh).
	Status         State
	StateAt        int64
	LastActivityAt int64 // epoch seconds, 0 unknown
	Pinned         bool
	RootPinned     bool
	Pending        string // "" none; else the pending record's kind, or "pending"
	ErrorCode      string // the thread's error code, "" none
	// Generation facts: whether a complete source and conversation
	// generation exist (D14).
	SourceReady       bool
	ConversationReady bool
	StatusOnly        bool // the root never mirrors (never_mirror, D12)
	// Worktree is the local worktree holding the thread's root, nil for a
	// bare row (the root does not exist here).
	Worktree *Worktree
	// Stale: the feed's confirmed_at is older than two heartbeats, so the
	// facts above may be out of date. Every thread row carries it.
	Stale bool
	// FeedAge is seconds since the feed was last confirmed, at Snapshot.Now.
	FeedAge int64
}

func (r *RemoteThread) RowID() string    { return "thread:" + r.ID }
func (r *RemoteThread) Members() []*Pane { return nil }
func (r *RemoteThread) IsCurrent() bool  { return false }
func (r *RemoteThread) Recency() int64   { return r.LastActivityAt }

// Label is the text a query matches and the row shows: provider, the id's
// first eight characters and the root.
func (r *RemoteThread) Label() string {
	id := r.ID
	if len(id) > 8 {
		id = id[:8]
	}
	l := r.Provider + " " + id
	if r.Root != "" {
		l += " " + r.Root
	}
	return l
}

// FeedInfo is the facts of the feed file one snapshot read.
type FeedInfo struct {
	Revision         int64
	ReceivedAt       int64 // epoch seconds, 0 unknown
	ConfirmedAt      int64 // epoch seconds, 0 unknown
	HeartbeatSeconds int64
	Stale            bool
}

// WithThreads puts remote-thread rows into the list rows: a thread whose
// root has a local worktree goes directly under that worktree's row, the
// rest (bare rows) go to the top, oldest first like the list itself.
// threads is in display order (oldest first); the order of rows is kept.
func WithThreads(rows []Row, threads []*RemoteThread) []Row {
	if len(threads) == 0 {
		return rows
	}
	under := map[*Worktree][]*RemoteThread{}
	var bare []*RemoteThread
	for _, t := range threads {
		if t.Worktree != nil {
			under[t.Worktree] = append(under[t.Worktree], t)
		} else {
			bare = append(bare, t)
		}
	}
	out := make([]Row, 0, len(rows)+len(threads))
	for _, t := range bare {
		out = append(out, t)
	}
	for _, r := range rows {
		out = append(out, r)
		if w, ok := r.(*Worktree); ok {
			for _, t := range under[w] {
				out = append(out, t)
			}
		}
	}
	return out
}

// Snapshot is one read of the server: one tmux call and one pane-mem call.
type Snapshot struct {
	CurrentID   string // session id of the invoking client, "" if unknown
	CurrentPane string // id of the invoking client's active pane, "" if unknown
	// Sessions in display order, top to bottom, the most recently accessed
	// lowest: see the sort in tmuxio. The client's own session is last (D9,
	// D17).
	Sessions []*Session
	// Worktrees is every discovered worktree in display order, sorted as
	// Sessions are, the current session's worktree last.
	Worktrees []*Worktree
	// Threads are the remote threads the feed file lists that have no pane
	// here, oldest activity first; Feed is nil when there is no valid feed
	// (thread mirroring off, or the file missing or unreadable).
	Threads []*RemoteThread
	Feed    *FeedInfo
	Now     int64 // epoch seconds when the snapshot was read, for ages
}

// Actions performs the picker's tmux side effects. The model calls it
// through this interface so model tests can use a fake. Each method
// returns an error whose message is shown inline in the picker.
type Actions interface {
	// Load reads a fresh snapshot.
	Load() (*Snapshot, error)
	// Switch moves the invoking client to the window w of session s, and
	// selects pane p when p is not nil (a split card). w may be nil for a
	// session without windows. The picker exits after it.
	Switch(s *Session, w *Window, p *Pane) error
	// CreateSession creates a session named name starting in dir (the home
	// directory when empty) and switches the client to it: enter with an
	// unmatched query, or on a worktree row without a session. The picker
	// exits after it.
	CreateSession(name, dir string) error
	// NewSession creates a detached session (C-a C) starting in dir, or in
	// the home directory when dir is empty. The picker stays open.
	NewSession(name, dir string) error
	// NewWindow creates a window in s without switching (C-a c), starting
	// in dir, or in the directory of s's active pane when dir is empty. An
	// empty name keeps automatic naming.
	NewWindow(s *Session, dir, name string) error
	RenameWindow(w *Window, name string) error
	RenameSession(s *Session, name string) error
	// Kill paths close remote panes through rw-close.sh --pane first.
	KillPane(p *Pane) error
	KillWindow(w *Window) error
	KillSession(s *Session) error

	// Worktree lifecycle (B3) runs the `wt` script with --json. An error
	// from a non-zero exit is a *WTError carrying wt's exit code. new,
	// repurpose and remove make the next Load rescan the worktrees.
	//
	// WorktreeNew creates a worktree of the repo that root belongs to, on
	// branch, cut from from (wt's default base, origin/main or main, when
	// empty). Nothing is installed.
	WorktreeNew(root, branch, from string) (WTResult, error)
	// WorktreeStatus reads the worktree's state for the delete
	// refusals (linked worktrees of a main checkout, a lock's reason).
	WorktreeStatus(root string) (WTStatus, error)
	// WorktreeRepurpose switches the worktree in place to branch, cut
	// from wt's default base, stashing a dirty tree first (--stash,
	// D105).
	WorktreeRepurpose(root, branch string) (WTResult, error)
	// WorktreeRemove moves the worktree to the Trash, dirt and all, and
	// prunes its registration (never its branch, D105). A main checkout
	// with no linked worktrees moves there too; a missing directory's
	// registration is pruned (D102). A locked worktree is refused. wt rm
	// owns the remote side (D11): it runs rw forget when a worker holds a
	// copy of root, and refuses a root that is remote right now (exit 5,
	// "is remote") unless discardRemote (--discard-remote): the user
	// confirmed losing the only current copy.
	WorktreeRemove(root string, discardRemote bool) (WTResult, error)
	// WorktreeEnvRefresh pulls the env renders afresh in the main checkout
	// of root's repo (its `wt.envPull` git config, when set) and copies
	// them to every linked worktree, each keeping its own ports (D109).
	// With here the worktree at root is the source instead, copied as it
	// is to every other worktree, main included, and nothing is pulled.
	WorktreeEnvRefresh(root string, here bool) (WTEnvResult, error)
	// ViewThread opens `rw threads show <id>` in a tmux popup once the
	// picker has closed (a popup from inside the picker's own popup is a
	// no-op). Only a keypress calls it; loading rows never does. It
	// changes nothing: no take, no attach, no session.
	ViewThread(id string) error
	// SaveLayout starts a verified resurrect save in the background,
	// detached, and does not wait for it.
	SaveLayout() error

	// RootRemote reports whether a worker owns the directory root holding
	// dir right now (rw's ownership records, read fresh, a pending forget
	// not counting). Delete asks it at key time, not from the snapshot, so a
	// root handed off after the picker loaded still gets the remote confirm.
	RootRemote(dir string) bool
}

// wt exit codes (git/.local/bin/wt).
const (
	WTUsage   = 2
	WTDirty   = 3
	WTLocked  = 4
	WTRefused = 5
	WTPorts   = 6
)

// WTError is a failed wt call: its exit code and its message (the JSON
// "error" field, else the first line of stderr).
type WTError struct {
	Op   string // "new", "status", "rm", "repurpose" or "env-refresh"
	Code int    // wt's exit code, -1 when it did not run or timed out
	Msg  string
}

func (e *WTError) Error() string { return "wt " + e.Op + ": " + e.Msg }

// WTStatus is `wt status --json`. Null fields read as zero values.
type WTStatus struct {
	Path       string   `json:"path"`
	Main       bool     `json:"main"`
	Branch     string   `json:"branch"` // "" when detached
	Head       string   `json:"head"`
	Dirty      int      `json:"dirty"`
	Untracked  int      `json:"untracked"`
	Upstream   string   `json:"upstream"` // "" without one
	Ahead      int      `json:"ahead"`
	Behind     int      `json:"behind"`
	Merged     bool     `json:"merged"`
	Locked     bool     `json:"locked"`
	LockReason string   `json:"lock_reason"`
	Heavy      []string `json:"heavy"`
	Linked     int      `json:"linked"` // main only: registered linked worktrees, prunable included
}

// WTResult is the JSON of `wt new`, `wt repurpose` and `wt rm`; each sets
// the fields it reports.
type WTResult struct {
	Path           string `json:"path"`       // new, repurpose: the worktree root
	Removed        string `json:"removed"`    // rm: the removed root
	Pruned         string `json:"pruned"`     // rm of a missing worktree: the pruned root
	Main           bool   `json:"main"`       // rm: a whole repo (main checkout) went to the Trash
	TrashedTo      string `json:"trashed_to"` // rm: where it went in the Trash
	Branch         string `json:"branch"`
	PreviousBranch string `json:"previous_branch"` // repurpose
	Stashed        bool   `json:"stashed"`         // repurpose --stash stashed a dirty tree
	Stash          string `json:"stash"`           // the stash's short id
	StashedChanges int    `json:"stashed_changes"` // repurpose: changed plus untracked files stashed
	NeedsInstall   bool   `json:"needs_install"`   // repurpose: pnpm-lock.yaml changed
	NeedsPods      bool   `json:"needs_pods"`      // repurpose: app.config or a Podfile changed
	// Remote is rm's rw forget outcome: "deleted", "pending" (a worker was
	// unreachable; rw deletes its copy on next contact), "kept" (rw is not
	// installed) or "" when no worker held a copy.
	Remote string `json:"remote"`
}

// WTEnvResult is `wt env-refresh --json` (D109).
type WTEnvResult struct {
	Main      string          `json:"main"`      // the main checkout
	Source    string          `json:"source"`    // the worktree copied from: main, or root with here
	Pulled    bool            `json:"pulled"`    // wt.envPull ran there first
	Files     []string        `json:"files"`     // the env files copied (gitignored .env* at main minus the deny list)
	Refreshed int             `json:"refreshed"` // linked worktrees written
	Missing   []string        `json:"missing"`   // registered worktrees whose directory is gone, skipped
	Worktrees []WTEnvWorktree `json:"worktrees"`
}

// WTEnvWorktree is one refreshed worktree.
type WTEnvWorktree struct {
	Path      string   `json:"path"`
	Copied    []string `json:"copied"`
	Rewritten []string `json:"rewritten"` // .env.local keys rewritten for its port block
	Skipped   []string `json:"skipped"`   // symlinked targets left alone
}
