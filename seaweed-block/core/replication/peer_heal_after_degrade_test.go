package replication

import (
	"context"
	"testing"
	"time"
)

// TestHealIfInSync_DroppedWhenTheReconcileIsStale: HealIfInSync reconciles
// outside the peer lock and only then marks the peer Healthy, and the
// adapter runs a batch's commands after releasing its own lock, so a newer
// fact can reach the peer between the two. A heal must not overwrite it:
// a degrade, a new recovery session or a divergence that lands while the
// reconcile runs leaves the peer in that state, and the heal reports false.
// Each case's reconcile makes the change itself and then answers in sync,
// which is the interleaving without a timing window.
func TestHealIfInSync_DroppedWhenTheReconcileIsStale(t *testing.T) {
	cases := []struct {
		name   string
		during func(p *ReplicaPeer)
		want   ReplicaState
	}{
		{"nothing newer", func(*ReplicaPeer) {}, ReplicaHealthy},
		{"a degrade", func(p *ReplicaPeer) { p.Invalidate("ship error: test") }, ReplicaDegraded},
		{"a recovery session start", func(p *ReplicaPeer) { p.SetState(ReplicaCatchingUp) }, ReplicaCatchingUp},
		{"a divergence", func(p *ReplicaPeer) { markDiverged(p, "test: diverged") }, ReplicaNeedsRebuild},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			p := newPeerForProbeTest(t, "r2", ReplicaDegraded, time.Millisecond, time.Millisecond)
			p.setReconcile(func(context.Context) (bool, bool, string) {
				tc.during(p)
				return true, false, ""
			})
			healed := p.HealIfInSync(context.Background(), "test heal")
			if got := p.State(); got != tc.want {
				t.Fatalf("after a heal whose reconcile saw %s: state %s, want %s", tc.name, got, tc.want)
			}
			if healed != (tc.want == ReplicaHealthy) {
				t.Fatalf("HealIfInSync = %v with the peer %s", healed, p.State())
			}
		})
	}
}
