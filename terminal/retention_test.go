package terminal

import (
	"testing"
	"time"
)

func TestTerminalRetentionIsIndependentPerSession(t *testing.T) {
	resetAgentSessions(t)
	a, _ := seedFakeSession(t, "retention-a")
	b, _ := seedFakeSession(t, "retention-b")
	a.retention = time.Minute
	b.retention = 2 * time.Minute
	a.markBrowserDetached()
	b.markBrowserDetached()
	da, oka := SessionDeadline("retention-a")
	db, okb := SessionDeadline("retention-b")
	if !oka || !okb || db.Sub(da) < 59*time.Second || db.Sub(da) > 61*time.Second {
		t.Fatal("session retention settings affected each other")
	}
	a.markBrowserDetached()
	next, _ := SessionDeadline("retention-a")
	if !next.Equal(da) {
		t.Fatal("repeat detach extended the deadline")
	}
}
