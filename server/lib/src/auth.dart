import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:doener_models/doener_models.dart';
import 'package:postgres/postgres.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'deps.dart';
import 'http.dart';
import 'photo_metadata.dart';
import 'testflight.dart';

const loginRequestTtl = Duration(minutes: 15);
const sessionTtl = Duration(days: 365);
const maxLoginRequestsPerHour = 5;
const maxCodeAttempts = 5;
const maxReviewCodeChecksPerHour = 5;

/// Per IP and 15 minutes, on top of the attempts per login request: links
/// carry a long token, codes only 6 digits.
const maxLinkChecksPerIp = 60;
const maxCodeChecksPerIp = 30;

const tooManyRequests = ApiException(429, 'Zu viele Anfragen – bitte später erneut versuchen.');

final _random = Random.secure();

String hashToken(String value) => sha256.convert(utf8.encode(value)).toString();

String randomToken() =>
    base64Url.encode(List<int>.generate(32, (_) => _random.nextInt(256))).replaceAll('=', '');

String randomCode() => _random.nextInt(1000000).toString().padLeft(6, '0');

/// Shipped clients show `error` as is, and the app has no language switch, so
/// the message carries both languages.
const signupClosed = ApiException.forbidden(
  'Die Registrierung ist noch geschlossen, für diese Adresse gibt es noch kein Konto.\n'
  'Sign-up is still closed, there is no account for this address yet.',
);

/// Select expressions for the profile picture of the user [alias].
String avatarColumns(String alias) =>
    '$alias.avatar, (SELECT up.id FROM user_photos up WHERE up.user_id = $alias.id) AS user_photo_id';

/// Read from `users` without an alias.
final accountColumns =
    'id, email, display_name, ${avatarColumns('users')}, diet, expert_mode, push_friends, push_new_places, push_friend_requests, push_reactions, updates_consent_at IS NOT NULL AS update_mails, '
    'CASE WHEN push_paused_until > now() THEN push_paused_until END AS push_paused_until, '
    'quiet_hours, quiet_days, quiet_start, quiet_end, phone_key IS NOT NULL AS discoverable';

AccountDto accountFromRow(Deps deps, Map<String, dynamic> row) => AccountDto(
      id: row['id'] as String,
      displayName: row['display_name'] as String,
      avatar: Avatar.parse(row['avatar']),
      photoId: row['user_photo_id'] as String?,
      diet: Diet.values.byName(row['diet'] as String),
      expertMode: row['expert_mode'] as bool,
      admin: deps.config.adminEmails.contains(row['email']),
      pushFriends: row['push_friends'] as bool,
      pushNewPlaces: row['push_new_places'] as bool,
      pushFriendRequests: row['push_friend_requests'] as bool,
      pushReactions: row['push_reactions'] as bool,
      updateMails: row['update_mails'] as bool,
      pushPausedUntil: row['push_paused_until'] as DateTime?,
      quietHours: row['quiet_hours'] as bool,
      quietDays: row['quiet_days'] as int,
      quietStart: row['quiet_start'] as int,
      quietEnd: row['quiet_end'] as int,
      discoverable: row['discoverable'] as bool,
    );

class AuthUser {
  final AccountDto account;
  AuthUser(this.account);
  String get id => account.id;
  String get displayName => account.displayName;
}

Future<AuthUser> requireUser(Deps deps, Request request) async {
  final header = request.headers['authorization'];
  if (header == null || !header.startsWith('Bearer ')) throw const ApiException.unauthorized();
  final tokenHash = hashToken(header.substring(7).trim());
  final row = await queryOne(
    deps.db,
    'SELECT $accountColumns, s.expires_at AS session_expires_at FROM sessions s '
    'JOIN users ON users.id = s.user_id '
    'WHERE s.token_hash = @hash AND s.expires_at > now()',
    {'hash': tokenHash},
  );
  if (row == null) throw const ApiException.unauthorized('Sitzung abgelaufen');
  final renewBefore = DateTime.now().toUtc().add(sessionTtl - const Duration(days: 1));
  if (!(row['session_expires_at'] as DateTime).isAfter(renewBefore)) {
    await deps.db.execute(
      Sql.named("UPDATE sessions SET expires_at = now() + interval '365 days' "
          "WHERE token_hash = @hash AND expires_at > now() AND expires_at <= now() + interval '364 days'"),
      parameters: {'hash': tokenHash},
    );
  }
  return AuthUser(accountFromRow(deps, row));
}

