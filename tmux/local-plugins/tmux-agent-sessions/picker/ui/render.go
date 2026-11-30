package ui

import (
	"fmt"
	"strings"

	"agentpicker/state"
)

// chipColored renders text on a coloured background with one column of
// padding on each side.
func chipColored(text, fg, bg string, selected bool) string {
	return paint(" "+text+" ", tone(fg, selected), tone(bg, selected), false)
}

// stateChip is a status chip: dark-shade text, the age (when set) a lighter
// shade of it, on the state's background (D49).
func stateChip(text, age string, st state.State, selected bool) string {
	bg := tone(stateBg[st], selected)
	if age == "" {
		return paint(" "+text+" ", tone(stateTextFg[st], selected), bg, false)
	}
	return paint(" "+text+" ", tone(stateTextFg[st], selected), bg, false) +
		paint(age+" ", tone(stateAgeFg[st], selected), bg, false)
}

// statusChip is a card's agent chip: `claudef <icon> 5m`. The icon is
// always followed by a space, in case the glyph spills over.
func statusChip(p *state.Pane, now int64, selected bool) string {
	st := paneState(p)
	return stateChip(runtimeLabel(p.AgentKind)+" "+stateIcon[st], fmtAge(now, stateAt(p)), st, selected)
}

// rowChipLabel is the word on a row's status chip. Rows always use words;
// the icons belong to the card grid (D57).
var rowChipLabel = map[state.State]string{
	state.StateWorking:  "Working",
	state.StateAwaiting: "Awaiting",
	state.StateDone:     "Done",
}

// aggChip is a row's status chip: `2 Working 5m`.
func aggChip(a agg, now int64, selected bool) string {
	label := rowChipLabel[a.state]
	if label == "" {
		label = stateIcon[a.state]
	}
	return stateChip(fmt.Sprintf("%d %s", a.count, label), fmtAge(now, a.at), a.state, selected)
}

// Fixed widths of a row's agents section and the separator around it.
const (
	agentsW = 8 // `<bot> NN AGE`: glyph, space, two-digit count, space, age up to 3
	sepW    = 3 // ` │ `
)

// agentsCell is a row's agents section, always agentsW columns: `<bot> N
// age`, or `<bot> 0` with no age for a session without agents (D55). The
// count is bold on the selected row; the age is a step dimmer than it.
func agentsCell(n int, at, now int64, bg string, selected bool) string {
	countFg, timeFg := memFg, ageFg
	if selected {
		countFg, timeFg = cText, ageSelFg
	}
	count := fmt.Sprintf("%s %d", botIcon, min(n, 99))
	cell := paint(count, countFg, bg, selected)
	w := width(count)
	if n > 0 {
		age := fmtAge(now, at)
		cell += paint(" ", "", bg, false) + paint(age, timeFg, bg, false)
		w += 1 + width(age)
	}
	return cell + paint(strings.Repeat(" ", max(0, agentsW-w)), "", bg, false)
}

// cardMem is a card's memory label: plain text, no cell (D55).
func cardMem(label string, selected bool) string {
	if label == "" {
		return ""
	}
	return paint(label, tone(memFg, selected), "", false)
}

// cardSubtitle is a card's second line (D53): the agent's session name, or
// the empty-chat placeholder, else the running command of the agent pane
// or, for a window without an agent, of its first (member) pane.
func cardSubtitle(c card, iw int, selected bool) string {
	text := tone(cText, selected)
	p := c.pane
	if p != nil && paneState(p) != state.StateNone {
		if p.AgentEmpty {
			return paint(truncate("Empty chat", iw), tone(dimFg, selected), "", false)
		}
		if name := oneLine(p.AgentName); name != "" {
			return paint(truncate(name, iw), text, "", false)
		}
	} else if p = c.lead; p == nil && len(c.win.Panes) > 0 {
		p = c.win.Panes[0]
	}
	if p == nil {
		return ""
	}
	cmd, dim := paneCommand(p)
	fg := commandFg
	if dim {
		fg = shellCmdFg
	}
	return paint(truncate(cmd, iw), tone(fg, selected), "", false)
}

