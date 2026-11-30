-- An invented library in the fixture kit's schema. No show, author or episode here exists.
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
INSERT INTO meta VALUES ('format', 'playlist-builder-library/1'), ('cut', 'S4'), ('reference_date', '2026-11-20'),
  ('seed', '0'), ('corpus', 'synthetic'), ('mutation', '');

CREATE TABLE shows (
  id INTEGER PRIMARY KEY, eval_key TEXT NOT NULL UNIQUE, feed_url TEXT NOT NULL, title TEXT NOT NULL, author TEXT,
  summary TEXT, about TEXT NOT NULL, language TEXT, categories TEXT NOT NULL
);
INSERT INTO shows VALUES
  (1, 'apple:9000001', 'https://feeds.invalid/crosscourt?token=s3cret', 'Crosscourt', 'Baseline Audio', NULL,
   'Two former club players talk through the week in tennis. More at https://crosscourt.invalid/join or write to hello@crosscourt.invalid.',
   'en', '["Sports","Tennis"]'),
  (2, 'apple:9000002', 'https://feeds.invalid/deep-field', 'Deep Field', 'Orrery Media', NULL,
   'A weekly hour on astronomy and planetary science, one question at a time.', 'en', '["Science","Astronomy"]'),
  (3, 'apple:9000003', 'https://feeds.invalid/harbor-morning', 'Harbor Morning Report', 'Harbor Public Radio', NULL,
   'The day''s news from the harbor city in fifteen minutes, every weekday morning.', 'en', '["News","Daily News"]'),
  (4, 'apple:9000004', 'https://feeds.invalid/quiet-riffs', 'Quiet Riffs', 'Lowlight Records', NULL,
   'Guitar players on the records that shaped them, with the songs played in full.', 'en', '["Music","Music Interviews"]');