void mountAuth(Router router, Deps deps) {
  router.post('/auth/login', (Request request) async {
    final body = await readBody(request, LoginRequest.fromJson);
    if (!Validation.isValidEmail(body.email)) throw const ApiException.badRequest('Ungültige E-Mail-Adresse');
    final email = Validation.normalizeEmail(body.email);
    // Strangers get no mail. Shipped clients send no invite code, their friends'
    // links only work from the next build on.
    final hasAccount = await queryOne(deps.db, 'SELECT 1 FROM users WHERE email = @email', {'email': email}) != null;
    if (!hasAccount && !await _maySignUp(deps, email)) throw signupClosed;
    await _mailLoginCode(deps, email, inviteCode: Validation.clean(body.inviteCode));
    return noContent();
  });

  // POST /auth/invite {email, platform?} — admins let single testers past the
  // closed sign-up: the account exists first, then the tester logs in like any other.
  router.post('/auth/invite', (Request request) async {
    final admin = await requireAdmin(deps, request);
    final body = await readBody(request, InviteRequest.fromJson);
    if (!Validation.isValidEmail(body.email)) throw const ApiException.badRequest('Ungültige E-Mail-Adresse');
    return json((await inviteTester(deps, Validation.normalizeEmail(body.email), admin, platform: body.platform)).toJson());
  });

  router.post('/auth/verify', (Request request) async {
    final body = await readBody(request, VerifyRequest.fromJson);
    final ip = clientIp(request);
    final allowed = Validation.clean(body.token) != null
        ? await rateLimit(deps, 'link-checks-per-ip:$ip', maxLinkChecksPerIp, const Duration(minutes: 15))
        : await rateLimit(deps, 'code-checks-per-ip:$ip', maxCodeChecksPerIp, const Duration(minutes: 15));
    if (!allowed) throw tooManyRequests;
    final (email, storedInvite) = await _consumeLoginRequest(deps, body);

    var user = await queryOne(deps.db, 'SELECT $accountColumns FROM users WHERE email = @email', {'email': email});
    final isNewUser = user == null;
    if (isNewUser) {
      final inviteCode = Validation.clean(body.inviteCode) ?? storedInvite;
      if (!await _maySignUp(deps, email)) throw signupClosed;
      user = await _createUser(deps, email, inviteCode);
    }

    final token = randomToken();
    await deps.db.execute(
      Sql.named('INSERT INTO sessions (token_hash, user_id, expires_at) VALUES (@hash, @user:uuid, @expires)'),
      parameters: {
        'hash': hashToken(token),
        'user': user['id'],
        'expires': DateTime.now().toUtc().add(sessionTtl),
      },
    );
    return json(AuthResponse(token: token, user: accountFromRow(deps, user), isNewUser: isNewUser).toJson());
  });

  router.get('/auth/me', (Request request) async {
    final user = await requireUser(deps, request);
    return json(user.account.toJson());
  });

  router.post('/auth/logout', (Request request) async {
    await requireUser(deps, request);
    final token = request.headers['authorization']!.substring(7).trim();
    await deps.db.execute(Sql.named('DELETE FROM sessions WHERE token_hash = @hash'), parameters: {'hash': hashToken(token)});
    return noContent();
  });

  // PATCH /users/me — name, profile picture, diet, expert mode, push settings, pause and quiet
  // hours, news by mail; only what is set changes. Switching the mails on
  // keeps the time of the first consent as proof.
  router.patch('/users/me', (Request request) async {
    final user = await requireUser(deps, request);
    final body = await readBody(request, UpdateMeRequest.fromJson);
    final error = body.displayName == null ? null : Validation.displayNameError(body.displayName!);
    if (error != null) throw ApiException.badRequest(error);
    bool minute(int? m) => m == null || (m >= 0 && m < 24 * 60);
    if (!minute(body.quietStart) || !minute(body.quietEnd) || (body.quietDays != null && (body.quietDays! < 0 || body.quietDays! > 127))) {
      throw const ApiException.badRequest('Ungültige Ruhezeiten');
    }
    final photo = body.photoBase64 == null ? null : decodePhoto(body.photoBase64!, maxBytes: Validation.profilePhotoMaxBytes);
    try {
      final row = await deps.db.runTx((tx) async {
        if (photo != null || body.avatar != null) {
          // Two uploads at once take turns, there is only one photo per account.
          await tx.execute(Sql.named('SELECT 1 FROM users WHERE id = @me:uuid FOR UPDATE'), parameters: {'me': user.id});
          await tx.execute(Sql.named('DELETE FROM user_photos WHERE user_id = @me:uuid'), parameters: {'me': user.id});
        }
        if (photo != null) {
          await tx.execute(
            Sql.named('INSERT INTO user_photos (user_id, content_type, data) VALUES (@me:uuid, @type, @data:bytea)'),
            parameters: {'me': user.id, 'type': photo.type, 'data': photo.bytes},
          );
        }
        return queryOne(
          tx,
          'UPDATE users SET display_name = coalesce(@name:text, display_name), avatar = coalesce(@avatar:text, avatar), diet = coalesce(@diet:text, diet), '
          'expert_mode = coalesce(@expert:boolean, expert_mode), push_friends = coalesce(@friends:boolean, push_friends), '
          'push_new_places = coalesce(@places:boolean, push_new_places), '
          'push_friend_requests = coalesce(@requests:boolean, push_friend_requests), '
          'push_reactions = coalesce(@reactions:boolean, push_reactions), updates_consent_at = CASE '
          'WHEN @mails:boolean IS NULL THEN updates_consent_at WHEN @mails:boolean THEN coalesce(updates_consent_at, now()) END, '
          'push_paused_until = coalesce(@paused:timestamptz, push_paused_until), quiet_hours = coalesce(@quiet:boolean, quiet_hours), '
          'quiet_days = coalesce(@days:int2, quiet_days), quiet_start = coalesce(@start:int2, quiet_start), '
          'quiet_end = coalesce(@end:int2, quiet_end) '
          'WHERE id = @id:uuid '
          'RETURNING $accountColumns',
          {
            'name': body.displayName?.trim(),
            'avatar': body.avatar?.name,
            'diet': body.diet?.name,
            'expert': body.expertMode,
            'friends': body.pushFriends,
            'places': body.pushNewPlaces,
            'requests': body.pushFriendRequests,
            'reactions': body.pushReactions,
            'mails': body.updateMails,
            'paused': body.pushPausedUntil,
            'quiet': body.quietHours,
            'days': body.quietDays,
            'start': body.quietStart,
            'end': body.quietEnd,
            'id': user.id,
          },
        );
      });
      return json(accountFromRow(deps, row!).toJson());
    } on UniqueViolationException {
      throw const ApiException.conflict('Der Name ist schon vergeben.');
    }
  });

  // Account deletion — required by the App Store for apps with sign-up.
  router.delete('/users/me', (Request request) async {
    final user = await requireUser(deps, request);
    await deps.db.execute(Sql.named('DELETE FROM users WHERE id = @id:uuid'), parameters: {'id': user.id});
    return noContent();
  });
}

