package ui

import (
	"bytes"
	"slices"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"

	"agentpicker/state"
)

// Remote thread rows (D14, W8): inspection rows from the laptop client's
// feed. Rows under their worktree or bare, the status chip and age, the
// grey stale marker, one key (ctrl-v / C-a v view), and nothing else.

const (
	thUnder = "aaaaaaaa-1111-4111-8111-111111111111" // under /dev/roll-hiring
	thCur   = "cccccccc-3333-4333-8333-333333333333" // under /dev/dotfiles, the current worktree
	thBare  = "bbbbbbbb-2222-4222-8222-222222222222" // no worktree here
)

// threadSnap is the worktree fixture plus three remote threads.
func threadSnap(stale bool) *state.Snapshot {
	snap := wtFixture()
	byRoot := map[string]*state.Worktree{}
	for _, t := range snap.Worktrees {
		byRoot[t.Root] = t
	}
	th := func(id, provider, root, controller string, st state.State, ago, active int64, wt *state.Worktree) *state.RemoteThread {
		return &state.RemoteThread{
			ID: id, Provider: provider, Root: root, Controller: controller,
			Status: st, StateAt: now - ago, LastActivityAt: now - active, Worktree: wt,
			SourceReady: true, Stale: stale, FeedAge: 5,
		}
	}
	snap.Threads = []*state.RemoteThread{
		th(thBare, "pi", "Developer/elsewhere", "mini", state.StateDone, 90, 5000, nil),
		th(thUnder, "claude", "dev/roll-hiring", "mini", state.StateWorking, 720, 800, byRoot["/dev/roll-hiring"]),
		th(thCur, "claude", "dev/dotfiles", "mini", state.StateAwaiting, 30, 100, byRoot["/dev/dotfiles"]),
	}
	snap.Feed = &state.FeedInfo{HeartbeatSeconds: 60, Stale: stale}
	return snap
}

func newThreadTest(t *testing.T, stale bool) (model, *fakeActions) {
	f := &fakeActions{next: threadSnap(stale)}
	return resize(newModel(f, threadSnap(stale), nil), 120, 36), f
}

// onThread moves the cursor to the thread row id, from the top down.
func onThread(t *testing.T, m model, id string) model {
	t.Helper()
	for range 20 {
		m = send(t, m, "ctrl+p")
	}
	for range 20 {
		if m.thread() != nil && m.thread().ID == id {
			return m
		}
		m = send(t, m, "ctrl+n")
	}
	t.Fatalf("thread %s not reachable; at %s", id, rowRoot(m))
	return m
}

func TestThreadRowOrder(t *testing.T) {
	m, _ := newThreadTest(t, false)
	m = send(t, m, "ctrl+b") // All worktrees scope: unopened worktrees show too
	got := matchRoots(m)
	want := []string{
		"thread:" + thBare, "/dev/content-engine-9", "/dev/yap-trial", "$3", "/dev/content-engine-7",
		"/dev/content-engine-5", "/dev/content-engine-1", "/dev/roll-hiring", "thread:" + thUnder,
		"/dev/dotfiles", "thread:" + thCur,
	}
	if !slices.Equal(got, want) {
		t.Errorf("rows\n got %v\nwant %v", got, want)
	}
	if m.countText() != "11/11" {
		t.Errorf("count = %s", m.countText())
	}
}

// The list opens on the row before the current one, never on a thread
// row: the current worktree has one under it.
func TestThreadOpenCursor(t *testing.T) {
	m, _ := newThreadTest(t, false)
	if got := rowRoot(m); got != "/dev/roll-hiring" {
		t.Errorf("opens on %s, want the row before the current worktree's group", got)
	}
	// Without a thread under the current worktree it is the plain rule.
	snap := threadSnap(false)
	snap.Threads = snap.Threads[:2]
	m = resize(newModel(&fakeActions{}, snap, nil), 120, 36)
	if got := rowRoot(m); got != "/dev/roll-hiring" {
		t.Errorf("opens on %s: a thread row never holds the cursor at open", got)
	}
	// No thread rows at all: unchanged.
	m = resize(newModel(&fakeActions{}, wtFixture(), nil), 120, 36)
	if got := rowRoot(m); got != "/dev/roll-hiring" {
		t.Errorf("opens on %s", got)
	}
}