// cardContent is the content rows of a card, iw columns wide at most
// (D51-D54, D58): the header, the subtitle, then the pane count chip, the
// card's agent (if any) and the window's memory.
func cardContent(c card, iw int, selected bool, now int64) []string {
	index := fmt.Sprint(c.win.Index)
	if c.split {
		index = fmt.Sprintf("%d.%d", c.win.Index, c.pane.Index)
	}
	idx := paint(index, tone(indexFg, selected), "", selected)
	name := truncate(oneLine(c.win.Name), iw-width(index)-1)
	header := idx + " " + paint(name, tone(cText, selected), "", selected)

	n := len(c.win.Panes)
	label := fmt.Sprintf("%d panes", n)
	if n == 1 {
		label = "1 pane"
	}
	items := []string{chipColored(label, cText, panesChipBg, selected)}
	if c.pane != nil && paneState(c.pane) != state.StateNone {
		items = append(items, statusChip(c.pane, now, selected))
	}
	if c.remote {
		items = append(items, paint(remoteWord, tone(remoteFg, selected), "", false))
	}
	if m := memLabel(c.win.Panes); m != "" {
		items = append(items, cardMem(m, selected))
	}
	lines := []string{header, cardSubtitle(c, iw, selected)}
	lines = append(lines, flow(items, iw)...)
	for len(lines) < cardRows {
		lines = append(lines, "")
	}
	return lines
}

// flow wraps items (chips) into lines of at most w columns, one space
// apart. An item wider than a line gets a line of its own, truncated.
func flow(items []string, w int) []string {
	var lines []string
	cur, curW := "", 0
	for _, it := range items {
		iw := width(it)
		switch {
		case curW == 0:
			cur, curW = it, iw
		case curW+1+iw <= w:
			cur += " " + it
			curW += 1 + iw
		default:
			lines = append(lines, cur)
			cur, curW = it, iw
		}
	}
	if curW > 0 {
		lines = append(lines, cur)
	}
	for i, l := range lines {
		if width(l) > w {
			lines[i] = padRight(l, w)
		}
	}
	return lines
}

// cardBox draws content inside a rounded border, h rows tall in total.
func cardBox(content []string, cw, h int, selected bool) []string {
	bc := tone(borderRest, false)
	if selected {
		bc = borderSel
	}
	iw := cw - 4
	out := []string{paint("╭"+strings.Repeat("─", cw-2)+"╮", bc, "", false)}
	side := paint("│", bc, "", false)
	for i := 0; i < h-2; i++ {
		line := ""
		if i < len(content) {
			line = content[i]
		}
		out = append(out, side+" "+padRight(line, iw)+" "+side)
	}
	return append(out, paint("╰"+strings.Repeat("─", cw-2)+"╯", bc, "", false))
}

// gridLayout places cards in rows for a given width.
type gridLayout struct {
	cols    int
	widths  []int
	content [][]string // per card
	rowH    []int      // per grid row, borders included
}

func layoutGrid(cards []card, w, sel int, now int64) gridLayout {
	g := gridLayout{cols: gridCols(w)}
	g.widths = cardWidths(w, g.cols)
	for i, c := range cards {
		col := i % g.cols
		lines := cardContent(c, g.widths[col]-4, i == sel, now)
		g.content = append(g.content, lines)
		if col == 0 {
			g.rowH = append(g.rowH, 0)
		}
		r := len(g.rowH) - 1
		g.rowH[r] = max(g.rowH[r], len(lines)+2)
	}
	return g
}

// visible is how many grid rows from row top show in full within h lines,
// and whether the next row peeks out under them (D36). At most maxCardRows
// rows show in full. When rows remain below, the peek (peekRows lines)
// takes its room from the full rows, but the first full row always shows,
// clipped if it is taller than h.
func (g gridLayout) visible(top, h int) (full int, peek bool) {
	used := 0
	for r := top; r < len(g.rowH) && full < maxCardRows; r++ {
		if full > 0 && used+g.rowH[r] > h {
			break
		}
		used += g.rowH[r]
		full++
	}
	if top+full >= len(g.rowH) {
		return full, false
	}
	for full > 1 && used+peekRows > h {
		full--
		used -= g.rowH[top+full]
	}
	return full, used+peekRows <= h
}