/// Landing page requests from before sign-up closed keep their way in; the
/// 90-day cleanup of `tester_requests` ends this by itself.
final signupClosedAt = DateTime.utc(2026, 10, 15, 14, 30);

/// Closed until Robin opens it: new accounts only for the allowlist, the
/// admins themselves, early tester requests or an admin's invite
/// ([inviteTester]). A friend's invite link only makes friends, so testers
/// can't bring in others.
Future<bool> _maySignUp(Deps deps, String email) async {
  final config = deps.config;
  if (config.signupOpen ||
      config.signupAllowlist.contains(email) ||
      config.adminEmails.contains(email) ||
      email == config.reviewEmail) {
    return true;
  }
  return await queryOne(
        deps.db,
        'SELECT 1 FROM tester_requests WHERE email = @email AND created_at < @closed '
        "AND created_at > now() - interval '90 days'",
        {'email': email, 'closed': signupClosedAt},
      ) !=
      null;
}

Future<AuthUser> requireAdmin(Deps deps, Request request) async {
  final user = await requireUser(deps, request);
  if (!user.account.admin) throw const ApiException.forbidden('Nur für Admins');
  return user;
}

/// Creates the account if needed and mails the login code. With [platform]
/// `ios`, Apple also mails the TestFlight invite; a failure there leaves the
/// account in place and shows in the result. [friendId] is whose invite link
/// brought the tester: the two are friends right away, as the link promised.
Future<InviteResult> inviteTester(Deps deps, String email, AuthUser admin, {String? platform, String? friendId}) async {
  var user = await queryOne(deps.db, 'SELECT id FROM users WHERE email = @email', {'email': email});
  if (user == null) {
    user = await _createUser(deps, email, null);
    if (friendId != null) {
      await deps.db.execute(
        Sql.named('UPDATE users SET invited_by = @friend:uuid WHERE id = @me:uuid'),
        parameters: {'friend': friendId, 'me': user['id']},
      );
      await deps.db.execute(
        Sql.named("INSERT INTO friendships (requester_id, addressee_id, status) VALUES (@friend:uuid, @me:uuid, 'accepted') "
            'ON CONFLICT (LEAST(requester_id, addressee_id), GREATEST(requester_id, addressee_id)) DO NOTHING'),
        parameters: {'friend': friendId, 'me': user['id']},
      );
    }
  }
  final ios = platform == 'ios';
  // The public TestFlight link only helps iPhones that Apple doesn't invite itself.
  await _mailLoginCode(deps, email,
      invitedBy: admin.displayName, testFlight: ios && deps.config.asc != null, android: platform == 'android');
  if (!ios) return const InviteResult();
  final asc = deps.config.asc;
  if (asc == null) return const InviteResult(testFlight: 'off');
  try {
    await TestFlight(asc, deps.httpClient).invite(email);
    return const InviteResult(testFlight: 'invited');
  } catch (e) {
    print('TestFlight invite for $email failed: $e');
    return const InviteResult(testFlight: 'failed');
  }
}

