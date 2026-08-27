-- Applied only on first volume init. Keep connection headroom above the API pool (max 10).
ALTER SYSTEM SET max_connections = 100;
