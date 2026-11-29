package tmuxio

import (
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"agentpicker/state"
	"agentpicker/worktree"
)

// The feed is the laptop client's feed.json (control_plane.Feed): these
// tests write it into the scratch THREAD_MIRROR_STATE_DIR and read it the
// way Load does, with no process (W8, P2-P11, P2-P14).

// feedNow is the clock of the tests: epoch seconds, the picker's seam
// (Snapshot.Now is a parameter, never read inside attachThreads).
var feedNow = time.Date(2026, 11, 25, 12, 0, 0, 0, time.UTC).Unix()

func iso(epoch int64) string {
	return time.Unix(epoch, 0).UTC().Format("2006-01-02T15:04:05.000Z")
}

const (
	tidMini = "aaaaaaaa-1111-4111-8111-111111111111" // controlled by mini, root of a local worktree
	tidBare = "bbbbbbbb-2222-4222-8222-222222222222" // controlled by mini, no root here
	tidHere = "cccccccc-3333-4333-8333-333333333333" // controlled by the laptop
	tidPane = "dddddddd-4444-4444-8444-444444444444" // mini-controlled, shown by a remote pane here
)

// threadRow is one list row as control_plane.build_list writes it.
func threadRow(id, provider, root, controller, status string, age int, active int64) string {
	st := "null"
	if status != "" {
		st = fmt.Sprintf("%q", status)
	}
	return fmt.Sprintf(`{"thread_id":%q,"provider":%q,"root":%q,"root_id":"r-%s","controller":%q,"control_epoch":1,`+
		`"status":%s,"status_age_seconds":%d,"last_activity_at":%q,"pinned":false,"root_pinned":false,"pending":null,"error":null,`+
		`"caller_tag":null,"bindings":[{"host":%q,"provider":%q,"session_id":"s-%s"}],"pane":null,"status_only":false,`+
		`"never_mirror_entry":null,"generations":{"source":{"available":true,"generation_id":"g1"},"conversation":{"available":false}}}`,
		id, provider, root, tag4(id), controller, st, age, iso(active), controller, provider, tag4(id))
}

func feedJSON(received, confirmed int64, heartbeat int, rows ...string) string {
	return fmt.Sprintf(`{"schema":"thread-mirror-v2/feed","version":1,"revision":7,"received_at":%q,"confirmed_at":%q,`+
		`"authority":"mini","heartbeat_seconds":%d,"laptop_heartbeat":null,"threads":[%s]}`,
		iso(received), iso(confirmed), heartbeat, strings.Join(rows, ","))
}

