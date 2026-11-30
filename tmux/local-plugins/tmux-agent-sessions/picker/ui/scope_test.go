package ui

import (
	"reflect"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"

	"agentpicker/state"
)

func newScopeTest() (model, *fakeActions) {
	f := &fakeActions{next: wtFixture()}
	return resize(newModel(f, wtFixture(), nil), 120, 36), f
}

func TestSessionsScopeDefault(t *testing.T) {
	m, _ := newScopeTest()
	want := []string{"$3", "/dev/content-engine-5", "/dev/content-engine-1", "/dev/roll-hiring", "/dev/dotfiles"}
	if m.showUnopened || !reflect.DeepEqual(matchRoots(m), want) || m.countText() != "5/5" {
		t.Fatalf("default: all=%v rows=%v count=%s", m.showUnopened, matchRoots(m), m.countText())
	}
	if rowRoot(m) != "/dev/roll-hiring" || cardID(m) != "%agents.2" {
		t.Errorf("initial selection: %q %q", rowRoot(m), cardID(m))
	}
	if m.scopeText() != "Sessions · 3 unopened" || !strings.Contains(ansi.Strip(m.renderInput()), m.scopeText()) {
		t.Errorf("indicator: %q", ansi.Strip(m.renderInput()))
	}
	// Scope only hides rows. Missing, locked and unopened-only repos remain
	// discovered, badged and in the tab cycle.
	if len(m.rows) != 8 || len(m.snap.Worktrees) != 7 || len(m.repoOrder) != 3 {
		t.Errorf("discovery changed: rows=%d worktrees=%d repos=%v", len(m.rows), len(m.snap.Worktrees), m.repoOrder)
	}
	m.snap.Worktrees[1].Remote = true // remote ownership does not make a session
	if m.scopeText() != "Sessions · 3 unopened" {
		t.Errorf("remote unopened count: %q", m.scopeText())
	}
	m = send(t, m, "ctrl+b")
	if !m.showUnopened || m.scopeText() != "All worktrees · 3 unopened" || m.countText() != "8/8" {
		t.Errorf("all: %q %s", m.scopeText(), m.countText())
	}
	fresh := newModel(m.act, m.snap, nil)
	if fresh.showUnopened || fresh.countText() != "5/5" {
		t.Errorf("new run remembered scope: %v %s", fresh.showUnopened, fresh.countText())
	}
}

func TestScopeToggleFormsAndSelection(t *testing.T) {
	for _, keys := range [][]string{{"ctrl+b"}, {"ctrl+a", "b"}, {"ctrl+a", "ctrl+b"}} {
		t.Run(strings.Join(keys, " "), func(t *testing.T) {
			m, f := newScopeTest()
			m.repo, m.fullRepo = "content-engine-1", true
			m.query.SetValue("exp")
			m.resetList()
			m.sel = 2 // the edit window, not the default card
			rid, cid := rowRoot(m), cardID(m)
			for _, all := range []bool{true, false} {
				m = send(t, m, keys...)
				if m.showUnopened != all || m.armed || m.query.Value() != "exp" || m.repo != "content-engine-1" || !m.fullRepo {
					t.Fatalf("toggle: all=%v armed=%v query=%q repo=%q full=%v", m.showUnopened, m.armed, m.query.Value(), m.repo, m.fullRepo)
				}
				if rowRoot(m) != rid || cardID(m) != cid {
					t.Errorf("selection changed: %q %q, want %q %q", rowRoot(m), cardID(m), rid, cid)
				}
			}
			if f.loads != 0 || len(f.calls) != 0 {
				t.Errorf("toggle performed IO: loads=%d calls=%v", f.loads, f.calls)
			}
		})
	}
	m, _ := newScopeTest()
	m = send(t, m, "b")
	if m.showUnopened || m.query.Value() != "b" {
		t.Errorf("bare b: all=%v query=%q", m.showUnopened, m.query.Value())
	}
	m, _ = newScopeTest()
	m = send(t, m, "ctrl+b")
	m.query.SetValue("heavy")
	m.resetList()
	if rowRoot(m) != "/dev/content-engine-7" {
		t.Fatalf("bare selection: %q", rowRoot(m))
	}
	m = send(t, m, "ctrl+b")
	if m.row() != nil || len(m.cards) != 0 || m.countText() != "0/5" || m.query.Value() != "heavy" {
		t.Errorf("hidden selection: row=%v cards=%d count=%s query=%q", m.row(), len(m.cards), m.countText(), m.query.Value())
	}
	m = send(t, m, "ctrl+b")
	if rowRoot(m) != "/dev/content-engine-7" {
		t.Errorf("reveal query match: %q", rowRoot(m))
	}
	m, _ = newScopeTest()
	m = send(t, m, "ctrl+s", "ctrl+b")
	if m.showUnopened || m.pending != promptNewSession {
		t.Errorf("prompt dispatched toggle: all=%v pending=%v", m.showUnopened, m.pending)
	}
}