// renderGrid draws the visible grid rows from row top down, then the peek
// of the next row when there is one, padded or clipped to h lines.
func renderGrid(cards []card, sel, top, w, h int, now int64) []string {
	var out []string
	if len(cards) > 0 {
		g := layoutGrid(cards, w, sel, now)
		full, peek := g.visible(top, h)
		last := top + full
		if peek {
			last++
		}
		gap := strings.Repeat(" ", cardGap)
		for r := top; r < last; r++ {
			rowLines := make([]string, g.rowH[r])
			for col := 0; col < g.cols; col++ {
				i := r*g.cols + col
				var box []string
				if i < len(cards) {
					box = cardBox(g.content[i], g.widths[col], g.rowH[r], i == sel)
				}
				for k := range rowLines {
					if col > 0 {
						rowLines[k] += gap
					}
					if box != nil {
						rowLines[k] += box[k]
					} else {
						rowLines[k] += strings.Repeat(" ", g.widths[col])
					}
				}
			}
			if r == top+full { // the peek
				rowLines = rowLines[:peekRows]
			}
			out = append(out, rowLines...)
		}
	}
	if len(out) > h {
		out = out[:h]
	}
	for len(out) < h {
		out = append(out, "")
	}
	for i := range out {
		out[i] = padRight(out[i], w)
	}
	return out
}

// listRow is what a list row shows, for a session or a worktree.
type listRow struct {
	name  string
	dim   bool  // a detached worktree's commit id
	pos   []int // matched rune indexes, ascending
	chips []agg // Working, Awaiting, Done with a non-zero count (D55)
	// rawChips are painted chips after chips: a remote thread row's one
	// status chip, a word and an age without a count (D14).
	rawChips []string
	agents   int   // all agents in the row's member panes
	agentsAt int64 // newest state change among them
	mem      string

	// Worktree rows only (D76, D78). A plain session row in a list with
	// worktrees gets a blank repo of the badge width, so names line up.
	repo       string // badge text left of the name: the repo's code, or its full name
	repoFg     string
	repoBg     string // "" for the row background
	repoHit    bool   // the query matched the repo name: badge text in matchFg (D82)
	statusOnly bool   // full-repo mode: no agents or memory section on the right
	bare       bool   // a worktree without a session: dim, nothing on the right (V5)
	markers    []marker
}

// marker is one row marker after the label (V6): a heavy symbol, the lock,
// remote or missing.
type marker struct {
	text, fg string
}

// lockIcon is Font Awesome lock (U+F023) from Hack Nerd Font, the primary
// font, so it needs no font-codepoint-map entry.
const lockIcon = "\uf023"

// remoteWord marks a row or card whose directory root a worker holds
// (D10). Never a host name.
const remoteWord = "remote"

// rowMarkers lists a worktree's markers in V6 order: heavy symbols (V8),
// the lock, remote (D10: shown on a bare, parked row too), then missing.
func rowMarkers(t *state.Worktree, heavy []string) []marker {
	var out []marker
	for _, h := range heavy {
		out = append(out, marker{h, heavyFg})
	}
	if t.Locked {
		out = append(out, marker{lockIcon, lockFg})
	}
	if t.AllRemote() {
		out = append(out, marker{remoteWord, remoteFg})
	}
	if t.Missing {
		out = append(out, marker{"missing", errorFg})
	}
	return out
}

// sessionMarkers is a plain session row's markers: remote when every pane
// of it is remote (D10); a mixed session marks its cards instead.
func sessionMarkers(s *state.Session) []marker {
	if s.AllRemote() {
		return []marker{{remoteWord, remoteFg}}
	}
	return nil
}

// markersW is the width of the markers with a space before each.
func markersW(ms []marker) int {
	w := 0
	for _, mk := range ms {
		w += 1 + width(mk.text)
	}
	return w
}

func newSessionRow(s *state.Session, pos []int) listRow {
	panes := s.Members()
	n, at := agentSummary(panes)
	return listRow{name: oneLine(s.Name), pos: pos, chips: aggregate(panes, rowOrder),
		agents: n, agentsAt: at, mem: memLabel(panes)}
}