// The thread row shows provider, short id and root; a worktree under it
// has the arrow, a bare row does not; one status chip with its word and
// age; the remote marker; no agents or memory section.
func TestThreadRowContent(t *testing.T) {
	m, _ := newThreadTest(t, false)
	m = onThread(t, m, thUnder)
	lines := m.renderList()
	var line string
	for _, l := range lines {
		if strings.Contains(l, "aaaaaaaa") {
			line = ansi.Strip(l)
		}
	}
	if line == "" {
		t.Fatalf("row not shown:\n%s", ansi.Strip(strings.Join(lines, "\n")))
	}
	for _, want := range []string{"↳", "claude aaaaaaaa dev/roll-hiring", "Working 12m", "remote"} {
		if !strings.Contains(line, want) {
			t.Errorf("row %q lacks %q", line, want)
		}
	}
	if strings.Contains(line, botIcon) || strings.Contains(line, "stale") {
		t.Errorf("row %q has an agents section or a stale marker", line)
	}
	for _, l := range lines {
		if width(l) != 120 {
			t.Errorf("width %d: %q", width(l), ansi.Strip(l))
		}
	}
	bare := m.listRow(m.rows[slices.IndexFunc(m.rows, func(r state.Row) bool { return r.RowID() == "thread:"+thBare })], nil, false)
	if strings.Contains(bare.repo, "↳") || width(bare.repo) != badgeCodeW || bare.name != "pi bbbbbbbb Developer/elsewhere" {
		t.Errorf("bare row = %+v", bare)
	}
	if got := len(bare.rawChips); got != 1 || !strings.Contains(ansi.Strip(bare.rawChips[0]), "Done 1m") {
		t.Errorf("bare chips = %q", bare.rawChips)
	}
}

// The stale marker is grey and on every thread row, only while the feed is
// stale; the preview says so too.
func TestThreadStaleMarker(t *testing.T) {
	for _, stale := range []bool{false, true} {
		m, _ := newThreadTest(t, stale)
		n := 0
		for _, r := range m.rows {
			th, ok := r.(*state.RemoteThread)
			if !ok {
				continue
			}
			n++
			found := false
			for _, mk := range m.listRow(r, nil, false).markers {
				if mk.text == staleWord {
					found = true
					if mk.fg != cOverlay0 {
						t.Errorf("stale marker colour %s, want the grey overlay", mk.fg)
					}
				}
			}
			if found != stale {
				t.Errorf("%s: stale marker = %v, feed stale = %v", th.ID, found, stale)
			}
		}
		if n != 3 {
			t.Errorf("%d thread rows", n)
		}
		m = onThread(t, m, thUnder)
		if got := strings.Contains(ansi.Strip(m.renderPreview()), "feed stale"); got != stale {
			t.Errorf("preview stale = %v, want %v: %q", got, stale, ansi.Strip(m.renderPreview()))
		}
	}
}

// The preview heads the grid area for a thread row and holds its facts.
func TestThreadPreview(t *testing.T) {
	m, _ := newThreadTest(t, false)
	m = onThread(t, m, thUnder)
	p := ansi.Strip(m.renderPreview())
	for _, want := range []string{"~/dev/roll-hiring", "on mini", "source ✓", "chat –", "feed 5s", "ctrl-v view"} {
		if !strings.Contains(p, want) {
			t.Errorf("preview %q lacks %q", p, want)
		}
	}
	if width(m.renderPreview()) != 120 {
		t.Errorf("preview width %d", width(m.renderPreview()))
	}
	if m.previewH() != 2 || len(m.cards) != 0 {
		t.Errorf("previewH %d, %d cards", m.previewH(), len(m.cards))
	}
	m = onThread(t, m, thBare)
	if p := ansi.Strip(m.renderPreview()); !strings.Contains(p, "(not on this machine)") {
		t.Errorf("bare preview %q", p)
	}
	out := ansi.Strip(m.render())
	if len(strings.Split(out, "\n")) != 36 {
		t.Errorf("screen is %d lines", len(strings.Split(out, "\n")))
	}
}

// The only key: ctrl-v and C-a v view. The action runs after the key, not
// before: opening the picker, moving to the row and drawing call nothing.
func TestThreadViewKey(t *testing.T) {
	m, f := newThreadTest(t, false)
	m = onThread(t, m, thUnder)
	_ = m.render()
	expectCallList(t, f)
	m = send(t, m, "ctrl+v")
	expectCallList(t, f, "view-thread "+thUnder)
	if !m.quitting {
		t.Error("the picker closes after the view so its popup can open")
	}

	m, f = newThreadTest(t, false)
	m = onThread(t, m, thBare)
	m = send(t, m, "ctrl+a", "v")
	expectCallList(t, f, "view-thread "+thBare)

	// A failed view stays open and says why.
	m, f = newThreadTest(t, false)
	f.err = errFake
	m = onThread(t, m, thCur)
	m = send(t, m, "ctrl+v")
	if m.quitting || m.err == nil || len(f.calls) != 1 {
		t.Errorf("quitting=%v err=%v calls=%v", m.quitting, m.err, f.calls)
	}
}

