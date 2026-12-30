import 'package:postgres/postgres.dart';

import 'config.dart';

Pool<void> openPool(Config config) => Pool.withEndpoints(
      [config.database],
      settings: PoolSettings(
        maxConnectionCount: 10,
        sslMode: config.databaseTls ? SslMode.require : SslMode.disable,
      ),
    );

/// SQL condition: place [alias] is open for business, neither closed for good
/// nor only announced. Same rule as `active_place_view`, for queries on `places`.
String isActivePlace(String alias) =>
    "$alias.business_status IS DISTINCT FROM 'CLOSED_PERMANENTLY' AND $alias.business_status IS DISTINCT FROM 'FUTURE_OPENING'";

/// Each entry is one migration; statements run in a single transaction.
/// Append only — never edit an entry that has shipped.
final migrations = <List<String>>[
  [
    // The previous Swift/Vapor backend used the same database. Its tables are
    // kept (moved with their indexes into their own schema), not dropped.
    'CREATE SCHEMA IF NOT EXISTS legacy_vapor',
    for (final table in ['_fluent_migrations', 'feedback', 'visits', 'reviews', 'friendships', 'users', 'doener_places'])
      'ALTER TABLE IF EXISTS public.$table SET SCHEMA legacy_vapor',
    '''CREATE TABLE places (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      google_place_id text NOT NULL UNIQUE,
      name text NOT NULL,
      latitude double precision NOT NULL,
      longitude double precision NOT NULL,
      address text,
      postal_code text,
      city text,
      opening_hours text,
      synced_at timestamptz NOT NULL DEFAULT now(),
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    'CREATE INDEX places_lat_lon ON places (latitude, longitude)',
    '''CREATE TABLE search_tiles (
      tile_key text PRIMARY KEY,
      searched_at timestamptz NOT NULL
    )''',
    '''CREATE TABLE users (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      email text NOT NULL UNIQUE,
      display_name text NOT NULL,
      live_place_id uuid REFERENCES places (id) ON DELETE SET NULL,
      live_until timestamptz,
      live_food_type text,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    'CREATE UNIQUE INDEX users_display_name ON users (lower(display_name))',
    '''CREATE TABLE login_requests (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      email text NOT NULL,
      code_hash text NOT NULL,
      token_hash text NOT NULL UNIQUE,
      attempts int NOT NULL DEFAULT 0,
      expires_at timestamptz NOT NULL,
      used_at timestamptz,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    'CREATE INDEX login_requests_email ON login_requests (email, created_at)',
    '''CREATE TABLE sessions (
      token_hash text PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      expires_at timestamptz NOT NULL,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    '''CREATE TABLE reviews (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      place_id uuid NOT NULL REFERENCES places (id) ON DELETE CASCADE,
      rating int NOT NULL CHECK (rating BETWEEN 1 AND 5),
      sauce_rating int CHECK (sauce_rating BETWEEN 1 AND 5),
      fleisch_rating int CHECK (fleisch_rating BETWEEN 1 AND 5),
      brot_rating int CHECK (brot_rating BETWEEN 1 AND 5),
      text text,
      special_note text,
      created_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now(),
      UNIQUE (user_id, place_id)
    )''',
    'CREATE INDEX reviews_place ON reviews (place_id)',
    '''CREATE TABLE visits (
      id uuid PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      place_id uuid NOT NULL REFERENCES places (id) ON DELETE CASCADE,
      visited_at timestamptz NOT NULL,
      comment text,
      food_type text,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    'CREATE INDEX visits_user ON visits (user_id, visited_at)',
    'CREATE INDEX visits_place ON visits (place_id)',
    '''CREATE TABLE friendships (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      requester_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      addressee_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      status text NOT NULL CHECK (status IN ('pending', 'accepted')),
      created_at timestamptz NOT NULL DEFAULT now(),
      CHECK (requester_id <> addressee_id)
    )''',
    // One friendship per pair, regardless of who asked first.
    '''CREATE UNIQUE INDEX friendships_pair ON friendships
      (LEAST(requester_id, addressee_id), GREATEST(requester_id, addressee_id))''',
    '''CREATE TABLE feedback (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid REFERENCES users (id) ON DELETE SET NULL,
      message text NOT NULL,
      screenshot bytea,
      app_version text,
      build_number text,
      platform text,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    '''CREATE TABLE shop_reports (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid REFERENCES users (id) ON DELETE SET NULL,
      name text NOT NULL,
      hint text,
      latitude double precision,
      longitude double precision,
      note text,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    // Community aggregates are computed on read — no denormalized counters to keep in sync.
    '''CREATE VIEW place_view AS
      SELECT p.*, s.avg_rating, COALESCE(s.review_count, 0) AS review_count, n.special_note
      FROM places p
      LEFT JOIN (
        SELECT place_id, avg(rating)::float8 AS avg_rating, count(*)::int AS review_count
        FROM reviews GROUP BY place_id
      ) s ON s.place_id = p.id
      LEFT JOIN LATERAL (
        SELECT special_note FROM reviews r
        WHERE r.place_id = p.id AND r.special_note IS NOT NULL
        ORDER BY r.updated_at DESC LIMIT 1
      ) n ON true''',
  ],
  [
    // Personal invite link: whoever opens it and signs in becomes a friend.
    'ALTER TABLE users ADD COLUMN invite_code text UNIQUE',
    // Whose link brought a new account in — to measure how invites spread.
    'ALTER TABLE users ADD COLUMN invited_by uuid REFERENCES users (id) ON DELETE SET NULL',
  ],
  [
    // Google tile searches per user and day — caps what a single account can cost.
    '''CREATE TABLE daily_searches (
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      day date NOT NULL,
      count int NOT NULL,
      PRIMARY KEY (user_id, day)
    )''',
  ],
  [
    // Diet and expert mode belong to the account, so the web app knows them too.
    "ALTER TABLE users ADD COLUMN diet text NOT NULL DEFAULT 'all' CHECK (diet IN ('all', 'vegetarian', 'vegan'))",
    'ALTER TABLE users ADD COLUMN expert_mode boolean NOT NULL DEFAULT false',
    // The main score per diet is derived from the ratings when a review is
    // saved (Diet.score). A review about falafel alone has no Döner score.
    'ALTER TABLE reviews ALTER COLUMN rating DROP NOT NULL',
    'ALTER TABLE reviews ADD COLUMN vegetarian_rating int CHECK (vegetarian_rating BETWEEN 1 AND 5)',
    'ALTER TABLE reviews ADD COLUMN vegan_rating int CHECK (vegan_rating BETWEEN 1 AND 5)',
    // What the reviewer says about the place; per place the majority counts.
    'ALTER TABLE reviews ADD COLUMN vegan_options boolean',
    'ALTER TABLE reviews ADD COLUMN ayran_homemade boolean',
    'ALTER TABLE reviews ADD COLUMN ingredients text[]',
    'ALTER TABLE reviews ADD COLUMN meat text',
    'ALTER TABLE reviews ADD COLUMN skewer text',
    'ALTER TABLE reviews ADD COLUMN bread text',
    // Ratings beyond sauce, meat and bread: falafel, pizza, ayran …
    '''CREATE TABLE review_items (
      review_id uuid NOT NULL REFERENCES reviews (id) ON DELETE CASCADE,
      item text NOT NULL,
      rating int NOT NULL CHECK (rating BETWEEN 1 AND 5),
      PRIMARY KEY (review_id, item)
    )''',
    'CREATE INDEX review_items_item ON review_items (item)',
    // Google announces openings: FUTURE_OPENING with a date ("YYYY-MM-DD", or
    // "YYYY-MM" without a day), OPERATIONAL once the shop is open.
    'ALTER TABLE places ADD COLUMN business_status text',
    'ALTER TABLE places ADD COLUMN opening_date text',
    'ALTER TABLE places ADD COLUMN opened_on date',
    // Places that haven't opened yet only show up as announcements.
    'DROP VIEW place_view',
    '''CREATE VIEW place_view AS
      SELECT p.*, s.avg_rating, COALESCE(s.review_count, 0) AS review_count,
        s.avg_vegetarian, COALESCE(s.vegetarian_count, 0) AS vegetarian_count,
        s.avg_vegan, COALESCE(s.vegan_count, 0) AS vegan_count, s.vegan_options
      FROM places p
      LEFT JOIN (
        SELECT place_id,
          avg(rating)::float8 AS avg_rating, count(rating)::int AS review_count,
          avg(vegetarian_rating)::float8 AS avg_vegetarian, count(vegetarian_rating)::int AS vegetarian_count,
          avg(vegan_rating)::float8 AS avg_vegan, count(vegan_rating)::int AS vegan_count,
          CASE WHEN count(*) FILTER (WHERE vegan_options) > count(*) FILTER (WHERE NOT vegan_options) THEN true
               WHEN count(*) FILTER (WHERE NOT vegan_options) > count(*) FILTER (WHERE vegan_options) THEN false
          END AS vegan_options
        FROM reviews GROUP BY place_id
      ) s ON s.place_id = p.id
      WHERE p.business_status IS DISTINCT FROM 'FUTURE_OPENING'
    ''',
  ],
  [
    // One photo per review, kept out of `reviews` so `r.*` stays small. A new
    // photo gets a new id, which makes its URL cacheable for good.
    '''CREATE TABLE review_photos (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      review_id uuid NOT NULL UNIQUE REFERENCES reviews (id) ON DELETE CASCADE,
      content_type text NOT NULL,
      data bytea NOT NULL,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
  ],
  [
    // Ratings go in half steps. The view reads the columns, so it is rebuilt.
    'DROP VIEW place_view',
    'ALTER TABLE reviews ALTER COLUMN rating TYPE real, ALTER COLUMN vegetarian_rating TYPE real, '
        'ALTER COLUMN vegan_rating TYPE real, ALTER COLUMN sauce_rating TYPE real, '
        'ALTER COLUMN fleisch_rating TYPE real, ALTER COLUMN brot_rating TYPE real',
    'ALTER TABLE review_items ALTER COLUMN rating TYPE real',
    '''CREATE VIEW place_view AS
      SELECT p.*, s.avg_rating, COALESCE(s.review_count, 0) AS review_count,
        s.avg_vegetarian, COALESCE(s.vegetarian_count, 0) AS vegetarian_count,
        s.avg_vegan, COALESCE(s.vegan_count, 0) AS vegan_count, s.vegan_options
      FROM places p
      LEFT JOIN (
        SELECT place_id,
          avg(rating)::float8 AS avg_rating, count(rating)::int AS review_count,
          avg(vegetarian_rating)::float8 AS avg_vegetarian, count(vegetarian_rating)::int AS vegetarian_count,
          avg(vegan_rating)::float8 AS avg_vegan, count(vegan_rating)::int AS vegan_count,
          CASE WHEN count(*) FILTER (WHERE vegan_options) > count(*) FILTER (WHERE NOT vegan_options) THEN true
               WHEN count(*) FILTER (WHERE NOT vegan_options) > count(*) FILTER (WHERE vegan_options) THEN false
          END AS vegan_options
        FROM reviews GROUP BY place_id
      ) s ON s.place_id = p.id
      WHERE p.business_status IS DISTINCT FROM 'FUTURE_OPENING'
    ''',
  ],
  [
    // Scheduled jobs (runSchedule). Claimed atomically, so with several API
    // instances each run happens once.
    'CREATE TABLE schedules (name text PRIMARY KEY, next_run_at timestamptz NOT NULL)',
    "INSERT INTO schedules (name, next_run_at) VALUES ('place_cache', now())",
  ],
  [
    // Requests from the landing page to join the TestFlight / Play test.
    '''CREATE TABLE tester_requests (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      email text NOT NULL,
      platform text NOT NULL,
      created_at timestamptz NOT NULL DEFAULT now(),
      UNIQUE (email, platform)
    )''',
  ],
  [
    // A friend's invite code lets a new address past the closed sign-up; the
    // magic link carries only the token, so the login request remembers it.
    'ALTER TABLE login_requests ADD COLUMN invite_code text',
  ],
  [
    // Blocking works both ways: neither sees the other's reviews or finds them.
    '''CREATE TABLE blocks (
      blocker_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      blocked_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      created_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY (blocker_id, blocked_id),
      CHECK (blocker_id <> blocked_id)
    )''',
    'CREATE INDEX blocks_blocked ON blocks (blocked_id)',
    // Reports of reviews, mailed to Robin. One per reporter and review.
    '''CREATE TABLE review_reports (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      review_id uuid NOT NULL REFERENCES reviews (id) ON DELETE CASCADE,
      reporter_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      reason text NOT NULL,
      note text,
      created_at timestamptz NOT NULL DEFAULT now(),
      UNIQUE (review_id, reporter_id)
    )''',
  ],
  [
    // What the Döner cost, in cents. The salad is a review item like falafel.
    'ALTER TABLE reviews ADD COLUMN price int CHECK (price BETWEEN 100 AND 3000)',
  ],
  [
    // Yearly best-of lists, frozen once the year is over (computeBestOf).
    // A year is claimed first, so it is computed once even with no city in it.
    'CREATE TABLE best_of_years (year int PRIMARY KEY, computed_at timestamptz NOT NULL DEFAULT now())',
    '''CREATE TABLE best_of (
      year int NOT NULL REFERENCES best_of_years (year),
      city text NOT NULL,
      category text NOT NULL CHECK (category IN ('overall', 'vegan')),
      rank int NOT NULL,
      place_id uuid NOT NULL REFERENCES places (id) ON DELETE CASCADE,
      average float8 NOT NULL,
      count int NOT NULL,
      PRIMARY KEY (year, city, category, rank)
    )''',
    'CREATE INDEX best_of_place ON best_of (place_id)',
    "INSERT INTO schedules (name, next_run_at) VALUES ('best_of', now())",
  ],
  [
    // Whose invite link brought a tester request; testers can't let others in themselves.
    'ALTER TABLE tester_requests ADD COLUMN invited_by uuid REFERENCES users(id) ON DELETE SET NULL',
  ],
  [
    // Push through FCM: one token per device, moved along when someone else signs in there.
    '''CREATE TABLE push_tokens (
      token text PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      platform text NOT NULL,
      updated_at timestamptz NOT NULL DEFAULT now()
    )''',
    'CREATE INDEX push_tokens_user ON push_tokens (user_id)',
    'ALTER TABLE users ADD COLUMN push_friends boolean NOT NULL DEFAULT true',
    'ALTER TABLE users ADD COLUMN push_new_places boolean NOT NULL DEFAULT true',
    // The city of the device's last position, for "a new shop opened".
    'ALTER TABLE users ADD COLUMN city text',
    // Friends hear about someone's check-ins at most every 3 hours.
    'ALTER TABLE users ADD COLUMN check_in_pushed_at timestamptz',
    '''CREATE TABLE friend_mutes (
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      muted_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      PRIMARY KEY (user_id, muted_id)
    )''',
    // Shops that opened before this migration were news long ago.
    'ALTER TABLE places ADD COLUMN opening_pushed_at timestamptz',
    'UPDATE places SET opening_pushed_at = now() WHERE opened_on IS NOT NULL',
  ],
  [
    '''CREATE VIEW active_place_view AS
      SELECT * FROM place_view
      WHERE business_status IS DISTINCT FROM 'CLOSED_PERMANENTLY'
    ''',
  ],
  [
    // Fixed-window counters of _rateLimit in auth.dart, shared by all instances.
    'CREATE TABLE rate_limits (key text PRIMARY KEY, count int NOT NULL, reset_at timestamptz NOT NULL)',
  ],
  [
    // A push is only a signal (type and event ID); the device fetches what it
    // is about with its fetch key. Events are kept for a week (push.dart).
    '''CREATE TABLE push_events (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      type text NOT NULL,
      title text NOT NULL,
      body text NOT NULL,
      place_id text,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    'CREATE INDEX push_events_created ON push_events (created_at)',
    // A refreshed token keeps the device's key, so a key may sit on several rows.
    'ALTER TABLE push_tokens ADD COLUMN fetch_key_hash text',
    'CREATE INDEX push_tokens_fetch_key ON push_tokens (fetch_key_hash)',
    // News: a card on Start and a mail for those who opted in (updates.dart).
    'ALTER TABLE users ADD COLUMN updates_consent_at timestamptz',
    'ALTER TABLE users ADD COLUMN unsubscribe_token uuid NOT NULL UNIQUE DEFAULT gen_random_uuid()',
    '''CREATE TABLE updates (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      slug text UNIQUE,
      title text NOT NULL,
      features text[] NOT NULL,
      in_app boolean NOT NULL DEFAULT true,
      by_mail boolean NOT NULL DEFAULT true,
      published_at timestamptz,
      created_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now()
    )''',
    '''CREATE TABLE update_dismissals (
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      update_id uuid NOT NULL REFERENCES updates (id) ON DELETE CASCADE,
      PRIMARY KEY (user_id, update_id)
    )''',
    '''CREATE TABLE update_deliveries (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      update_id uuid NOT NULL REFERENCES updates (id) ON DELETE CASCADE,
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'sending', 'sent', 'skipped', 'failed')),
      attempts int NOT NULL DEFAULT 0,
      attempted_at timestamptz,
      created_at timestamptz NOT NULL DEFAULT now(),
      UNIQUE (update_id, user_id)
    )''',
  ],
  [
    // Friends react to each other's check-ins and reviews, one emoji per person and post.
    '''CREATE TABLE reactions (
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      visit_id uuid REFERENCES visits (id) ON DELETE CASCADE,
      review_id uuid REFERENCES reviews (id) ON DELETE CASCADE,
      emoji text NOT NULL,
      created_at timestamptz NOT NULL DEFAULT now(),
      CHECK ((visit_id IS NULL) <> (review_id IS NULL))
    )''',
    'CREATE UNIQUE INDEX reactions_visit ON reactions (visit_id, user_id) WHERE visit_id IS NOT NULL',
    'CREATE UNIQUE INDEX reactions_review ON reactions (review_id, user_id) WHERE review_id IS NOT NULL',
  ],
  [
    // Fair notifications (push.dart): pause, quiet hours in the phone's time
    // zone, and the bell on Start with what was new since it was last opened.
    'ALTER TABLE users ADD COLUMN push_paused_until timestamptz',
    'ALTER TABLE users ADD COLUMN quiet_hours boolean NOT NULL DEFAULT true',
    // Bit 0 is Monday; a window counts for the day it starts on.
    'ALTER TABLE users ADD COLUMN quiet_days smallint NOT NULL DEFAULT 127 CHECK (quiet_days BETWEEN 0 AND 127)',
    'ALTER TABLE users ADD COLUMN quiet_start smallint NOT NULL DEFAULT 1320 CHECK (quiet_start BETWEEN 0 AND 1439)',
    'ALTER TABLE users ADD COLUMN quiet_end smallint NOT NULL DEFAULT 480 CHECK (quiet_end BETWEEN 0 AND 1439)',
    'ALTER TABLE users ADD COLUMN time_zone text',
    'ALTER TABLE users ADD COLUMN inbox_seen_at timestamptz',
    r'''CREATE FUNCTION in_quiet_hours(days int, start_min int, end_min int, local timestamp) RETURNS boolean
      LANGUAGE sql IMMUTABLE AS $$
        SELECT CASE
          WHEN start_min = end_min THEN false
          WHEN start_min < end_min THEN m >= start_min AND m < end_min AND (days >> (d - 1)) & 1 = 1
          ELSE (m >= start_min AND (days >> (d - 1)) & 1 = 1) OR (m < end_min AND (days >> ((d + 5) % 7)) & 1 = 1)
        END
        FROM (SELECT extract(hour FROM local)::int * 60 + extract(minute FROM local)::int AS m,
                     extract(isodow FROM local)::int AS d) t
      $$''',
    // Who checked in (several friends become one event), and new shops that
    // wait for the end of the quiet hours.
    'ALTER TABLE push_events ADD COLUMN actor_id uuid REFERENCES users (id) ON DELETE CASCADE',
    'ALTER TABLE push_events ADD COLUMN actors int NOT NULL DEFAULT 1',
    'ALTER TABLE push_events ADD COLUMN pending boolean NOT NULL DEFAULT false',
    'CREATE INDEX push_events_pending ON push_events (created_at) WHERE pending',
    'CREATE INDEX push_events_user ON push_events (user_id, created_at)',
  ],
  [
    // Opening hours only come with Place Details, at most 30 days old like all details.
    'ALTER TABLE places ADD COLUMN hours_synced_at timestamptz',
    'UPDATE places SET hours_synced_at = synced_at WHERE opening_hours IS NOT NULL',
    // Searches important regions ahead of users (prefetchPlaces).
    "INSERT INTO schedules (name, next_run_at) VALUES ('place_prefetch', now())",
  ],
  [
    'ALTER TABLE users ADD COLUMN push_friend_requests boolean NOT NULL DEFAULT true',
    'ALTER TABLE users ADD COLUMN push_reactions boolean NOT NULL DEFAULT true',
    'ALTER TABLE push_tokens ADD COLUMN social_pushes boolean NOT NULL DEFAULT false',
    'ALTER TABLE push_events ADD COLUMN source_id uuid',
    'CREATE UNIQUE INDEX push_events_source ON push_events (user_id, type, source_id)',
  ],
  [
    // Several meats per review (tester feedback of 12.11.2026).
    'ALTER TABLE reviews ADD COLUMN meats text[]',
    'UPDATE reviews SET meats = ARRAY[meat] WHERE meat IS NOT NULL',
    'ALTER TABLE reviews DROP COLUMN meat',
  ],
  [
    // Photos stored before uploads lost their metadata get stripped once (stripStoredPhotos).
    "INSERT INTO schedules (name, next_run_at) VALUES ('photo_metadata', now())",
  ],
  [
    // Whether the meat is halal, as far as the reviewer knows; per place the majority counts.
    'ALTER TABLE reviews ADD COLUMN halal boolean',
  ],
  [
    "ALTER TABLE reviews ADD COLUMN meat_distribution text CHECK (meat_distribution IN ('distributed', 'clumped'))",
  ],
  [
    '''CREATE TABLE post_comments (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      visit_id uuid REFERENCES visits(id) ON DELETE CASCADE,
      review_id uuid REFERENCES reviews(id) ON DELETE CASCADE,
      text text NOT NULL CHECK (length(text) BETWEEN 1 AND 1000),
      created_at timestamptz NOT NULL DEFAULT now(),
      CHECK (num_nonnulls(visit_id, review_id) = 1)
    )''',
    'CREATE INDEX post_comments_visit ON post_comments (visit_id, created_at DESC, id DESC)',
    'CREATE INDEX post_comments_review ON post_comments (review_id, created_at DESC, id DESC)',
  ],
  [
    // Contact search by phone number (discover.dart): the OPRF output of a
    // confirmed number, never the number itself.
    'ALTER TABLE users ADD COLUMN phone_key text UNIQUE',
    '''CREATE TABLE phone_codes (
      user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      phone_key text NOT NULL,
      code_hash text NOT NULL,
      attempts int NOT NULL DEFAULT 0,
      expires_at timestamptz NOT NULL
    )''',
    'CREATE INDEX phone_codes_user ON phone_codes (user_id)',
  ],
  [
    "ALTER TABLE reviews ADD COLUMN filling text NOT NULL DEFAULT 'fleisch' CHECK (filling IN ('fleisch', 'falafel', 'halloumi'))",
  ],
  [
    "CREATE INDEX update_deliveries_pending ON update_deliveries (created_at) WHERE status = 'pending'",
  ],
  [
    // The default draws one of the app's pictures (Avatar in doener_models) per
    // account, here also for those that exist. A new picture needs a new default.
    "ALTER TABLE users ADD COLUMN avatar text NOT NULL DEFAULT (ARRAY['doener', 'duerum', 'spiess', 'meister', 'ayran', "
        "'zwiebel', 'tomate', 'chili', 'falafel', 'knoblauch', 'pommes', 'zeichen'])[1 + floor(random() * 12)::int]",
    // The own photo instead. As with review_photos, a new one gets a new id.
    '''CREATE TABLE user_photos (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid NOT NULL UNIQUE REFERENCES users (id) ON DELETE CASCADE,
      content_type text NOT NULL,
      data bytea NOT NULL,
      created_at timestamptz NOT NULL DEFAULT now()
    )''',
    '''CREATE TABLE user_photo_reports (
      photo_id uuid NOT NULL REFERENCES user_photos (id) ON DELETE CASCADE,
      reporter_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
      reason text NOT NULL,
      note text,
      created_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY (photo_id, reporter_id)
    )''',
    'CREATE INDEX user_photo_reports_reporter ON user_photo_reports (reporter_id)',
  ],
];

Future<void> migrate(Pool<void> db) async {
  // Several instances may start together: the lock makes the others wait until one has migrated.
  await db.runTx((tx) async {
    await tx.execute('SELECT pg_advisory_xact_lock(hashtext(\'schema_migrations\'))');
    await tx.execute('CREATE TABLE IF NOT EXISTS schema_migrations '
        '(version int PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())');
    final applied = await tx.execute('SELECT coalesce(max(version), 0) FROM schema_migrations');
    final current = applied.first.first as int;

    for (var version = current + 1; version <= migrations.length; version++) {
      for (final statement in migrations[version - 1]) {
        await tx.execute(statement);
      }
      await tx.execute(Sql.named('INSERT INTO schema_migrations (version) VALUES (@v)'), parameters: {'v': version});
    }
  });
}

/// Runs [job] if the schedule [name] is due, then again after [every].
/// The claim moves the schedule on by an hour first: only one instance gets it,
/// and if that one dies mid-run, the job runs again an hour later.
Future<void> runSchedule(Session db, String name, Duration every, Future<void> Function() job) async {
  final claimed = await db.execute(
    Sql.named("UPDATE schedules SET next_run_at = now() + interval '1 hour' "
        'WHERE name = @name AND next_run_at <= now() RETURNING name'),
    parameters: {'name': name},
  );
  if (claimed.isEmpty) return;
  print('Schedule $name: running');
  await job();
  await db.execute(
    Sql.named("UPDATE schedules SET next_run_at = now() + @seconds:int4 * interval '1 second' WHERE name = @name"),
    parameters: {'name': name, 'seconds': every.inSeconds},
  );
  print('Schedule $name: done');
}
