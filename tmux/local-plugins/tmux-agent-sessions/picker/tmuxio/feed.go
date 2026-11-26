package tmuxio

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"agentpicker/state"
)

// Remote thread rows (docs/tasks/remote-thread-mirroring.md, D14, D17;
// P2 plan W8): the laptop client of tmux-remote-workspaces mirrors the
// authority's thread list into <thread-mirror state dir>/feed.json,
// replacing it atomically (class Feed in libexec/threads/control_plane.py).
// The picker reads it as it reads owned/*/record.json (D111 precedent): one
// file read per snapshot, no process, no ssh, no watchman, so the open
// budget holds. The file exists only while thread_mirroring.mode is shadow
// (or control later); a missing, unreadable, truncated or foreign file is
// the off signal and means zero thread rows, never an error. The picker
// reads no config to decide.

// thisHost is this machine's host alias in the feed: the laptop (I3).
const thisHost = "laptop"

// Feed identity the picker accepts.
const (
	feedSchema  = "thread-mirror-v2/feed"
	feedVersion = 1
	// feedMaxBytes bounds the read: a feed is a few KiB per thread.
	feedMaxBytes = 16 << 20
	// defaultHeartbeat is used when the feed names no usable interval.
	defaultHeartbeat = 60
)

// threadIDRE is the shape a thread id must have: it ends up in an rw
// argv and a popup command, so an odd id is dropped with its row.
var threadIDRE = regexp.MustCompile(`^[0-9A-Za-z][0-9A-Za-z._-]{0,127}$`)

// feedStateDir is the thread mirror state dir, resolved as rwthreads.py's
// Env does: THREAD_MIRROR_STATE_DIR, else $XDG_STATE_HOME (or
// ~/.local/state)/thread-mirror-v2.
func feedStateDir() string {
	if d := os.Getenv("THREAD_MIRROR_STATE_DIR"); d != "" {
		return d
	}
	base := os.Getenv("XDG_STATE_HOME")
	if base == "" {
		base = filepath.Join(os.Getenv("HOME"), ".local/state")
	}
	return filepath.Join(base, "thread-mirror-v2")
}

// feedFile is feed.json. Rows stay raw so one malformed row drops only
// itself.
type feedFile struct {
	Schema           string            `json:"schema"`
	Version          int               `json:"version"`
	Revision         int64             `json:"revision"`
	ReceivedAt       string            `json:"received_at"`
	ConfirmedAt      string            `json:"confirmed_at"`
	HeartbeatSeconds float64           `json:"heartbeat_seconds"`
	Threads          []json.RawMessage `json:"threads"`
}

// feedRow is the part of a list row (control_plane.build_list) the picker
// uses.
type feedRow struct {
	ThreadID         string          `json:"thread_id"`
	Provider         string          `json:"provider"`
	Root             string          `json:"root"`
	RootID           string          `json:"root_id"`
	Controller       string          `json:"controller"`
	Status           *string         `json:"status"`
	StatusAgeSeconds *float64        `json:"status_age_seconds"`
	LastActivityAt   string          `json:"last_activity_at"`
	Pinned           bool            `json:"pinned"`
	RootPinned       bool            `json:"root_pinned"`
	Pending          json.RawMessage `json:"pending"`
	Error            *struct {
		Code string `json:"code"`
	} `json:"error"`
	StatusOnly  bool `json:"status_only"`
	Generations struct {
		Source       struct{ Available bool } `json:"source"`
		Conversation struct{ Available bool } `json:"conversation"`
	} `json:"generations"`
}

// feedData is one read of the feed.
type feedData struct {
	info state.FeedInfo
	rows []feedRow
}

// readFeed reads feed.json, nil when there is no usable feed.
func readFeed() *feedData {
	path := filepath.Join(feedStateDir(), "feed.json")
	fi, err := os.Stat(path)
	if err != nil || !fi.Mode().IsRegular() || fi.Size() > feedMaxBytes {
		return nil
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	return parseFeed(b)
}

// parseFeed decodes a feed. Anything that is not exactly a version-1 feed
// (invalid or truncated JSON, another schema or version, a non-list
// threads) is nil.
func parseFeed(b []byte) *feedData {
	var f feedFile
	if json.Unmarshal(b, &f) != nil || f.Schema != feedSchema || f.Version != feedVersion {
		return nil
	}
	hb := int64(f.HeartbeatSeconds)
	if hb <= 0 {
		hb = defaultHeartbeat
	}
	d := &feedData{info: state.FeedInfo{
		Revision:         f.Revision,
		ReceivedAt:       parseFeedTime(f.ReceivedAt),
		ConfirmedAt:      parseFeedTime(f.ConfirmedAt),
		HeartbeatSeconds: hb,
	}}
	for _, raw := range f.Threads {
		var r feedRow
		if json.Unmarshal(raw, &r) == nil {
			d.rows = append(d.rows, r)
		}
	}
	return d
}

// parseFeedTime reads an RFC 3339 time (the feed writes UTC with
// milliseconds) as epoch seconds, 0 when absent or malformed.
func parseFeedTime(s string) int64 {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return 0
	}
	return t.Unix()
}

// threadStatus maps the feed's canonical status to the picker's state.
func threadStatus(s *string) state.State {
	if s == nil {
		return state.StateNone
	}
	switch *s {
	case "working":
		return state.StateWorking
	case "awaiting":
		return state.StateAwaiting
	case "done":
		return state.StateDone
	}
	return state.StateNone
}