CREATE TABLE episodes (
  id INTEGER PRIMARY KEY, show_id INTEGER NOT NULL REFERENCES shows(id), eval_key TEXT NOT NULL UNIQUE, guid TEXT,
  title TEXT NOT NULL, summary TEXT, about TEXT NOT NULL, notes TEXT NOT NULL, published_at TEXT, published_day TEXT,
  duration_seconds INTEGER, audio_url TEXT,
  state TEXT NOT NULL CHECK (state IN ('unplayed', 'in_progress', 'played'))
);
CREATE INDEX episodes_by_show ON episodes(show_id, published_at);
CREATE INDEX episodes_by_day ON episodes(published_day);
INSERT INTO episodes VALUES
  (1, 1, 'apple:9000001/0000000000000001', 'cc-4', 'The Indoor Swing Begins', NULL,
   'Fast courts, short points and who gains from both as the tour moves indoors.', '',
   '2026-11-17T09:00:00Z', '2026-11-17', 2700, 'https://media.invalid/cc-4.mp3', 'unplayed'),
  (2, 1, 'apple:9000001/0000000000000002', 'cc-3', 'A Coach Changes Everything', NULL,
   'An interview with coach Mara Ilves about rebuilding a serve in six weeks.', '',
   '2026-11-10T09:00:00Z', '2026-11-10', 3300, 'https://media.invalid/cc-3.mp3', 'in_progress'),
  (3, 1, 'apple:9000001/0000000000000003', 'cc-2', 'Clay in November', NULL,
   'Why a few players still choose slow courts this late in the year.', '',
   '2026-11-03T09:00:00Z', '2026-11-03', 2400, 'https://media.invalid/cc-2.mp3', 'played'),
  (4, 1, 'apple:9000001/0000000000000004', 'cc-1', 'Season Preview', NULL,
   'Our picks for the year, recorded before a ball was struck.', '',
   '2026-01-06T09:00:00Z', '2026-01-06', 3900, 'https://media.invalid/cc-1.mp3', 'played'),
  (5, 2, 'apple:9000002/0000000000000005', 'df-5', 'The Volcanoes of Io', NULL,
   'Jupiter''s moon Io erupts more than any world we know. Planetary scientist Dr. Ana Reyes explains what the newest images show.',
   'Recorded at the Café Orrery. Chapters: tidal heating, lava lakes, sulfur plumes.',
   '2026-11-16T12:00:00Z', '2026-11-16', 3720, 'https://media.invalid/df-5.mp3', 'unplayed'),
  (6, 2, 'apple:9000002/0000000000000006', 'df-4', 'How Old Is a Comet?', NULL,
   'Dating ice that has never been warm, and what a returned sample can and cannot say.', '',
   '2026-11-09T12:00:00Z', '2026-11-09', 2880, 'https://media.invalid/df-4.mp3', 'unplayed'),
  (7, 2, 'apple:9000002/0000000000000007', 'df-3', 'Earthquakes on the Moon', NULL,
   'Moonquakes last for an hour. A seismologist on what the old instruments still teach.', '',
   '2026-11-02T12:00:00Z', '2026-11-02', 4200, 'https://media.invalid/df-3.mp3', 'in_progress'),
  (8, 2, 'apple:9000002/0000000000000008', 'df-2', 'A Volcano Under the Ice', NULL,
   'An eruption beneath a glacier, followed hour by hour with Dr. Ana Reyes.', '',
   '2026-08-24T12:00:00Z', '2026-08-24', 3480, 'https://media.invalid/df-2.mp3', 'played'),
  (9, 2, 'apple:9000002/0000000000000009', 'df-1', 'Listener Questions', NULL,
   'Short answers about tides, eclipses and why the sky is dark at night.', '',
   '2026-06-15T12:00:00Z', '2026-06-15', 1500, 'https://media.invalid/df-1.mp3', 'unplayed'),
  (10, 3, 'apple:9000003/000000000000000a', 'hm-6', 'Friday: Ferry Strike Ends', NULL,
   'The ferry strike ends after nine days. Also: the council votes on the harbor bridge.', '',
   '2026-11-20T06:00:00Z', '2026-11-20', 900, 'https://media.invalid/hm-6.mp3', 'unplayed'),
  (11, 3, 'apple:9000003/000000000000000b', 'hm-5', 'Thursday: Bridge Vote Delayed', NULL,
   'The bridge vote slips a day, and the port reports a record month.', '',
   '2026-11-19T06:00:00Z', '2026-11-19', 840, 'https://media.invalid/hm-5.mp3', 'unplayed'),
  (12, 3, 'apple:9000003/000000000000000c', 'hm-4', 'Wednesday: Storm Warning', NULL,
   'A storm warning for the coast, school closures, and the ferry talks resume.', '',
   '2026-11-18T06:00:00Z', '2026-11-18', 960, 'https://media.invalid/hm-4.mp3', 'played'),
  (13, 3, 'apple:9000003/000000000000000d', 'hm-3', 'Tuesday: Port Expansion', NULL,
   'What the port expansion means for the old town, and a volcano alert abroad grounds flights.', '',
   '2026-11-17T06:00:00Z', '2026-11-17', 1020, 'https://media.invalid/hm-3.mp3', 'played'),
  (14, 3, 'apple:9000003/000000000000000e', 'hm-2', 'Monday: Ferry Strike, Day Six', NULL,
   'Day six of the ferry strike and the weekend in sport.', '',
   '2026-11-16T06:00:00Z', '2026-11-16', 880, 'https://media.invalid/hm-2.mp3', 'unplayed'),
  (15, 3, 'apple:9000003/000000000000000f', 'hm-1', 'Year in Review', NULL,
   'An hour on the stories that shaped the harbor city this year.', '',
   '2025-12-30T06:00:00Z', '2025-12-30', 3600, 'https://media.invalid/hm-1.mp3', 'unplayed'),
  (16, 4, 'apple:9000004/0000000000000010', 'qr-4', 'Nylon Strings with Ines Duarte', NULL,
   'Ines Duarte on the first record she wore out, and three songs played in full.', '',
   '2026-11-14T15:00:00Z', '2026-11-14', 2940, 'https://media.invalid/qr-4.mp3', 'unplayed'),
  (17, 4, 'apple:9000004/0000000000000011', 'qr-3', 'Open Tunings', NULL,
   'A slide player explains why he never went back to standard tuning.', '',
   '2026-10-31T15:00:00Z', '2026-10-31', 2100, 'https://media.invalid/qr-3.mp3', 'unplayed'),
  (18, 4, 'apple:9000004/0000000000000012', 'qr-2', 'The Live Album', NULL,
   'One concert, one microphone, and the record that came out of it.', '',
   '2026-10-17T15:00:00Z', '2026-10-17', NULL, 'https://media.invalid/qr-2.mp3', 'unplayed'),
  (19, 4, 'apple:9000004/0000000000000013', 'qr-1', 'First Guitar', NULL,
   'Five players remember the instrument they started on.', '',
   '2026-10-03T15:00:00Z', '2026-10-03', 1740, 'https://media.invalid/qr-1.mp3', 'played');

CREATE TABLE playlists (
  id INTEGER PRIMARY KEY, name TEXT NOT NULL, kind TEXT NOT NULL CHECK (kind IN ('manual', 'smart')), rule TEXT
);
CREATE TABLE playlist_items (
  playlist_id INTEGER NOT NULL REFERENCES playlists(id), position INTEGER NOT NULL,
  episode_id INTEGER NOT NULL REFERENCES episodes(id), PRIMARY KEY (playlist_id, position)
);
INSERT INTO playlists VALUES
  (1, 'Weekend', 'manual', NULL),
  (2, 'Short and New', 'smart',
   '{"shows":null,"priority_shows":[],"state":"unplayed","min_minutes":null,"max_minutes":30,"max_age_days":14,"sort":"newest","limit":25}');
INSERT INTO playlist_items VALUES (1, 0, 5), (1, 1, 16), (1, 2, 2);

CREATE VIRTUAL TABLE episode_fts USING fts5(
  title, show_title, about, notes, content = '', tokenize = 'unicode61 remove_diacritics 2'
);
INSERT INTO episode_fts(rowid, title, show_title, about, notes)
  SELECT e.id, e.title, s.title, e.about, e.notes FROM episodes e JOIN shows s ON s.id = e.show_id;