// newWorktreeRow labels the row with its branch, or its commit id dimmed
// when detached, behind the repo badge b (D76). fullW above zero is
// full-repo mode (D78): the badge shows the repo name padded or truncated
// to fullW, and the row drops its agents and memory sections. repoHit
// paints the badge text as a query match. A worktree with a session shows
// that session's chips, agents and memory; one without is bare (V5).
func newWorktreeRow(t *state.Worktree, pos []int, repoHit bool, b repoBadge, fullW int) listRow {
	n, at := agentSummary(t.Panes)
	r := listRow{pos: pos, chips: aggregate(t.Panes, rowOrder), agents: n, agentsAt: at,
		repo: b.code, repoFg: b.fg, repoBg: b.bg, repoHit: repoHit, bare: t.Session == nil}
	if t.Session != nil {
		r.mem = memLabel(t.Panes)
	}
	if fullW > 0 {
		r.repo, r.statusOnly = padRight(truncate(oneLine(t.Repo), fullW), fullW), true
	}
	if t.Detached() {
		r.name, r.dim = t.Head, true
	} else {
		r.name = oneLine(t.Branch)
	}
	return r
}

// staleWord marks every remote thread row while the feed's last
// confirmation is older than two heartbeats (D14): what the row says may be
// out of date.
const staleWord = "stale"

// threadMarkers lists a remote thread row's markers: `remote` (the agent
// runs on another host), pinned, a pending record, an error code, and last
// `stale` in grey.
func threadMarkers(t *state.RemoteThread) []marker {
	out := []marker{{remoteWord, remoteFg}}
	if t.Pinned || t.RootPinned {
		out = append(out, marker{"pinned", heavyFg})
	}
	if t.Pending != "" {
		out = append(out, marker{t.Pending, remoteFg})
	}
	if t.ErrorCode != "" {
		out = append(out, marker{oneLine(t.ErrorCode), errorFg})
	}
	if t.Stale {
		out = append(out, marker{staleWord, staleFg})
	}
	return out
}

// newThreadRow is a remote thread's list row: its label (provider, id,
// root), the status chip from the feed with its age, and no agents or
// memory sections. badgeW is the repo badge column's width (0 without
// worktrees): under a worktree the column holds a dim arrow, a bare row
// leaves it blank.
func newThreadRow(t *state.RemoteThread, pos []int, badgeW int, now int64) listRow {
	r := listRow{name: oneLine(t.Label()), pos: pos, statusOnly: true, markers: threadMarkers(t)}
	if badgeW > 0 {
		r.repo, r.repoFg = padRight("", badgeW), dimFg
		if t.Worktree != nil {
			r.repo = padRight("↳", badgeW)
		}
	}
	if label := rowChipLabel[t.Status]; label != "" {
		r.rawChips = []string{stateChip(label, fmtAge(now, t.StateAt), t.Status, true)}
	}
	return r
}

// highlightName styles name, marking matched runes. name may already be
// truncated: its "…" tail is never a match.
func highlightName(name string, pos []int, fg, bg string, bold bool) string {
	if len(pos) == 0 {
		return paint(name, fg, bg, bold)
	}
	hit := make(map[int]bool, len(pos))
	for _, p := range pos {
		hit[p] = true
	}
	var b strings.Builder
	var run []rune
	runHit := false
	flush := func() {
		if len(run) == 0 {
			return
		}
		if runHit {
			b.WriteString(paint(string(run), matchFg, bg, true))
		} else {
			b.WriteString(paint(string(run), fg, bg, bold))
		}
		run = run[:0]
	}
	for i, r := range []rune(name) {
		h := hit[i] && r != '…'
		if h != runHit {
			flush()
			runHit = h
		}
		run = append(run, r)
	}
	flush()
	return b.String()
}

