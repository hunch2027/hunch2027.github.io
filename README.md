# Hunch

A daily prediction game for friends: five quick calls and a trivia bonus every day, locked at 1 PM ET.

Play at **https://hunch2027.github.io**

- `index.html` is the whole site (served by GitHub Pages).
- `supabase/setup.sql` sets up the database (Supabase project `hunch`). The browser only calls the `hunch_*` functions; owner jobs use the private `admin` schema.
- `tools/port.py` rebuilds `index.html` from the original claude.ai version of the page.

New calls are posted and graded by Claude every night at midnight ET.
