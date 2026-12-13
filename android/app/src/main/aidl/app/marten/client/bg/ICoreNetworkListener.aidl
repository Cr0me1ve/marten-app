package app.marten.client.bg;

// Synchronous submission acknowledgement: sync_network must see the epoch's
// queued native interface update even though applying it may still be pending.
interface ICoreNetworkListener {
    void update(String name, int index, long epoch);
}