// renderRow draws one list row, w columns wide: gutter and name at
// the left, then three sections pushed to the right edge, divided by thin
// rules (D55): the status chips (the only variable width), the agents
// section and the memory, both of fixed width so they line up on every
// row. A long name is truncated before chips are dropped. A worktree row
// has its repo badge before the name and no memory section (memW 0), and
// in full-repo mode only the chips on the right (D78).
func renderRow(r listRow, memW, w int, selected bool, now int64) string {
	bg := panelBg
	if selected {
		bg = selectBg
	}
	mark := " "
	if selected {
		mark = "▌"
	}
	gutter := paint(mark, gutterMark, gutterBg, false)
	sep := paint(" │ ", sepFg, bg, false)

	chips := make([]string, len(r.chips), len(r.chips)+len(r.rawChips))
	for i, a := range r.chips {
		chips[i] = aggChip(a, now, true)
	}
	chips = append(chips, r.rawChips...)
	chipsW := func(n int) int {
		total := max(0, n-1)
		for _, c := range chips[:n] {
			total += width(c)
		}
		return total
	}
	// gutter, a leading space and at least one space after the name; the
	// right edge keeps one space after the last section.
	if r.statusOnly || r.bare {
		memW = 0
	}
	fixed := 0
	if !r.statusOnly && !r.bare {
		fixed += sepW + agentsW
	}
	if memW > 0 {
		fixed += sepW + memW
	}
	badgeW := 0
	if r.repo != "" {
		badgeW = width(r.repo) + 1
	}
	avail := w - 3 - fixed - badgeW - 1 - markersW(r.markers)
	nameW := width(r.name)
	n := len(chips)
	for n > 0 && avail-chipsW(n) < min(nameW, 12) {
		n--
	}
	name := truncate(r.name, avail-chipsW(n))

	nameFg := cText
	if r.dim || r.bare {
		nameFg = dimFg
	}
	line := gutter + paint(" ", "", bg, false)
	if r.repo != "" {
		badgeFg, badgeBg := r.repoFg, r.repoBg
		if badgeBg == "" {
			badgeBg = bg
		}
		if r.repoHit {
			badgeFg = matchFg
		} else if r.bare {
			badgeFg = dimFg
		}
		line += paint(r.repo, badgeFg, badgeBg, true) + paint(" ", "", bg, false)
	}
	line += highlightName(name, r.pos, nameFg, bg, selected)
	for _, mk := range r.markers {
		line += paint(" ", "", bg, false) + paint(mk.text, mk.fg, bg, false)
	}
	right := ""
	for i, c := range chips[:n] {
		if i > 0 {
			right += paint(" ", "", bg, false)
		}
		right += c
	}
	if !r.statusOnly && !r.bare {
		right += sep + agentsCell(r.agents, r.agentsAt, now, bg, selected)
	}
	if memW > 0 {
		memFgc := memFg
		if selected {
			memFgc = cText
		}
		right += sep + paint(strings.Repeat(" ", max(0, memW-width(r.mem)))+r.mem+" ", memFgc, bg, selected)
	} else {
		right += paint(" ", "", bg, false)
	}
	if fill := w - width(line) - width(right); fill > 0 {
		line += paint(strings.Repeat(" ", fill), "", bg, false)
	}
	return padRight(line+right, w)
}

func renderEmptyRow(w int) string {
	return paint(" ", "", gutterBg, false) + paint(strings.Repeat(" ", max(0, w-1)), "", panelBg, false)
}

// renderRule is the horizontal rule above and below the input line, in the
// card border colour (D44).
func renderRule(w int) string {
	return paint(strings.Repeat("─", w), borderRest, "", false)
}

// filterChip is the input line's repo filter chip; empty text shows none.
type filterChip struct {
	text, fg, bg string
}

// renderInputLine draws left (query, prompt or error) with the scope,
// match count and prefix cell at the right edge. The scope reserves room
// before the query, truncating on very narrow screens. The repo chip
// takes the room left over and is truncated or dropped first.
func renderInputLine(left string, filter filterChip, scope, count string, armed bool, w int) string {
	cellBg := cellRest
	if armed {
		cellBg = cellArmed
	}
	countS := paint(count, countFg, "", false)
	cell := paint("  ", "", cellBg, false)
	if scope != "" {
		if room := w - width(countS) - width(cell) - 5; room > 0 {
			countS = paint(truncate(scope, room), countFg, "", false) + "  " + countS
		}
	}
	right := countS + " " + cell
	// A space either side of the chip, and the chip's own padding.
	if fw := w - width(left) - width(right) - 4; filter.text != "" && fw >= minFilterW {
		right = countS + " " + chipColored(truncate(filter.text, fw), filter.fg, filter.bg, true) + " " + cell
	}
	room := w - width(right)
	return padRight(padRight(left, room)+right, w)
}

// minFilterW is the narrowest filter chip text worth showing.
const minFilterW = 3