/// Mails a code and a magic link; [invitedBy] turns it into an invitation.
/// Invited [android] users get the APK instead of `APP_DOWNLOAD_URL`.
Future<void> _mailLoginCode(Deps deps, String email,
    {String? invitedBy, String? inviteCode, bool testFlight = false, bool android = false}) async {
  await deps.db.execute("DELETE FROM tester_requests WHERE created_at < now() - interval '90 days'");
  await deps.db.execute("DELETE FROM login_requests WHERE created_at < now() - interval '1 day'");
  await deps.db.execute('DELETE FROM sessions WHERE expires_at < now()');

  final recent = await queryOne(
    deps.db,
    "SELECT count(*)::int AS n FROM login_requests WHERE email = @email AND created_at > now() - interval '1 hour'",
    {'email': email},
  );
  if ((recent!['n'] as int) >= maxLoginRequestsPerHour) throw tooManyRequests;

  // The store reviewers can't read mails: their address takes the fixed code
  // and gets none. The limits above and per code still apply.
  final review = email == deps.config.reviewEmail;
  final code = review ? deps.config.reviewCode! : randomCode();
  final token = randomToken();
  await deps.db.execute(
    Sql.named('INSERT INTO login_requests (email, code_hash, token_hash, expires_at, invite_code) '
        'VALUES (@email, @code, @token, @expires, @invite:text)'),
    parameters: {
      'invite': inviteCode,
      'email': email,
      'code': hashToken(code),
      'token': hashToken(token),
      'expires': DateTime.now().toUtc().add(loginRequestTtl),
    },
  );
  if (review) return;

  final publicUrl = deps.config.publicUrl;
  final appUrl = android ? (publicUrl == null ? null : '$publicUrl/android') : deps.config.appDownloadUrl;
  await deps.mailer.send(
    to: email,
    requestedLogin: invitedBy == null,
    subject: invitedBy == null ? 'Dein Login-Code: $code' : '$invitedBy lädt dich zu Lieblingsdöner ein',
    text: '${invitedBy == null ? '' : '$invitedBy hat dir ein Konto bei Lieblingsdöner angelegt.\n\n'}'
        'Dein Code für Lieblingsdöner: $code\n\n'
        '${publicUrl == null ? '' : 'Oder direkt anmelden:\n$publicUrl/login?token=$token\n\n'}'
        '${testFlight ? 'Die iPhone-App kommt über TestFlight, die Einladung schickt dir Apple in einer eigenen Mail.\n\n' : invitedBy == null || appUrl == null ? '' : 'Die App für dein Handy:\n$appUrl\n\n'}'
        'Der Code ist ${loginRequestTtl.inMinutes} Minuten gültig. '
        '${invitedBy == null ? 'Falls du das nicht angefordert hast, ignoriere diese Mail einfach.' : 'Danach meldest du dich jederzeit mit dieser Adresse an.'}',
  );
}

var _nextRateLimitSweep = DateTime(0);

