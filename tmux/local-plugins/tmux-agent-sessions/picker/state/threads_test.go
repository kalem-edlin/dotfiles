package state

import (
	"slices"
	"testing"
)

// A remote thread is a row with no panes that is never the current row.
func TestRemoteThreadRow(t *testing.T) {
	th := &RemoteThread{ID: "aaaaaaaa-1111-4111-8111-111111111111", Provider: "claude", Root: "Developer/x", LastActivityAt: 7}
	var r Row = th
	if r.RowID() != "thread:aaaaaaaa-1111-4111-8111-111111111111" || r.IsCurrent() || len(r.Members()) != 0 || r.Recency() != 7 {
		t.Errorf("row = %+v", th)
	}
	if got := th.Label(); got != "claude aaaaaaaa Developer/x" {
		t.Errorf("label = %q", got)
	}
	if got := (&RemoteThread{ID: "ab", Provider: "pi"}).Label(); got != "pi ab" {
		t.Errorf("short label = %q", got)
	}
}

// Threads with a worktree sit directly under its row, the others come
// first; the existing rows keep their order.
func TestWithThreads(t *testing.T) {
	a, b := &Worktree{Root: "/a"}, &Worktree{Root: "/b"}
	s := &Session{ID: "$1", Name: "plain"}
	rows := []Row{a, s, b}
	if got := WithThreads(rows, nil); !slices.Equal(got, rows) {
		t.Errorf("no threads: %v", got)
	}
	t1 := &RemoteThread{ID: "t1", Worktree: b}
	t2 := &RemoteThread{ID: "t2"}
	t3 := &RemoteThread{ID: "t3", Worktree: b}
	t4 := &RemoteThread{ID: "t4", Worktree: a}
	got := WithThreads(rows, []*RemoteThread{t1, t2, t3, t4})
	var ids []string
	for _, r := range got {
		ids = append(ids, r.RowID())
	}
	want := []string{"thread:t2", "/a", "thread:t4", "$1", "/b", "thread:t1", "thread:t3"}
	if !slices.Equal(ids, want) {
		t.Errorf("rows = %v, want %v", ids, want)
	}
}