// enter and T do nothing on a remote thread row: no session, no attach, no
// take, no window or rename, with or without a query; and every other
// lettered action is swallowed too.
func TestThreadKeysDoNothing(t *testing.T) {
	for _, id := range []string{thUnder, thCur, thBare} {
		m, f := newThreadTest(t, false)
		m = onThread(t, m, id)
		for _, keys := range [][]string{
			{"enter"},
			{"ctrl+a", "T"},
			{"ctrl+a", "enter"},
			{"ctrl+a", "s"}, {"ctrl+a", "w"}, {"ctrl+a", "r"}, {"ctrl+a", "R"}, {"ctrl+a", "q"}, {"ctrl+a", "Q"},
			{"ctrl+a", "c"}, {"ctrl+a", "C"}, {"ctrl+a", "x"}, {"ctrl+a", "D"}, {"ctrl+a", "e"}, {"ctrl+a", "E"},
			{"ctrl+s"}, {"ctrl+w"}, {"ctrl+q"}, {"ctrl+d"}, {"ctrl+x"}, {"ctrl+e"},
		} {
			m = send(t, m, keys...)
			if m.thread() == nil || m.thread().ID != id {
				t.Fatalf("%v left the thread row for %s", keys, rowRoot(m))
			}
			if m.pending != promptNone || m.quitting || m.err != nil || m.busy != "" {
				t.Fatalf("%v: pending=%v quitting=%v err=%v busy=%q", keys, m.pending, m.quitting, m.err, m.busy)
			}
		}
		expectCallList(t, f)
	}

	// With a query typed, enter used to create a session of that name.
	m, f := newThreadTest(t, false)
	m = send(t, m, "c", "l", "a", "u", "d", "e")
	if m.thread() == nil {
		t.Fatalf("query left %s", rowRoot(m))
	}
	m = send(t, m, "enter")
	expectCallList(t, f)
	if m.quitting {
		t.Error("enter on a thread row quit the picker")
	}
	// A bare T is a typed letter, as every bare letter is (D104): it edits
	// the query and acts on nothing.
	m, f = newThreadTest(t, false)
	m = onThread(t, m, thBare)
	m = send(t, m, "T")
	expectCallList(t, f)
}

// Moving works on thread rows, and ctrl-v on any other row is as unbound as
// it was.
func TestThreadMovesAndOtherRows(t *testing.T) {
	m, f := newThreadTest(t, false)
	m = onThread(t, m, thUnder)
	m = send(t, m, "ctrl+n")
	if got := rowRoot(m); got != "/dev/dotfiles" {
		t.Errorf("ctrl+n from the thread = %s", got)
	}
	m = send(t, m, "ctrl+v", "ctrl+a", "v", "ctrl+a", "T")
	expectCallList(t, f)
	if m.quitting {
		t.Error("ctrl-v on a worktree row did something")
	}
	for range 2 {
		m = send(t, m, "ctrl+n")
	}
	if got := rowRoot(m); got != "thread:"+thCur {
		t.Errorf("down to %s", got)
	}
	m = send(t, m, "ctrl+n") // clamps at the bottom
	if got := rowRoot(m); got != "thread:"+thCur {
		t.Errorf("clamp: %s", got)
	}
}

// The repo filter keeps a thread with its worktree's repo; a bare thread
// shows under All only. A query finds threads by provider, id or root.
func TestThreadFilters(t *testing.T) {
	m, _ := newThreadTest(t, false)
	m = send(t, m, "ctrl+b") // All worktrees scope: unopened worktrees show too
	m = send(t, m, "tab")    // first repo in tab order: the current worktree's, dotfiles
	got := matchRoots(m)
	if !slices.Equal(got, []string{"/dev/dotfiles", "thread:" + thCur}) {
		t.Errorf("dotfiles filter: %v", got)
	}
	m = send(t, m, "tab", "tab", "tab") // wraps back through All
	if m.repo != "" || len(matchRoots(m)) != 11 {
		t.Errorf("All: repo %q, %d rows", m.repo, len(matchRoots(m)))
	}
	m = send(t, m, "e", "l", "s", "e", "w", "h")
	if got := matchRoots(m); !slices.Equal(got, []string{"thread:" + thBare}) {
		t.Errorf("query elsewh: %v", got)
	}
}

// --list shows the thread rows in list order.
func TestListThreads(t *testing.T) {
	snap := threadSnap(true)
	var buf bytes.Buffer
	if err := List(&fakeActions{next: snap}, &buf); err != nil {
		t.Fatal(err)
	}
	out := buf.String()
	for _, want := range []string{
		"thread\t" + thBare + "\tpi\tDeveloper/elsewhere\tmini\tfinished\t-\tstale\n",
		"thread\t" + thUnder + "\tclaude\tdev/roll-hiring\tmini\tworking\troll-hiring\tstale\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("--list lacks %q:\n%s", want, out)
		}
	}
}

// Golden: the list rows with thread rows, plain and styled.
func TestGoldenThreadRows(t *testing.T) {
	for _, stale := range []bool{false, true} {
		snap := threadSnap(stale)
		m := resize(newModel(&fakeActions{next: snap}, snap, nil), 120, 36)
		var lines []string
		for i, r := range m.rows {
			lines = append(lines, renderRow(m.listRow(r, nil, false), m.memWidth(), 120, i == 1, now))
		}
		checkWidths(t, "thread rows", lines, 120)
		name := "thread_rows_120"
		if stale {
			name = "thread_rows_stale_120"
		}
		golden(t, name, plain(lines))
		if stale {
			golden(t, name+"_styled", strings.Join(lines, "\n")+"\n")
		}
	}
}