/// Counts [cost] hits for [key] in Postgres, so all instances share it; false
/// once it goes over [limit] within [window]. An expired window starts over.
Future<bool> rateLimit(Deps deps, String key, int limit, Duration window, {int cost = 1}) async {
  if (DateTime.now().isAfter(_nextRateLimitSweep)) {
    _nextRateLimitSweep = DateTime.now().add(window);
    await deps.db.execute('DELETE FROM rate_limits WHERE reset_at < now()');
  }
  // Both CASEs see the old row.
  final row = await queryOne(
    deps.db,
    "INSERT INTO rate_limits (key, count, reset_at) VALUES (@key, @cost:int4, now() + @seconds:int4 * interval '1 second') "
    'ON CONFLICT (key) DO UPDATE SET '
    'count = CASE WHEN rate_limits.reset_at <= now() THEN @cost:int4 ELSE rate_limits.count + @cost:int4 END, '
    'reset_at = CASE WHEN rate_limits.reset_at <= now() THEN excluded.reset_at ELSE rate_limits.reset_at END '
    'RETURNING count',
    {'key': key, 'seconds': window.inSeconds, 'cost': cost},
  );
  return (row!['count'] as int) <= limit;
}

/// Validates a code or magic-link token and returns the verified email with
/// the invite code given at the login request.
Future<(String, String?)> _consumeLoginRequest(Deps deps, VerifyRequest body) async {
  final token = Validation.clean(body.token);
  if (token != null) {
    final row = await queryOne(
      deps.db,
      'UPDATE login_requests SET used_at = now() '
      'WHERE token_hash = @hash AND used_at IS NULL AND expires_at > now() RETURNING email, invite_code',
      {'hash': hashToken(token)},
    );
    if (row == null) throw const ApiException.unauthorized('Link ungültig oder abgelaufen.');
    return (row['email'] as String, row['invite_code'] as String?);
  }

  final email = body.email == null ? null : Validation.normalizeEmail(body.email!);
  final code = body.code?.trim();
  if (email == null || code == null) throw const ApiException.badRequest('E-Mail und Code oder Token erforderlich');
  if (email == deps.config.reviewEmail &&
      !await rateLimit(deps, 'review-code-checks', maxReviewCodeChecksPerHour, const Duration(hours: 1))) {
    throw tooManyRequests;
  }

  const invalid = ApiException.unauthorized('Code ungültig oder abgelaufen.');
  // Every check counts before the comparison, so parallel guesses can't share one attempt.
  final row = await queryOne(
    deps.db,
    'UPDATE login_requests SET attempts = attempts + 1 '
    'WHERE id = (SELECT id FROM login_requests WHERE email = @email AND used_at IS NULL AND expires_at > now() '
    'ORDER BY created_at DESC LIMIT 1) AND attempts < @max:int4 RETURNING id, code_hash, invite_code',
    {'email': email, 'max': maxCodeAttempts},
  );
  if (row == null || row['code_hash'] != hashToken(code)) throw invalid;
  final used = await queryOne(
    deps.db,
    'UPDATE login_requests SET used_at = now() WHERE id = @id:uuid AND used_at IS NULL RETURNING id',
    {'id': row['id']},
  );
  if (used == null) throw invalid;
  return (email, row['invite_code'] as String?);
}

/// One-time login link for [email], valid like a mailed one, so an agent can
/// log the Savor preview into the live app: `server login-link <email>`.
/// Creates the account if needed; no code is mailed and none matches.
Future<String> loginLink(Deps deps, String email) async {
  final publicUrl = deps.config.publicUrl;
  if (publicUrl == null) throw StateError('PUBLIC_URL not set');
  if (await queryOne(deps.db, 'SELECT 1 FROM users WHERE email = @email', {'email': email}) == null) {
    await _createUser(deps, email, null);
  }
  final token = randomToken();
  await deps.db.execute(
    Sql.named('INSERT INTO login_requests (email, code_hash, token_hash, expires_at) VALUES (@email, @code, @token, @expires)'),
    parameters: {
      'email': email,
      'code': hashToken(randomToken()),
      'token': hashToken(token),
      'expires': DateTime.now().toUtc().add(loginRequestTtl),
    },
  );
  return '$publicUrl/login?token=$token';
}

/// New accounts get a random unique name; the app asks to change it afterwards.
/// [inviteCode] records whose link brought the account in, if it is known.
Future<Map<String, dynamic>> _createUser(Deps deps, String email, String? inviteCode) async {
  for (var attempt = 0; attempt < 10; attempt++) {
    final name = '${Validation.generatedNamePrefix}${1000 + _random.nextInt(9000)}';
    try {
      return (await queryOne(
        deps.db,
        'INSERT INTO users (email, display_name, invited_by) '
        'VALUES (@email, @name, (SELECT id FROM users WHERE invite_code = @invite:text)) '
        'RETURNING $accountColumns',
        {'email': email, 'name': name, 'invite': inviteCode},
      ))!;
    } on UniqueViolationException catch (e) {
      if (e.constraintName != 'users_display_name') rethrow;
    }
  }
  throw StateError('Could not generate a unique display name');
}