func writeFeed(t *testing.T, body string) {
	t.Helper()
	if err := os.MkdirAll(feedDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(feedDir, "feed.json"), []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
}

// standardFeed has three remote-controlled threads (one under a worktree,
// one bare, one whose root only a remote pane shows) and one laptop thread.
func standardFeed(received, confirmed int64) string {
	return feedJSON(received, confirmed, 60,
		threadRow(tidMini, "claude", "Developer/dotfiles", "mini", "working", 120, feedNow-300),
		threadRow(tidBare, "pi", "Developer/elsewhere", "mini", "done", 10, feedNow-100),
		threadRow(tidHere, "claude", "Developer/dotfiles", "laptop", "working", 5, feedNow-10),
		threadRow(tidPane, "claude", "Developer/owned", "mini", "awaiting", 30, feedNow-50),
	)
}

func feedEntries() []worktree.Entry {
	h := homeDir
	return []worktree.Entry{
		{Info: worktree.Info{Root: h + "/Developer/dotfiles", Repo: "dotfiles", Branch: "main"}, Name: "dotfiles"},
		{Info: worktree.Info{Root: h + "/Developer/owned", Repo: "owned", Branch: "main"}, Name: "owned"},
	}
}

func threadIDs(s *state.Snapshot) []string {
	var ids []string
	for _, th := range s.Threads {
		ids = append(ids, th.ID)
	}
	return ids
}

func TestParseFeedValid(t *testing.T) {
	fd := parseFeed([]byte(standardFeed(feedNow-5, feedNow-5)))
	if fd == nil || len(fd.rows) != 4 {
		t.Fatalf("feed = %+v", fd)
	}
	if fd.info.Revision != 7 || fd.info.HeartbeatSeconds != 60 || fd.info.ConfirmedAt != feedNow-5 {
		t.Errorf("info = %+v", fd.info)
	}
}

// Anything that is not exactly a version-1 feed is no feed: zero rows,
// never an error.
func TestParseFeedRejects(t *testing.T) {
	good := standardFeed(feedNow, feedNow)
	for name, body := range map[string]string{
		"empty":             "",
		"not json":          "{not json",
		"truncated":         good[:len(good)/2],
		"partial row list":  good[:len(good)-12],
		"array":             "[]",
		"wrong schema":      strings.Replace(good, "thread-mirror-v2/feed", "thread-mirror-v2/other", 1),
		"no schema":         `{"version":1,"threads":[]}`,
		"version 2":         strings.Replace(good, `"version":1`, `"version":2`, 1),
		"string version":    strings.Replace(good, `"version":1`, `"version":"1"`, 1),
		"threads not list":  strings.Replace(good, `"threads":[`, `"threads":{"x":[`, 1) + "}",
		"threads is string": `{"schema":"thread-mirror-v2/feed","version":1,"threads":"x"}`,
		"binary":            "\x00\x01\x02",
	} {
		if fd := parseFeed([]byte(body)); fd != nil {
			t.Errorf("%s: parsed %+v", name, fd)
		}
	}
}

// One malformed row drops only itself.
func TestParseFeedBadRow(t *testing.T) {
	body := feedJSON(feedNow, feedNow, 60,
		threadRow(tidMini, "claude", "Developer/dotfiles", "mini", "working", 1, feedNow),
		`{"thread_id":7}`, `"junk"`, `null`)
	fd := parseFeed([]byte(body))
	if fd == nil {
		t.Fatal("feed rejected")
	}
	snap := &state.Snapshot{Now: feedNow}
	attachThreads(snap, fd, homeDir)
	if got := threadIDs(snap); !reflect.DeepEqual(got, []string{tidMini}) {
		t.Errorf("threads = %v", got)
	}
}

func TestReadFeedMissing(t *testing.T) {
	reset(t)
	if fd := readFeed(); fd != nil {
		t.Errorf("missing file read as %+v", fd)
	}
	// A directory where the file should be, and an oversized file: no feed.
	if err := os.MkdirAll(filepath.Join(feedDir, "feed.json"), 0o700); err != nil {
		t.Fatal(err)
	}
	if fd := readFeed(); fd != nil {
		t.Errorf("directory read as %+v", fd)
	}
}

func TestReadFeedPartialFile(t *testing.T) {
	reset(t)
	good := standardFeed(feedNow, feedNow)
	writeFeed(t, good[:len(good)*2/3])
	if fd := readFeed(); fd != nil {
		t.Errorf("partially replaced file read as %+v", fd)
	}
	writeFeed(t, good)
	if fd := readFeed(); fd == nil || len(fd.rows) != 4 {
		t.Errorf("good file read as %+v", fd)
	}
}

// A nil feed (thread mirroring off) leaves the snapshot without rows.
func TestAttachNilFeed(t *testing.T) {
	snap := &state.Snapshot{Now: feedNow}
	attachThreads(snap, nil, homeDir)
	if snap.Feed != nil || len(snap.Threads) != 0 {
		t.Errorf("snapshot = %+v", snap)
	}
}

// Placement: a thread whose root exists here goes under that worktree, any
// other is bare. Rows whose controller is this host (laptop) never show.
func TestAttachPlacement(t *testing.T) {
	snap := &state.Snapshot{Now: feedNow}
	snap.Worktrees = buildWorktrees(feedEntries(), nil)
	attachThreads(snap, parseFeed([]byte(standardFeed(feedNow-5, feedNow-5))), homeDir)
	// tidHere is laptop-controlled; tidPane has no remote pane in this snapshot.
	if got := threadIDs(snap); len(got) != 3 {
		t.Fatalf("threads = %v", got)
	}
	by := map[string]*state.RemoteThread{}
	for _, th := range snap.Threads {
		by[th.ID] = th
	}
	if by[tidHere] != nil {
		t.Error("a laptop-controlled thread showed")
	}
	if th := by[tidMini]; th == nil || th.Worktree == nil || th.Worktree.Root != homeDir+"/Developer/dotfiles" {
		t.Errorf("under-worktree thread = %+v", th)
	}
	if th := by[tidBare]; th == nil || th.Worktree != nil || th.Root != "Developer/elsewhere" {
		t.Errorf("bare thread = %+v", th)
	}
	// Oldest activity first.
	for i := 1; i < len(snap.Threads); i++ {
		if snap.Threads[i-1].LastActivityAt > snap.Threads[i].LastActivityAt {
			t.Errorf("not oldest first: %v", threadIDs(snap))
		}
	}
	mini := by[tidMini]
	if mini.Provider != "claude" || mini.Controller != "mini" || mini.Status != state.StateWorking ||
		!mini.SourceReady || mini.ConversationReady || mini.RootID != "r-aaaa" {
		t.Errorf("facts = %+v", mini)
	}
	// The row nests in the list directly under its worktree.
	rows := state.WithThreads(state.ListRows(snap.Worktrees, nil), snap.Threads)
	var ids []string
	for _, r := range rows {
		ids = append(ids, r.RowID())
	}
	// Bare rows first, then each worktree followed by its threads.
	ok := len(ids) == 5 && ids[0] == "thread:"+tidBare
	for i, id := range ids {
		if id == "thread:"+tidMini && (i == 0 || ids[i-1] != homeDir+"/Developer/dotfiles") {
			ok = false
		}
		if id == "thread:"+tidPane && (i == 0 || ids[i-1] != homeDir+"/Developer/owned") {
			ok = false
		}
	}
	if !ok {
		t.Errorf("rows = %v", ids)
	}
}

// A root that is not a clean home-relative path never resolves to a path.
func TestAttachUnsafeRoots(t *testing.T) {
	body := feedJSON(feedNow, feedNow, 60,
		threadRow(tidMini, "claude", "../../etc", "mini", "working", 1, feedNow),
		threadRow(tidBare, "claude", "/etc", "mini", "working", 1, feedNow),
		threadRow(tidPane, "claude", "", "mini", "working", 1, feedNow),
		threadRow("../evil", "claude", "Developer/dotfiles", "mini", "working", 1, feedNow),
		threadRow("a b", "claude", "Developer/dotfiles", "mini", "working", 1, feedNow),
		threadRow("", "claude", "Developer/dotfiles", "mini", "working", 1, feedNow),
	)
	snap := &state.Snapshot{Now: feedNow}
	snap.Worktrees = buildWorktrees(append(feedEntries(), worktree.Entry{Info: worktree.Info{Root: "/etc", Repo: "x"}, Name: "etc"}), nil)
	attachThreads(snap, parseFeed([]byte(body)), homeDir)
	if got := threadIDs(snap); len(got) != 3 {
		t.Fatalf("threads = %v (ids with a path, a space or nothing are dropped)", got)
	}
	for _, th := range snap.Threads {
		if th.Worktree != nil {
			t.Errorf("%s resolved to worktree %s", th.ID, th.Worktree.Root)
		}
	}
}

// A thread in a subdirectory of a worktree belongs to the deepest one.
func TestAttachEnclosingWorktree(t *testing.T) {
	body := feedJSON(feedNow, feedNow, 60, threadRow(tidMini, "claude", "Developer/dotfiles/sub/dir", "mini", "working", 1, feedNow))
	snap := &state.Snapshot{Now: feedNow}
	snap.Worktrees = buildWorktrees(feedEntries(), nil)
	attachThreads(snap, parseFeed([]byte(body)), homeDir)
	if th := snap.Threads[0]; th.Worktree == nil || th.Worktree.Name != "dotfiles" {
		t.Errorf("worktree = %+v", th.Worktree)
	}
}

// remotePane is a window of one pane, wired into a snapshot's sessions.
func remotePaneSnap(remote bool, kind, dir string) *state.Snapshot {
	p := &state.Pane{ID: "%1", Remote: remote, AgentKind: kind, Path: dir}
	w := &state.Window{ID: "@1", Panes: []*state.Pane{p}}
	s := &state.Session{ID: "$1", Windows: []*state.Window{w}}
	p.Window, w.Session = w, s
	return &state.Snapshot{Sessions: []*state.Session{s}, Now: feedNow}
}

// Duplicate suppression: the picker holds no agent session id for a pane,
// so a thread is "already here" when a remote pane running an agent of its
// provider has its directory at or under $HOME/<root>. A local pane, an
// agent of another provider, or another directory leaves the row.
func TestAttachDuplicateSuppression(t *testing.T) {
	owned := homeDir + "/Developer/owned"
	feed := parseFeed([]byte(feedJSON(feedNow, feedNow, 60,
		threadRow(tidPane, "claude", "Developer/owned", "mini", "awaiting", 30, feedNow-50))))
	cases := []struct {
		name   string
		remote bool
		kind   string
		dir    string
		hidden bool
	}{
		{"remote pane, same provider, at the root", true, "claude", owned, true},
		{"remote pane, same provider, below the root", true, "claude", owned + "/src/x", true},
		{"remote pane, other provider", true, "pi", owned, false},
		{"remote pane without an agent", true, "", owned, false},
		{"local pane, same provider", false, "claude", owned, false},
		{"remote pane, sibling directory", true, "claude", owned + "-2", false},
		{"remote pane, parent directory", true, "claude", homeDir + "/Developer", false},
	}
	for _, c := range cases {
		snap := remotePaneSnap(c.remote, c.kind, c.dir)
		attachThreads(snap, feed, homeDir)
		if hidden := len(snap.Threads) == 0; hidden != c.hidden {
			t.Errorf("%s: hidden = %v, want %v", c.name, hidden, c.hidden)
		}
	}
	// The agent's own working directory counts (a pane whose agent moved).
	snap := remotePaneSnap(true, "claude", "/elsewhere")
	snap.Sessions[0].Windows[0].Panes[0].State = state.StateWorking
	snap.Sessions[0].Windows[0].Panes[0].AgentCwd = owned + "/deep"
	attachThreads(snap, feed, homeDir)
	if len(snap.Threads) != 0 {
		t.Error("an agent cwd under the root did not suppress the thread")
	}
}

// Stale: confirmed_at older than two heartbeats, by the snapshot's own
// clock. Age: status_age_seconds grows by the time since the client
// received the snapshot.
func TestAttachStaleAndAge(t *testing.T) {
	row := threadRow(tidMini, "claude", "Developer/dotfiles", "mini", "working", 120, feedNow-300)
	for _, c := range []struct {
		name      string
		confirmed int64
		stale     bool
	}{
		{"just confirmed", feedNow, false},
		{"one heartbeat old", feedNow - 60, false},
		{"exactly two heartbeats", feedNow - 120, false},
		{"over two heartbeats", feedNow - 121, true},
		{"long ago", feedNow - 86400, true},
	} {
		snap := &state.Snapshot{Now: feedNow}
		attachThreads(snap, parseFeed([]byte(feedJSON(feedNow-600, c.confirmed, 60, row))), homeDir)
		th := snap.Threads[0]
		if th.Stale != c.stale || snap.Feed.Stale != c.stale {
			t.Errorf("%s: stale = %v/%v, want %v", c.name, th.Stale, snap.Feed.Stale, c.stale)
		}
		if th.FeedAge != feedNow-c.confirmed {
			t.Errorf("%s: feed age %d", c.name, th.FeedAge)
		}
		// Received 600 s ago with the status 120 s old then: it began 720 s ago.
		if th.StateAt != feedNow-720 {
			t.Errorf("%s: state began %d s ago, want 720", c.name, feedNow-th.StateAt)
		}
	}
	// The same feed read later is staler: the clock is the snapshot's.
	fd := parseFeed([]byte(feedJSON(feedNow, feedNow, 60, row)))
	snap := &state.Snapshot{Now: feedNow + 500}
	attachThreads(snap, fd, homeDir)
	if !snap.Threads[0].Stale {
		t.Error("a feed confirmed 500 s ago is not stale")
	}
	// No usable confirmation time: stale, so nothing looks fresh by accident.
	snap = &state.Snapshot{Now: feedNow}
	attachThreads(snap, parseFeed([]byte(`{"schema":"thread-mirror-v2/feed","version":1,"heartbeat_seconds":60,"threads":[`+row+`]}`)), homeDir)
	if len(snap.Threads) != 1 || !snap.Threads[0].Stale {
		t.Errorf("no timestamps: %+v", snap.Threads)
	}
	// A missing heartbeat interval falls back to a minute.
	snap = &state.Snapshot{Now: feedNow}
	attachThreads(snap, parseFeed([]byte(feedJSON(feedNow, feedNow-100, 0, row))), homeDir)
	if snap.Feed.HeartbeatSeconds != 60 || snap.Threads[0].Stale {
		t.Errorf("default heartbeat: %+v stale=%v", snap.Feed, snap.Threads[0].Stale)
	}
}

// Statuses, pending, error and generation facts come through.
func TestAttachFacts(t *testing.T) {
	body := feedJSON(feedNow, feedNow, 60,
		`{"thread_id":"t1","provider":"claude","root":"Developer/a","controller":"mini","status":null,"status_age_seconds":null,`+
			`"last_activity_at":null,"pinned":true,"root_pinned":true,"pending":{"kind":"take","to":"laptop"},`+
			`"error":{"code":"first_generation_over_cap","message":"m","details":{"bytes":9,"cap":1,"contributors":[]}},`+
			`"status_only":true,"generations":{"source":{"available":false},"conversation":{"available":true}}}`,
		`{"thread_id":"t2","provider":"pi","root":"Developer/b","controller":"mini","status":"awaiting","status_age_seconds":4,"pending":"x"}`,
		`{"thread_id":"t3","provider":"pi","root":"Developer/c","controller":"mini","status":"bogus"}`)
	snap := &state.Snapshot{Now: feedNow}
	attachThreads(snap, parseFeed([]byte(body)), homeDir)
	by := map[string]*state.RemoteThread{}
	for _, th := range snap.Threads {
		by[th.ID] = th
	}
	t1, t2, t3 := by["t1"], by["t2"], by["t3"]
	if t1.Status != state.StateNone || t1.StateAt != 0 || !t1.Pinned || !t1.RootPinned || t1.Pending != "take" ||
		t1.ErrorCode != "first_generation_over_cap" || !t1.StatusOnly || t1.SourceReady || !t1.ConversationReady {
		t.Errorf("t1 = %+v", t1)
	}
	if t2.Status != state.StateAwaiting || t2.Pending != "pending" || t2.StateAt != feedNow-4 {
		t.Errorf("t2 = %+v", t2)
	}
	if t3.Status != state.StateNone {
		t.Errorf("t3 = %+v", t3)
	}
}

// Load reads the feed with one file read: the only processes are the
// tmux list-panes call and pane-mem it always made. No rw, ssh, watchman,
// python or wt (P2-P14, the open budget).
func TestLoadFeedSpawnsNothing(t *testing.T) {
	reset(t)
	fixture(t, "out-list-panes", loadRows(t))
	mem, _ := os.ReadFile("testdata/mem")
	fixture(t, "mem", string(mem))
	writeFeed(t, standardFeed(feedNow-5, feedNow-5))

	a := New("").(*actions)
	a.discovered = feedEntries()
	snap, err := a.Load()
	if err != nil {
		t.Fatal(err)
	}
	if got := threadIDs(snap); len(got) != 3 || snap.Feed == nil {
		t.Fatalf("threads = %v feed = %v", got, snap.Feed)
	}
	expectCalls(t, tmuxLog, argv("list-panes", "-a", "-F", listFormat))
	_, rows := parseRows("\n" + loadRows(t))
	expectCalls(t, memLog, memPIDs(rows))
	expectCalls(t, rwCmdLog)
	expectCalls(t, rwLog)
	expectCalls(t, wtLog)
	expectCalls(t, saveLog)
	if b, _ := os.ReadFile(spyLog); len(b) != 0 {
		t.Errorf("spawned: %s", b)
	}
}

// The same Load without a feed (mode off): no rows, no error, same calls.
func TestLoadNoFeed(t *testing.T) {
	reset(t)
	fixture(t, "out-list-panes", loadRows(t))
	snap, err := New("").Load()
	if err != nil {
		t.Fatal(err)
	}
	if snap.Feed != nil || len(snap.Threads) != 0 {
		t.Errorf("feed = %v threads = %v", snap.Feed, threadIDs(snap))
	}
	expectCalls(t, tmuxLog, argv("list-panes", "-a", "-F", listFormat))
	writeFeed(t, "{truncated")
	snap, err = New("").Load()
	if err != nil || snap.Feed != nil || len(snap.Threads) != 0 {
		t.Errorf("malformed feed: err = %v feed = %v threads = %v", err, snap.Feed, threadIDs(snap))
	}
}

// ViewThread is the only action that touches tmux for a thread: a detached
// run-shell that opens the popup once the picker exits. It runs rw only
// inside that popup, never itself.
func TestViewThread(t *testing.T) {
	reset(t)
	a := New("/dev/ttys042").(*actions)
	if err := a.ViewThread(tidMini); err != nil {
		t.Fatal(err)
	}
	got := calls(t, tmuxLog)
	if len(got) != 1 || len(got[0]) != 3 || got[0][0] != "run-shell" || got[0][1] != "-b" {
		t.Fatalf("tmux calls = %q", got)
	}
	script := got[0][2]
	for _, want := range []string{
		fmt.Sprintf("kill -0 %d", os.Getpid()),
		"display-popup -c '/dev/ttys042' -E -w 90% -h 85% ",
		shQuote(shQuote(rwBinary()) + " threads show " + shQuote(tidMini) + " | less -R"),
	} {
		if !strings.Contains(script, want) {
			t.Errorf("script %q lacks %q", script, want)
		}
	}
	for _, bad := range []string{"take", "handoff", "handback", "send", "mirror-now"} {
		if strings.Contains(script, bad) {
			t.Errorf("script mentions %q: %s", bad, script)
		}
	}
	expectCalls(t, rwCmdLog) // rw itself ran nothing
	if b, _ := os.ReadFile(spyLog); len(b) != 0 {
		t.Errorf("spawned: %s", b)
	}

	// No client: no -c. An id with shell syntax is refused before any call.
	reset(t)
	if err := New("").ViewThread(tidMini); err != nil {
		t.Fatal(err)
	}
	if s := calls(t, tmuxLog)[0][2]; strings.Contains(s, " -c ") {
		t.Errorf("no client but %q", s)
	}
	reset(t)
	for _, id := range []string{"", "a;rm -rf x", "$(x)", "a b", "../x", "'"} {
		if err := New("").ViewThread(id); err == nil {
			t.Errorf("%q accepted", id)
		}
	}
	expectCalls(t, tmuxLog)
}

func TestViewThreadNoRW(t *testing.T) {
	reset(t)
	t.Setenv("PATH", "/nonexistent")
	t.Setenv("HOME", t.TempDir())
	t.Setenv("AGENT_SESSIONS_RW", "")
	if err := New("").ViewThread(tidMini); err == nil || !strings.Contains(err.Error(), "rw is not installed") {
		t.Errorf("err = %v", err)
	}
}

// tag4 is the first four characters of id, or all of a shorter one.
func tag4(id string) string {
	if len(id) > 4 {
		return id[:4]
	}
	return id
}
