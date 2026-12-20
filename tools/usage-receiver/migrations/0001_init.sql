-- Raw events: one row per accepted event, the day only, no identifiers.
CREATE TABLE events (
  day TEXT NOT NULL,
  event TEXT NOT NULL,
  first INTEGER NOT NULL,
  version TEXT NOT NULL,
  os TEXT NOT NULL,
  arch TEXT NOT NULL,
  profile TEXT NOT NULL,
  item TEXT NOT NULL
);

CREATE INDEX events_day ON events (day);

-- Totals kept after raw rows pass 13 months.
CREATE TABLE monthly (
  month TEXT NOT NULL,
  event TEXT NOT NULL,
  version TEXT NOT NULL,
  os TEXT NOT NULL,
  profile TEXT NOT NULL,
  n INTEGER NOT NULL,
  PRIMARY KEY (month, event, version, os, profile)
);