func TestScopeSearchAndRepoFilter(t *testing.T) {
	m, _ := newScopeTest()
	m = send(t, m, "m", "a", "i", "n")
	if want := []string{"/dev/content-engine-1", "/dev/dotfiles"}; !reflect.DeepEqual(matchRoots(m), want) || m.countText() != "2/5" {
		t.Errorf("Sessions query: %v %s", matchRoots(m), m.countText())
	}
	m = send(t, m, "ctrl+b")
	if len(m.matches) != 3 || m.countText() != "3/8" || m.scopeText() != "All worktrees · 3 unopened" {
		t.Errorf("all query: %v %s %q", matchRoots(m), m.countText(), m.scopeText())
	}
	m = send(t, m, "ctrl+b", "tab", "tab", "tab") // unopened-only yap-trial
	if m.repo != "yap-trial" || m.countText() != "0/0" || m.scopeText() != "Sessions · 1 unopened" || m.query.Value() != "main" {
		t.Errorf("unopened repo: %q %s %q query=%q", m.repo, m.countText(), m.scopeText(), m.query.Value())
	}
	m = send(t, m, "ctrl+b")
	if rowRoot(m) != "/dev/yap-trial" || m.countText() != "1/1" {
		t.Errorf("reveal repo: %v %s", matchRoots(m), m.countText())
	}
	m = send(t, m, "ctrl+b", "shift+tab") // content-engine-1
	m.query.SetValue("content-engine")
	m.resetList()
	if m.countText() != "3/3" || m.scopeText() != "Sessions · 2 unopened" {
		t.Errorf("repo-name query: %s %q", m.countText(), m.scopeText())
	}
	m.query.SetValue("misc")
	m.resetList()
	if len(m.matches) != 0 || m.total != 3 {
		t.Errorf("plain session leaked into repo: %v %d", matchRoots(m), m.total)
	}
	m.repo = ""
	m.resetList()
	if !reflect.DeepEqual(matchRoots(m), []string{"$3"}) {
		t.Errorf("plain session hidden: %v", matchRoots(m))
	}
}

func TestScopeSnapshotRefresh(t *testing.T) {
	m, _ := newScopeTest()
	m.repo = "yap-trial"
	m.query.SetValue("main")
	m.resetList()
	opened := wtFixture()
	s := sess("$6", "yap-trial", now)
	opened.Sessions = append(opened.Sessions, s)
	opened.Worktrees[1].Session = s
	m.applyReload(actionMsg{snap: opened})
	if m.showUnopened || m.countText() != "1/1" || m.scopeText() != "Sessions · 0 unopened" || rowRoot(m) != "/dev/yap-trial" {
		t.Errorf("opened refresh: %s %q row=%q", m.countText(), m.scopeText(), rowRoot(m))
	}
	m.applyReload(actionMsg{snap: wtFixture()})
	if m.countText() != "0/0" || m.scopeText() != "Sessions · 1 unopened" || m.row() != nil {
		t.Errorf("closed refresh: %s %q row=%v", m.countText(), m.scopeText(), m.row())
	}
	m = send(t, m, "ctrl+b")
	next := wtFixture()
	next.Worktrees = append(next.Worktrees, wtOf("/dev/yap-new", "yap-trial", "main", "", now, nil))
	m.applyReload(actionMsg{snap: next})
	if !m.showUnopened || m.countText() != "2/2" || m.scopeText() != "All worktrees · 2 unopened" || rowRoot(m) != "/dev/yap-trial" {
		t.Errorf("all refresh: %s %q row=%q", m.countText(), m.scopeText(), rowRoot(m))
	}
	m.applyReload(actionMsg{err: errFake}) // a failed reload keeps the old counts
	if m.countText() != "2/2" || m.scopeText() != "All worktrees · 2 unopened" {
		t.Errorf("failed refresh changed counts: %s %q", m.countText(), m.scopeText())
	}
}

func TestDeleteMainRevealsUnopened(t *testing.T) {
	m, f := newScopeTest()
	m.query.SetValue("hiring")
	m.resetList()
	m.worktree().Main = true
	f.wtStatus = state.WTStatus{Main: true, Linked: 4}
	m = send(t, m, "ctrl+a", "D")
	want := []string{"/dev/content-engine-9", "/dev/content-engine-7", "/dev/content-engine-5", "/dev/content-engine-1", "/dev/roll-hiring"}
	if !m.showUnopened || m.pending != promptNone || m.repo != "content-engine-1" || m.query.Value() != "" || !reflect.DeepEqual(matchRoots(m), want) {
		t.Fatalf("refusal failed to reveal: all=%v pending=%v repo=%q query=%q rows=%v", m.showUnopened, m.pending, m.repo, m.query.Value(), matchRoots(m))
	}
	if m.err == nil || !strings.Contains(m.err.Error(), "4 linked worktrees") || rowRoot(m) != "/dev/roll-hiring" {
		t.Errorf("refusal: err=%v row=%q", m.err, rowRoot(m))
	}
	expectCallList(t, f, "wt status /dev/roll-hiring")
	m.applyReload(actionMsg{snap: wtFixture()})
	if !m.showUnopened || !reflect.DeepEqual(matchRoots(m), want) || rowRoot(m) != "/dev/roll-hiring" {
		t.Errorf("reload lost reveal: all=%v rows=%v row=%q", m.showUnopened, matchRoots(m), rowRoot(m))
	}
	m = send(t, m, "ctrl+b")
	if m.showUnopened || m.countText() != "3/3" || m.scopeText() != "Sessions · 2 unopened" {
		t.Errorf("cannot hide after refusal: all=%v count=%s scope=%q", m.showUnopened, m.countText(), m.scopeText())
	}
}

func TestScopeInputWidths(t *testing.T) {
	for _, w := range []int{1, 8, 20, 30, 40, 80, 120} {
		m, _ := newScopeTest()
		m.w = w
		for _, all := range []bool{false, true} {
			m.showUnopened = all
			m.query.SetValue(strings.Repeat("query", 20))
			line := m.renderInput()
			if width(line) != w {
				t.Errorf("width=%d all=%v got=%d", w, all, width(line))
			}
			if w >= 40 && !strings.Contains(ansi.Strip(line), m.scopeText()) {
				t.Errorf("long query hid scope: %q", ansi.Strip(line))
			}
		}
	}
}
