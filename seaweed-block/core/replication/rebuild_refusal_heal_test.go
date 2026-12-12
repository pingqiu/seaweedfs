package replication

import (
	"context"
	"testing"
)

// A heal whose reconciliation began before a rebuild refusal is older than
// the refusal: the peer stays Degraded with its reason. A heal that begins
// after the refusal is newer and clears it.
func TestReplicaPeer_HealBegunBeforeARefusalKeepsIt(t *testing.T) {
	const refused = "legacy_rebuild_refused"
	peer, _, _ := setupPeerWithRealReplica(t)
	peer.Invalidate("test: degraded before the heal")
	entered := make(chan struct{}, 1)
	release := make(chan struct{})
	peer.setReconcile(func(context.Context) (bool, bool, string) {
		select {
		case entered <- struct{}{}:
		default:
		}
		<-release
		return true, false, ""
	})
	healed := make(chan bool, 1)
	go func() { healed <- peer.HealIfInSync(context.Background(), "test heal") }()
	<-entered
	peer.InvalidateRebuildRefused(refused)
	close(release)
	if <-healed {
		t.Fatal("a heal that began before the refusal reported the peer healthy")
	}
	if st := peer.Status(); st.State != ReplicaDegraded.String() || st.RebuildRefused != refused {
		t.Fatalf("after the older heal: state %q RebuildRefused %q, want degraded with %q", st.State, st.RebuildRefused, refused)
	}

	if !peer.HealIfInSync(context.Background(), "test heal") {
		t.Fatalf("a heal begun after the refusal did not heal: state %s", peer.State())
	}
	if got := peer.Status().RebuildRefused; got != "" {
		t.Fatalf("a heal begun after the refusal kept RebuildRefused %q", got)
	}
}
