-- Index n_snapshot by feed_id for the per-feed NOT EXISTS probes. On a live
-- database build it as CREATE INDEX CONCURRENTLY under this name, outside a
-- transaction, never from this file: a plain build blocks n_snapshot's writers.
BEGIN;

CREATE INDEX n_snapshot_feed ON opencast.n_snapshot(feed_id);

COMMIT;