// pendingKind names a pending record: its kind (or action, or type) field
// when it is an object carrying one, else "pending"; "" for none.
func pendingKind(raw json.RawMessage) string {
	if len(raw) == 0 || string(raw) == "null" {
		return ""
	}
	var o map[string]any
	if json.Unmarshal(raw, &o) == nil {
		for _, k := range []string{"kind", "action", "type"} {
			if s, ok := o[k].(string); ok && s != "" {
				return s
			}
		}
	}
	return "pending"
}

// attachThreads gives snap the feed's remote thread rows, as of snap.Now.
//
// A thread appears when its controller is another host (the feed's rows
// whose controller is this host, "laptop", run in a pane here) and no pane
// on this server already shows it. The picker holds no agent session id for
// a pane (agent-state publishes @agent_kind, @agent_pid, @agent_name and
// the like, never a session id), so a feed binding's session_id cannot be
// matched. The rule, documented in docs/tmux-agent-sessions.md: a remote
// thread is "already here" when a remote pane (rw: @remote-host or an
// owned @rw-root-id) with an agent of the thread's provider has its
// directory at or under $HOME/<root>. Controller == laptop rows never show,
// which already covers every thread with a local pane.
//
// A thread's root resolves to $HOME/<root>; the row goes under the
// discovered worktree at that path (or the deepest one holding it), else it
// is bare. A nil feed leaves the snapshot without threads.
func attachThreads(snap *state.Snapshot, fd *feedData, home string) {
	if fd == nil {
		return
	}
	info := fd.info
	info.Stale = true // unknown confirmation counts as stale
	confirmed := info.ConfirmedAt
	if confirmed == 0 {
		confirmed = info.ReceivedAt
	}
	feedAge := int64(0)
	if confirmed != 0 {
		feedAge = max(0, snap.Now-confirmed)
		info.Stale = feedAge > 2*info.HeartbeatSeconds
	}
	snap.Feed = &info

	base := info.ReceivedAt
	if base == 0 {
		base = snap.Now
	}
	for _, r := range fd.rows {
		if !threadIDRE.MatchString(r.ThreadID) || r.Controller == "" || r.Controller == thisHost {
			continue
		}
		abs := ""
		if rel := cleanRoot(r.Root); rel != "" && home != "" {
			abs = filepath.Join(home, rel)
		}
		if abs != "" && hasRemotePane(snap, abs, r.Provider) {
			continue
		}
		t := &state.RemoteThread{
			ID:                r.ThreadID,
			Provider:          r.Provider,
			Root:              r.Root,
			RootID:            r.RootID,
			Controller:        r.Controller,
			Status:            threadStatus(r.Status),
			LastActivityAt:    parseFeedTime(r.LastActivityAt),
			Pinned:            r.Pinned,
			RootPinned:        r.RootPinned,
			Pending:           pendingKind(r.Pending),
			SourceReady:       r.Generations.Source.Available,
			ConversationReady: r.Generations.Conversation.Available,
			StatusOnly:        r.StatusOnly,
			Stale:             info.Stale,
			FeedAge:           feedAge,
		}
		if r.Error != nil {
			t.ErrorCode = r.Error.Code
		}
		if t.Status != state.StateNone && r.StatusAgeSeconds != nil {
			t.StateAt = base - int64(*r.StatusAgeSeconds)
		}
		if abs != "" {
			t.Worktree = worktreeHolding(snap.Worktrees, abs)
		}
		snap.Threads = append(snap.Threads, t)
	}
	sort.SliceStable(snap.Threads, func(i, j int) bool {
		return snap.Threads[i].LastActivityAt < snap.Threads[j].LastActivityAt
	})
}

// cleanRoot is a feed root as a clean home-relative path, "" when it is
// empty, absolute or climbs out of home.
func cleanRoot(root string) string {
	if root == "" || strings.HasPrefix(root, "/") {
		return ""
	}
	c := filepath.Clean(root)
	if c == "." || c == ".." || strings.HasPrefix(c, "../") {
		return ""
	}
	return c
}

// worktreeHolding is the worktree whose root is abs, else the deepest
// worktree enclosing it, nil for none.
func worktreeHolding(wts []*state.Worktree, abs string) *state.Worktree {
	var best *state.Worktree
	for _, t := range wts {
		root := filepath.Clean(t.Root)
		if root != abs && !strings.HasPrefix(abs, root+"/") {
			continue
		}
		if best == nil || len(root) > len(filepath.Clean(best.Root)) {
			best = t
		}
	}
	return best
}

// hasRemotePane reports the duplicate rule: a remote pane running an agent
// of provider with its directory at or under root.
func hasRemotePane(snap *state.Snapshot, root, provider string) bool {
	under := func(d string) bool {
		d = filepath.Clean(d)
		return d == root || strings.HasPrefix(d, root+"/")
	}
	for _, s := range snap.Sessions {
		for _, w := range s.Windows {
			for _, p := range w.Panes {
				if !p.Remote || p.AgentKind == "" || p.AgentKind != provider {
					continue
				}
				if (p.Dir() != "" && under(p.Dir())) || (p.Path != "" && under(p.Path)) {
					return true
				}
			}
		}
	}
	return false
}
