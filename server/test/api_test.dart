@Tags(['db'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:doener_models/discover.dart';
import 'package:doener_models/doener_models.dart';
import 'package:doener_server/doener_server.dart';
import 'package:doener_server/src/auth.dart' show hashToken, maxCodeAttempts;
import 'package:doener_server/src/deps.dart' show queryOne;
import 'package:doener_server/src/db.dart' show migrations;
import 'package:doener_server/src/google_places.dart' show maxTileSearchesPerDay;
import 'package:doener_server/src/places.dart' show median;
import 'package:doener_server/src/prefetch.dart' show PrefetchArea;
import 'package:doener_server/src/ranking.dart' show usualPrice;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pointycastle/export.dart' show AEADParameters, AESEngine, GCMBlockCipher, InvalidCipherTextException, KeyParameter;
import 'package:postgres/postgres.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

/// Runs against a real Postgres. Set TEST_DB_PORT (and optionally
/// TEST_DB_HOST / TEST_DB_USER / TEST_DB_PASSWORD); the database
/// `doener_test` is recreated on every run.
class CapturingMailer implements Mailer {
  final sent = <({
    String to,
    String subject,
    String text,
    bool requestedLogin,
    String? replyTo,
    MailAttachment? attachment,
    String? html,
    Map<String, String> headers,
  })>[];
  @override
  Future<void> send({
    required String to,
    required String subject,
    required String text,
    bool requestedLogin = false,
    String? replyTo,
    MailAttachment? attachment,
    String? html,
    Map<String, String> headers = const {},
  }) async =>
      sent.add((to: to, subject: subject, text: text, requestedLogin: requestedLogin,
          replyTo: replyTo, attachment: attachment, html: html, headers: headers));
}

class CapturingPusher implements Pusher {
  final sent = <({List<String> tokens, String? title, String? body, Map<String, String> data})>[];

  /// Tokens FCM reports as uninstalled.
  final gone = <String>{};
  @override
  Future<List<String>> send(List<String> tokens, {String? title, String? body, Map<String, String> data = const {}}) async {
    sent.add((tokens: tokens, title: title, body: body, data: data));
    return [for (final t in tokens) if (gone.contains(t)) t];
  }
}

class CapturingSms implements SmsSender {
  final sent = <({String to, String text})>[];
  @override
  Future<void> send(String to, String text) async => sent.add((to: to, text: text));
}

/// Opens a directory box as the app does, null if [output] is the wrong key.
Map<String, dynamic>? openBox(List<int> output, String box) {
  final bytes = base64Decode(box);
  final cipher = GCMBlockCipher(AESEngine())
    ..init(false, AEADParameters(KeyParameter(discoverBoxKey(output)), 128, bytes.sublist(0, 12), Uint8List(0)));
  try {
    return jsonDecode(utf8.decode(cipher.process(bytes.sublist(12)))) as Map<String, dynamic>;
  } on InvalidCipherTextException {
    return null;
  }
}

void main() {
  final env = Platform.environment;
  final port = int.tryParse(env['TEST_DB_PORT'] ?? '');
  if (port == null) {
    test('api tests', () {}, skip: 'TEST_DB_PORT not set');
    return;
  }

  late Handler handler;
  late Config closedConfig;
  late Handler closedHandler;
  late Handler phoneHandler;
  final sms = CapturingSms();
  late Deps deps;
  late Pool<void> db;
  final mailer = CapturingMailer();
  final pusher = CapturingPusher();
  var googleCalls = 0;

  setUpAll(() async {
    Endpoint endpoint(String database) => Endpoint(
          host: env['TEST_DB_HOST'] ?? 'localhost',
          port: port,
          database: database,
          username: env['TEST_DB_USER'] ?? 'postgres',
          password: env['TEST_DB_PASSWORD'],
        );
    final admin = await Connection.open(endpoint('postgres'), settings: const ConnectionSettings(sslMode: SslMode.disable));
    await admin.execute('DROP DATABASE IF EXISTS doener_test WITH (FORCE)');
    await admin.execute('CREATE DATABASE doener_test');
    await admin.close();

    final config = Config(
      database: endpoint('doener_test'),
      publicUrl: 'https://doener.test',
      googlePlacesApiKey: 'fake-key',
      webDir: '/nonexistent',
      feedbackEmail: 'robin@doener.test',
      signupOpen: true,
      adminEmails: {'robin@doener.test'},
    );
    db = openPool(config);
    // Leftovers of the Vapor backend, as in production — same names as the new tables.
    await db.execute('CREATE TABLE _fluent_migrations (id uuid PRIMARY KEY)');
    await db.execute('CREATE TABLE users (id uuid PRIMARY KEY, apple_user_id text UNIQUE, display_name text UNIQUE)');
    await db.execute("INSERT INTO users VALUES (gen_random_uuid(), 'apple-1', 'Alter Tester')");
    await migrate(db);
    await migrate(db); // idempotent

    final google = MockClient((request) async {
      if (request.url.host == 'github.com') return http.Response(jsonEncode({'build': 42}), 200);
      googleCalls++;
      if (request.method == 'GET') {
        // Place Details refresh; the announced grill has opened by now.
        final id = request.url.pathSegments.last;
        return http.Response(
          jsonEncode({
            'id': id,
            'displayName': {'text': id == 'place-announced' ? 'Neuer Grill' : 'Kebap Haus'},
            'location': {'latitude': 48.0, 'longitude': 7.85},
            'regularOpeningHours': {
              'weekdayDescriptions': ['Montag: 11:00–22:00'],
            },
            if (id == 'place-announced') 'businessStatus': 'OPERATIONAL',
            'addressComponents': [
              {'longText': id == 'place-announced' ? 'Freiburg' : 'Berlin', 'types': ['locality']},
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      expect(request.headers['x-goog-fieldmask'], isNot(contains('regularOpeningHours')), reason: 'keeps searches at Pro');
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final low = body['locationRestriction']['rectangle']['low'] as Map<String, dynamic>;
      // Only the tile containing Freiburg's centre has shops.
      final hasShops = (low['latitude'] as num) <= 48.0 && (low['latitude'] as num) + 0.03 > 48.0 &&
          (low['longitude'] as num) <= 7.85 && (low['longitude'] as num) + 0.03 > 7.85;
      final places = hasShops
          ? [
              {
                'id': 'place-kebap',
                'displayName': {'text': 'Kebap Haus'},
                'location': {'latitude': 48.0, 'longitude': 7.85},
                'types': ['restaurant'],
                'addressComponents': [
                  {'longText': 'Berlin', 'types': ['locality']},
                ],
              },
              {
                'id': 'place-pizza',
                'displayName': {'text': 'Pizzeria Roma'},
                'location': {'latitude': 48.001, 'longitude': 7.851},
                'types': ['italian_restaurant'],
              },
              {
                'id': 'place-closed',
                'displayName': {'text': 'Alter Döner'},
                'location': {'latitude': 48.002, 'longitude': 7.852},
                'businessStatus': 'CLOSED_PERMANENTLY',
              },
            ]
          : [];
      return http.Response(jsonEncode({'places': places}), 200, headers: {'content-type': 'application/json'});
    });

    deps = Deps(db: db, config: config, mailer: mailer, httpClient: google, pusher: pusher);
    handler = buildHandler(deps);
    closedConfig = Config(
      database: config.database,
      publicUrl: config.publicUrl,
      webDir: config.webDir,
      signupAllowlist: {'liste@example.org'},
      adminEmails: {...config.adminEmails, 'chefin@example.org'},
      reviewEmail: 'review@example.org',
      reviewCode: '424242',
    );
    closedHandler = buildHandler(Deps(db: db, config: closedConfig, mailer: mailer, httpClient: google));
    final withPhones = Config(
      database: config.database,
      publicUrl: config.publicUrl,
      webDir: config.webDir,
      signupOpen: true,
      oprf: OprfServer.fromHex('2a' * 32),
    );
    phoneHandler = buildHandler(Deps(db: db, config: withPhones, mailer: mailer, httpClient: google, sms: sms));
  });

  tearDownAll(() => db.close());

  // Each call comes from its own address unless [ip] is given, so the limits per IP stay out of the way.
  var calls = 0;
  Future<(int, dynamic)> call(String method, String path,
      {Object? body, String? token, bool closed = false, bool phones = false, String? ip, bool legacyIngredients = false}) async {
    final response = await (closed ? closedHandler : phones ? phoneHandler : handler)(Request(
      method,
      Uri.parse('http://localhost/api/v1$path'),
      body: body == null ? null : jsonEncode(body),
      headers: {
        'content-type': 'application/json',
        if (!legacyIngredients) 'x-ingredient-format': '2',
        'x-forwarded-for': '203.0.113.1, ${ip ?? 'client-${calls++}'}',
        if (token != null) 'authorization': 'Bearer $token',
      },
    ));
    final text = await response.readAsString();
    return (response.statusCode, text.isEmpty ? null : jsonDecode(text));
  }

  /// What a push is about, fetched with the device's key as the app does.
  Future<(int, dynamic)> pushEvent(String id, String key) async {
    final response = await handler(Request('GET', Uri.parse('http://localhost/api/v1/push-events/$id'), headers: {'authorization': 'Push $key'}));
    final text = await response.readAsString();
    return (response.statusCode, text.isEmpty ? null : jsonDecode(text));
  }

  String lastCode() => RegExp(r'Lieblingsdöner: (\d{6})').firstMatch(mailer.sent.last.text)!.group(1)!;
  String lastLinkToken() => RegExp(r'login\?token=([\w-]+)').firstMatch(mailer.sent.last.text)!.group(1)!;

  Future<(String, UserDto)> signUp(String email, String name) async {
    expect((await call('POST', '/auth/login', body: {'email': email})).$1, 204);
    final (status, body) = await call('POST', '/auth/verify', body: {'email': email, 'code': lastCode()});
    expect(status, 200);
    final auth = AuthResponse.fromJson(body as Map<String, dynamic>);
    final (patched, user) = await call('PATCH', '/users/me', body: {'displayName': name}, token: auth.token);
    expect(patched, 200);
    return (auth.token, UserDto.fromJson(user as Map<String, dynamic>));
  }

  test('old Vapor tables are kept in the legacy schema', () async {
    final rows = await db.execute('SELECT display_name FROM legacy_vapor.users');
    expect(rows.single.single, 'Alter Tester');
    final moved = await db.execute("SELECT count(*)::int FROM pg_tables WHERE schemaname = 'legacy_vapor'");
    expect(moved.single.single, 2);
  });

  test('health checks the database', () async {
    final (status, body) = await call('GET', '/health');
    expect(status, 200);
    expect(body, {'status': 'ok', 'revision': 'dev'});
  });

  group('auth', () {
    for (final (platform, build) in [('ios', '96'), ('android', '88')]) {
      test('store app on $platform can create an account with just an email code', () async {
        final email = 'store-$platform@example.org';
        Future<Response> post(String path, Map<String, String> body) async => handler(Request(
          'POST',
          Uri.parse('http://localhost/api/v1/auth/$path'),
          body: jsonEncode(body),
          headers: {'content-type': 'application/json', 'x-app-platform': platform, 'x-app-build': build},
        ));
        expect((await post('login', {'email': email})).statusCode, 204);
        expect(mailer.sent.last.to, email);
        final response = await post('verify', {'email': email, 'code': lastCode()});
        expect(response.statusCode, 200);
        expect(jsonDecode(await response.readAsString())['isNewUser'], isTrue);
      });
    }

    test('magic link code flow', () async {
      expect((await call('POST', '/auth/login', body: {'email': 'kaputt'})).$1, 400);
      expect((await call('POST', '/auth/login', body: {'email': ' Anna@Example.org '})).$1, 204);
      expect(mailer.sent.last.to, 'anna@example.org');
      expect(mailer.sent.last.requestedLogin, isTrue);
      final code = lastCode();

      final wrong = code == '000000' ? '111111' : '000000';
      expect((await call('POST', '/auth/verify', body: {'email': 'anna@example.org', 'code': wrong})).$1, 401);

      final (status, body) = await call('POST', '/auth/verify', body: {'email': 'ANNA@example.org', 'code': code});
      expect(status, 200);
      final auth = AuthResponse.fromJson(body as Map<String, dynamic>);
      expect(auth.isNewUser, isTrue);
      expect(auth.user.displayName, startsWith('Döner-Fan-'));

      // Codes are single-use.
      expect((await call('POST', '/auth/verify', body: {'email': 'anna@example.org', 'code': code})).$1, 401);

      final (meStatus, me) = await call('GET', '/auth/me', token: auth.token);
      expect(meStatus, 200);
      expect(me['id'], auth.user.id);

      expect((await call('POST', '/auth/logout', token: auth.token)).$1, 204);
      expect((await call('GET', '/auth/me', token: auth.token)).$1, 401);
    });

    test('magic link token logs into the existing account', () async {
      await call('POST', '/auth/login', body: {'email': 'anna@example.org'});
      final (status, body) = await call('POST', '/auth/verify', body: {'token': lastLinkToken()});
      expect(status, 200);
      expect(body['isNewUser'], isFalse);
    });

    test('sessions last a year and slide at most once a day, including old sessions', () async {
      final (token, _) = await signUp('sliding@example.org', 'Sliding');
      final hash = hashToken(token);
      Future<DateTime> expiry() async =>
          (await queryOne(db, 'SELECT expires_at FROM sessions WHERE token_hash = @hash', {'hash': hash}))!['expires_at'] as DateTime;
      final initial = await expiry();
      expect(initial.difference(DateTime.now()).inDays, 364);
      expect((await call('GET', '/auth/me', token: token)).$1, 200);
      expect(await expiry(), initial);

      // A session issued by the old server is renewed on its next use.
      await db.execute(
        Sql.named("UPDATE sessions SET expires_at = now() + interval '180 days' WHERE token_hash = @hash"),
        parameters: {'hash': hash},
      );
      final responses = await Future.wait(List.generate(3, (_) => call('GET', '/auth/me', token: token)));
      expect(responses.map((response) => response.$1), everyElement(200));
      final renewed = await expiry();
      expect(renewed.difference(DateTime.now()).inDays, 364);
      expect((await call('GET', '/auth/me', token: token)).$1, 200);
      expect(await expiry(), renewed);

      await db.execute(
        Sql.named("UPDATE sessions SET expires_at = now() - interval '1 second' WHERE token_hash = @hash"),
        parameters: {'hash': hash},
      );
      final expired = await expiry();
      expect((await call('GET', '/auth/me', token: token)).$1, 401);
      expect(await expiry(), expired);
    });

    test('code is locked after too many wrong attempts', () async {
      await call('POST', '/auth/login', body: {'email': 'brute@example.org'});
      final code = lastCode();
      final wrong = code == '000000' ? '111111' : '000000';
      for (var i = 0; i < 5; i++) {
        await call('POST', '/auth/verify', body: {'email': 'brute@example.org', 'code': wrong});
      }
      expect((await call('POST', '/auth/verify', body: {'email': 'brute@example.org', 'code': code})).$1, 401);
    });

    test('regression: parallel wrong codes count as attempts, not one', () async {
      await call('POST', '/auth/login', body: {'email': 'race@example.org'});
      final code = lastCode();
      final wrong = code == '000000' ? '111111' : '000000';
      await Future.wait(List.generate(
        20,
        (_) => call('POST', '/auth/verify', body: {'email': 'race@example.org', 'code': wrong}),
      ));
      final row = await db.execute("SELECT attempts FROM login_requests WHERE email = 'race@example.org'");
      expect(row.single[0], maxCodeAttempts);
      expect((await call('POST', '/auth/verify', body: {'email': 'race@example.org', 'code': code})).$1, 401);
    });

    test('link and code checks are limited per IP, a blocked link stays usable', () async {
      await call('POST', '/auth/login', body: {'email': 'flood@example.org'});
      final token = lastLinkToken();
      for (var i = 0; i < 60; i++) {
        expect((await call('POST', '/auth/verify', body: {'token': 'invalid'}, ip: 'flood')).$1, 401);
      }
      expect((await call('POST', '/auth/verify', body: {'token': token}, ip: 'flood')).$1, 429);
      expect((await call('POST', '/auth/verify', body: {'token': token}, ip: 'elsewhere')).$1, 200);

      await call('POST', '/auth/login', body: {'email': 'flood@example.org'});
      final code = lastCode();
      for (var i = 0; i < 30; i++) {
        await call('POST', '/auth/verify', body: {'email': 'nobody@example.org', 'code': '000000'}, ip: 'guess');
      }
      final body = {'email': 'flood@example.org', 'code': code};
      expect((await call('POST', '/auth/verify', body: body, ip: 'guess')).$1, 429);
      await db.execute("UPDATE rate_limits SET reset_at = now() WHERE key = 'code-checks-per-ip:guess'");
      expect((await call('POST', '/auth/verify', body: body, ip: 'guess')).$1, 200);
    });

    test('the store reviewers log in with the fixed code, without a mail', () async {
      final mails = mailer.sent.length;
      Future<(int, dynamic)> verify(String code) =>
          call('POST', '/auth/verify', body: {'email': 'review@example.org', 'code': code}, closed: true);

      expect((await call('POST', '/auth/login', body: {'email': 'Review@example.org'}, closed: true)).$1, 204);
      expect(mailer.sent.length, mails);
      expect((await verify('000000')).$1, 401);
      final (status, body) = await verify('424242');
      expect(status, 200);
      expect(body['isNewUser'], isTrue);
      expect(body['user']['admin'], isFalse);
      expect((await verify('424242')).$1, 401, reason: 'single-use like any code');

      expect((await call('POST', '/auth/login', body: {'email': 'review@example.org'}, closed: true)).$1, 204);
      expect((await verify('424242')).$2['isNewUser'], isFalse);
      expect(mailer.sent.length, mails);
    });

    test('regression: new requests and different IPs do not reset the store review code limit', () async {
      await db.execute("DELETE FROM rate_limits WHERE key = 'review-code-checks'");
      Future<int> requestCode() async =>
          (await call('POST', '/auth/login', body: {'email': 'review@example.org'}, closed: true)).$1;
      Future<int> verify(String code) async =>
          (await call('POST', '/auth/verify', body: {'email': ' Review@example.org ', 'code': code}, closed: true)).$1;

      expect(await requestCode(), 204);
      expect(await verify(closedConfig.reviewCode!), 200);
      expect(await requestCode(), 204);
      expect(await Future.wait(List.generate(6, (_) => verify('wrong'))), unorderedEquals([401, 401, 401, 401, 429, 429]));

      expect(await requestCode(), 204);
      expect(await verify(closedConfig.reviewCode!), 429);
      expect((await call('POST', '/auth/verify', body: {'email': 'other@example.org', 'code': 'wrong'}, closed: true)).$1, 401);
      await db.execute("UPDATE rate_limits SET reset_at = now() WHERE key = 'review-code-checks'");
      expect(await verify(closedConfig.reviewCode!), 200);
    });

    test('login requests are rate limited', () async {
      for (var i = 0; i < 5; i++) {
        expect((await call('POST', '/auth/login', body: {'email': 'spam@example.org'})).$1, 204);
      }
      expect((await call('POST', '/auth/login', body: {'email': 'spam@example.org'})).$1, 429);
    });

    test('diet and expert mode follow the account', () async {
      final (token, _) = await signUp('vera@example.org', 'Vera');
      expect((await call('GET', '/auth/me', token: token)).$2['diet'], 'all');

      final (status, updated) = await call('PATCH', '/users/me', body: {'diet': 'vegan', 'expertMode': true}, token: token);
      expect(status, 200);
      expect(updated['displayName'], 'Vera', reason: 'the name stays');
      final account = AccountDto.fromJson((await call('GET', '/auth/me', token: token)).$2 as Map<String, dynamic>);
      expect(account.diet, Diet.vegan);
      expect(account.expertMode, isTrue);
      expect((await call('PATCH', '/users/me', body: {'diet': 'carnivore'}, token: token)).$1, 400);
    });

    test('display names are unique case-insensitively', () async {
      final (token, _) = await signUp('bert@example.org', 'Bert');
      await signUp('bert2@example.org', 'Bert2');
      final (status, _) = await call('PATCH', '/users/me', body: {'displayName': 'bert2'}, token: token);
      expect(status, 409);
    });
  });

  group('places, visits, reviews, social', () {
    late String anna;
    late String bob;
    late UserDto bobUser;
    late UserDto annaUser;

    setUpAll(() async {
      (anna, annaUser) = await signUp('anna2@example.org', 'Anna');
      (bob, bobUser) = await signUp('bob@example.org', 'Bob');
    });

    test('map area sync filters and caches Google results', () async {
      const bbox = '/places?minLat=47.99&minLon=7.84&maxLat=48.01&maxLon=7.86';
      final (status, body) = await call('GET', bbox, token: anna);
      expect(status, 200);
      expect((body as List).map((p) => p['placeId']), ['place-kebap']);
      expect(body.single['city'], 'Berlin');
      final callsAfterFirst = googleCalls;
      expect(callsAfterFirst, greaterThan(0));

      await call('GET', bbox, token: bob);
      expect(googleCalls, callsAfterFirst, reason: 'tiles are cached, including empty ones');

      expect((await call('GET', '/places?minLat=10&minLon=10&maxLat=5&maxLon=11', token: anna)).$1, 400);
      expect((await call('GET', '/places/unknown')).$1, 404);
    });

    test('opening hours come from Place Details when a shop is opened', () async {
      final (_, before) = await call('GET', '/places/place-kebap');
      expect(before['openingHours'], isNull, reason: 'the map\'s search leaves them out');
      final calls = googleCalls;

      final (_, opened) = await call('GET', '/places/place-kebap', token: anna);
      expect(opened['openingHours'], 'Montag: 11:00–22:00');
      expect(googleCalls, calls + 1);

      await call('GET', '/places/place-kebap', token: bob);
      expect(googleCalls, calls + 1, reason: 'asked once per 25 days');
    });

    test('regression: searching by city or shop name with a partial city returns no shops', () async {
      for (final q in ['BERLIN', 'kebap+ber', 'Ber++Keb']) {
        final (_, found) = await call('GET', '/places/search?q=$q', token: anna);
        expect((found as List).map((p) => p['placeId']), ['place-kebap']);
      }
      final (_, missing) = await call('GET', '/places/search?q=kebap+hamburg', token: anna);
      expect(missing, isEmpty);
    });

    test('the shop search finds every known shop by name', () async {
      final (status, found) = await call('GET', '/places/search?q=KEBAP&lat=48&lon=7.85', token: anna);
      expect(status, 200);
      expect((found as List).map((p) => p['placeId']), ['place-kebap']);
      expect((await call('GET', '/places/search?q=keb')).$1, 401);
      expect((await call('GET', '/places/search?q=k', token: anna)).$1, 400);
      final (_, wildcard) = await call('GET', '/places/search?q=%25%25', token: anna);
      expect(wildcard, isEmpty, reason: '% is a character, not a wildcard');
    });

    test('Google searches need a login and are capped per user and day', () async {
      final (carl, _) = await signUp('carl@example.org', 'Carl');
      final (dora, _) = await signUp('dora@example.org', 'Dora');
      // Two areas of 4×4 empty tiles — each tile costs exactly one search.
      const first = '/places?minLat=10.001&minLon=10.001&maxLat=10.1&maxLon=10.1';
      const second = '/places?minLat=10.001&minLon=10.121&maxLat=10.1&maxLon=10.22';
      final before = googleCalls;

      expect((await call('GET', first)).$1, 401);
      expect(googleCalls, before);

      expect((await call('GET', first, token: carl)).$1, 200);
      expect((await call('GET', second, token: carl)).$1, 200, reason: 'known places are still served');
      expect(googleCalls - before, maxTileSearchesPerDay);

      // Tiles Carl couldn't search stay open for others.
      expect((await call('GET', second, token: dora)).$1, 200);
      expect(googleCalls - before, 32);
    });

    test('full map tiles are searched in quarters, and the app hears of the daily limit', () async {
      final (erik, erikUser) = await signUp('erik@example.org', 'Erik');
      final (fiona, _) = await signUp('fiona@example.org', 'Fiona');
      const tiles = [Tile(1333, 1000), Tile(1335, 1000)];
      // Searches around each hotspot are full down to 0.015° and complete below.
      final hotspots = [for (final t in tiles) (t.minLat + 0.001, t.minLon + 0.001)];
      var requests = 0;
      final google = MockClient((request) async {
        requests++;
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final r = body['locationRestriction']['rectangle'] as Map<String, dynamic>;
        final (s, w, n, e) = (r['low']['latitude'] as num, r['low']['longitude'] as num, r['high']['latitude'] as num, r['high']['longitude'] as num);
        final full = n - s > 0.01 && hotspots.any((h) => s <= h.$1 && h.$1 < n && w <= h.$2 && h.$2 < e);
        final page = int.parse(body['pageToken'] as String? ?? '0');
        return http.Response(
          jsonEncode({
            'places': [
              {
                'id': 'split-$s-$w-$n-$page',
                'displayName': {'text': 'Split Döner'},
                'location': {'latitude': (s + n) / 2 + page * 0.00001, 'longitude': (w + e) / 2},
              },
            ],
            if (full) 'nextPageToken': '${page + 1}',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final splitHandler = buildHandler(Deps(db: db, config: deps.config, mailer: LogMailer(), httpClient: google));
      Future<(List<dynamic>, String?)> load(Tile t, String token) async {
        final response = await splitHandler(Request(
          'GET',
          Uri.parse('http://localhost/api/v1/places?minLat=${t.minLat + 0.0005}&minLon=${t.minLon + 0.0005}'
              '&maxLat=${t.maxLat - 0.0005}&maxLon=${t.maxLon - 0.0005}'),
          headers: {'authorization': 'Bearer $token', 'x-forwarded-for': '203.0.113.1, client-${calls++}'},
        ));
        expect(response.statusCode, 200);
        return (jsonDecode(await response.readAsString()) as List, response.headers[searchLimitHeader]);
      }

      Future<int> searchesOf(String userId) async =>
          (await queryOne(db, 'SELECT count FROM daily_searches WHERE user_id = @u:uuid AND day = current_date', {'u': userId}))!['count'] as int;

      final (found, limit) = await load(tiles.first, erik);
      expect(requests, 3 + (3 + 3) + 4, reason: 'the tile and one quarter are full, the quarter\'s quarters are not');
      expect(found, hasLength(3 + (3 + 3) + 4));
      expect(limit, isNull);
      expect(await searchesOf(erikUser.id), 1 + 4 + 4);

      // Five searches short: the second tile's split doesn't fit any more.
      await db.execute(Sql.named('UPDATE daily_searches SET count = @n:int4 WHERE user_id = @u:uuid'),
          parameters: {'n': maxTileSearchesPerDay - 4, 'u': erikUser.id});
      final (partial, reached) = await load(tiles.last, erik);
      expect((partial.length, reached), (3, 'reached'), reason: 'the tile\'s own search is kept');
      expect(await searchesOf(erikUser.id), maxTileSearchesPerDay - 3);
      final open = await queryOne(db, 'SELECT count(*)::int AS n FROM search_tiles WHERE tile_key = @k', {'k': tiles.last.key});
      expect(open!['n'], 0, reason: 'the tile stays open');

      requests = 0;
      final (all, _) = await load(tiles.last, fiona);
      expect((requests, all.length), (13, 13), reason: 'someone with searches left completes it');
      expect((await load(tiles.last, erik)).$2, isNull, reason: 'searched tiles don\'t count');
    });

    test('visits are idempotent and only fresh ones go live', () async {
      const id = '11111111-2222-4333-8444-555555555555';
      final visit = {'id': id, 'visitedAt': DateTime.now().toUtc().toIso8601String(), 'foodType': 'yufka'};
      final (created, body) = await call('POST', '/places/place-kebap/visits', body: visit, token: anna);
      expect(created, 201);
      expect(body['placeName'], 'Kebap Haus');
      expect((await call('POST', '/places/place-kebap/visits', body: visit, token: anna)).$1, 200);
      expect((await call('POST', '/places/place-kebap/visits', body: visit, token: bob)).$1, 409);

      final (_, mine) = await call('GET', '/me/visits', token: anna);
      expect(mine, hasLength(1));

      expect(
        (await call('POST', '/places/place-kebap/visits',
                body: {'id': '11111111-2222-4333-8444-555555555556', 'visitedAt': '2020-01-01T12:00:00Z', 'foodType': 'sushi'},
                token: anna))
            .$1,
        400,
      );
      expect(
        (await call('POST', '/places/place-pizza/visits',
                body: {'id': '11111111-2222-4333-8444-555555555557', 'visitedAt': '2020-01-01T12:00:00Z'}, token: anna))
            .$1,
        404,
        reason: 'filtered places were never stored',
      );
      expect((await call('POST', '/places/place-kebap/visits', body: visit)).$1, 401);
    });

    test('friendship: asking back accepts', () async {
      final (_, found) = await call('GET', '/users/search?q=bo', token: anna);
      expect((found as List).map((u) => u['displayName']), contains('Bob'));

      final (s1, f1) = await call('POST', '/friends/requests', body: {'userId': bobUser.id}, token: anna);
      expect(s1, 200);
      expect(f1['status'], 'pending');
      expect(f1['direction'], 'outgoing');

      final (_, bobList) = await call('GET', '/friends', token: bob);
      expect(bobList.single['direction'], 'incoming');

      final (_, f2) = await call('POST', '/friends/requests', body: {'userId': annaUser.id}, token: bob);
      expect(f2['status'], 'accepted');
      expect(f2['id'], f1['id']);

      final (_, live) = await call('GET', '/feed/live', token: bob);
      expect((live as List).single['placeName'], 'Kebap Haus');
      expect(live.single['foodType'], 'yufka');
    });

    test('social pushes: private signals, deduplication, grouping and delivery preferences', () async {
      final (owner, ownerUser) = await signUp('push-owner@example.org', 'PushOwner');
      final (actor, actorUser) = await signUp('push-actor@example.org', 'PushActor');
      final (third, thirdUser) = await signUp('push-third@example.org', 'PushThird');
      final key = 's' * 43;
      await call('PATCH', '/users/me', body: {'quietHours': false, 'pushNewPlaces': false}, token: owner);
      await call('PUT', '/me/push-token', body: {'token': 'tok-social-legacy', 'platform': 'ios', 'fetchKey': 'l' * 43}, token: owner);
      await call('PUT', '/me/push-token', body: {'token': 'tok-social', 'platform': 'android', 'fetchKey': key, 'socialPushes': true}, token: owner);
      final before = pusher.sent.length;
      final (_, firstRequest) = await call('POST', '/friends/requests', body: {'userId': ownerUser.id}, token: actor);
      expect(pusher.sent.length, before + 1);
      final invitation = pusher.sent.last;
      expect(invitation.tokens, ['tok-social']);
      expect((invitation.title, invitation.body), (null, null));
      expect(invitation.data.keys, unorderedEquals(['type', 'id']));
      expect(invitation.data['type'], 'friend_request');
      final details = (await pushEvent(invitation.data['id']!, key)).$2;
      expect(details['title'], contains('PushActor'));
      await call('POST', '/friends/requests', body: {'userId': ownerUser.id}, token: actor);
      await call('DELETE', '/friends/${firstRequest['id']}', token: actor);
      final (_, request) = await call('POST', '/friends/requests', body: {'userId': ownerUser.id}, token: actor);
      expect(pusher.sent.length, before + 1, reason: 'withdrawing and asking again does not repeat a push');
      await call('POST', '/friends/${request['id']}/accept', token: owner);
      await call('POST', '/friends/requests', body: {'userId': actorUser.id}, token: owner);
      expect(pusher.sent.length, before + 1, reason: 'no duplicate or acceptance push');

      await call('GET', '/places?minLat=47.99&minLon=7.84&maxLat=48.01&maxLon=7.86', token: owner);
      final (_, review) = await call('PUT', '/places/place-kebap/review', body: {'sauceRating': 4}, token: owner);
      final reviewId = review['id'];
      expect((await call('PUT', '/reviews/$reviewId/reaction', body: {'emoji': '🤤'}, token: actor)).$1, 204);
      expect(pusher.sent.length, before + 2);
      final reaction = pusher.sent.last;
      expect(reaction.data['type'], 'reaction');
      expect((reaction.title, reaction.body), (null, null));
      expect((await pushEvent(reaction.data['id']!, key)).$2['placeId'], 'place-kebap');
      await call('PUT', '/reviews/$reviewId/reaction', body: {'emoji': '🥙'}, token: actor);
      expect(pusher.sent.length, before + 2, reason: 'changing an emoji does not notify again');
      await call('DELETE', '/reviews/$reviewId/reaction', token: actor);
      await call('PUT', '/reviews/$reviewId/reaction', body: {'emoji': '🤤'}, token: actor);
      expect(pusher.sent.length, before + 2, reason: 'removing and adding a reaction does not repeat a push');

      await call('POST', '/friends/requests', body: {'userId': thirdUser.id}, token: owner);
      await call('POST', '/friends/requests', body: {'userId': ownerUser.id}, token: third);
      await call('PUT', '/reviews/$reviewId/reaction', body: {'emoji': '🙋'}, token: third);
      expect(pusher.sent.last.data['id'], reaction.data['id'], reason: 'same post replaces the notification');
      expect((await pushEvent(reaction.data['id']!, key)).$2['title'], 'Neue Reaktionen auf deinen Post');

      final (_, settings) = await call('PATCH', '/users/me', body: {'pushFriendRequests': false, 'pushReactions': false}, token: owner);
      expect(settings['pushFriendRequests'], isFalse);
      expect(settings['pushReactions'], isFalse);
      final muted = pusher.sent.length;
      await call('DELETE', '/reviews/$reviewId/reaction', token: actor);
      await call('PUT', '/reviews/$reviewId/reaction', body: {'emoji': '🤤'}, token: actor);
      final (fourth, _) = await signUp('push-fourth@example.org', 'PushFourth');
      await call('POST', '/friends/requests', body: {'userId': ownerUser.id}, token: fourth);
      expect(pusher.sent.length, muted);

      await db.execute("UPDATE rate_limits SET reset_at = now() - interval '1 minute' WHERE key LIKE 'social-push:%'");
      await call('PATCH', '/users/me', body: {'pushFriendRequests': true, 'pushReactions': true,
        'pushPausedUntil': DateTime.now().toUtc().add(const Duration(hours: 1)).toIso8601String()}, token: owner);
      final (fifth, _) = await signUp('push-fifth@example.org', 'PushFifth');
      final (_, pendingRequest) = await call('POST', '/friends/requests', body: {'userId': ownerUser.id}, token: fifth);
      await call('DELETE', '/reviews/$reviewId/reaction', token: actor);
      await call('PUT', '/reviews/$reviewId/reaction', body: {'emoji': '🤤'}, token: actor);
      await pushPending(deps);
      expect(pusher.sent.length, muted, reason: 'paused');
      await call('POST', '/me/inbox/seen', token: owner);
      await call('DELETE', '/reviews/$reviewId/reaction', token: third);
      await call('PUT', '/reviews/$reviewId/reaction', body: {'emoji': '🥙'}, token: third);
      await call('DELETE', '/friends/${pendingRequest['id']}', token: fifth);
      await call('PATCH', '/users/me', body: {'pushPausedUntil': '2020-01-01T00:00:00Z'}, token: owner);
      await pushPending(deps);
      expect(pusher.sent.length, muted + 1, reason: 'only the new reaction survives');
      expect(pusher.sent.last.data['type'], 'reaction');
      expect(pusher.sent.last.tokens, ['tok-social'], reason: 'pending pushes also skip older apps');
      await pushPending(deps);
      expect(pusher.sent.length, muted + 1, reason: 'delivered once');
      await call('DELETE', '/users/me', token: owner);
    });

    test('push: friends hear about a check-in happening now, at most every 3 hours', () async {
      // Quiet hours are on by default; this test may run at night.
      await call('PATCH', '/users/me', body: {'quietHours': false}, token: bob);
      final key = 'k' * 43;
      final token = {'token': 'tok-bob', 'platform': 'android', 'latitude': 48.0, 'longitude': 7.85, 'fetchKey': key};
      expect((await call('PUT', '/me/push-token', body: token, token: bob)).$1, 204);
      final city = await db.execute(Sql.named('SELECT city FROM users WHERE id = @id:uuid'), parameters: {'id': bobUser.id});
      expect(city.first.first, 'Berlin', reason: 'the city of the nearest shop');

      var n = 0;
      Future<void> checkIn({Duration ago = Duration.zero, bool waitForPush = false}) async {
        final sentBefore = pusher.sent.length;
        n++;
        final visit = {
          'id': '22222222-2222-4222-8222-${'$n'.padLeft(12, '0')}',
          'visitedAt': DateTime.now().toUtc().subtract(ago).toIso8601String(),
          'foodType': 'yufka',
        };
        expect((await call('POST', '/places/place-kebap/visits', body: visit, token: anna)).$1, 201);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        for (var attempt = 0; waitForPush && pusher.sent.length == sentBefore && attempt < 50; attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }

      final before = pusher.sent.length;
      await checkIn(ago: const Duration(hours: 2));
      expect(pusher.sent.length, before, reason: 'a check-in synced late is no news');
      await checkIn(waitForPush: true);
      expect(pusher.sent.length, before + 1);
      final push = pusher.sent.last;
      expect(push.tokens, ['tok-bob']);
      expect((push.title, push.body), (null, null), reason: 'only a signal');
      expect(push.data.keys, unorderedEquals(['type', 'id']));
      expect(push.data['type'], 'friend_check_in');
      final (status, event) = await pushEvent(push.data['id']!, key);
      expect(status, 200);
      final details = PushEventDto.fromJson(event as Map<String, dynamic>);
      expect(details.title, 'Anna isst gerade 🌯');
      expect(details.body, startsWith('bei Kebap Haus'));
      expect(details.placeId, 'place-kebap');
      expect((await pushEvent(push.data['id']!, 'x' * 43)).$1, 404, reason: 'another device');
      final eventId = {'id': push.data['id']};
      await db.execute(Sql.named("UPDATE push_events SET created_at = now() - interval '8 days' WHERE id = @id:uuid"), parameters: eventId);
      expect((await pushEvent(push.data['id']!, key)).$1, 404, reason: 'kept a week');
      await deleteOldPushEvents(deps);
      final left = await db.execute(Sql.named('SELECT count(*)::int FROM push_events WHERE id = @id:uuid'), parameters: eventId);
      expect(left.single.single, 0);
      final (unauthorized, _) = await call('GET', '/push-events/${push.data['id']}', token: anna);
      expect(unauthorized, 401, reason: 'the session is no fetch key');
      await checkIn();
      expect(pusher.sent.length, before + 1, reason: 'at most every 3 hours');

      Future<void> resetLimit() =>
          db.execute(Sql.named('UPDATE users SET check_in_pushed_at = NULL WHERE id = @id:uuid'), parameters: {'id': annaUser.id});
      await resetLimit();
      expect((await call('PUT', '/me/mutes/${annaUser.id}', token: bob)).$1, 204);
      final (_, friends) = await call('GET', '/friends', token: bob);
      expect((friends as List).single['muted'], isTrue);
      await checkIn();
      expect(pusher.sent.length, before + 1, reason: 'muted');
      expect((await call('DELETE', '/me/mutes/${annaUser.id}', token: bob)).$1, 204);
      expect((await call('PATCH', '/users/me', body: {'pushFriends': false}, token: bob)).$2['pushFriends'], isFalse);
      await checkIn();
      expect(pusher.sent.length, before + 1, reason: 'switched off');
      await call('PATCH', '/users/me', body: {'pushFriends': true}, token: bob);

      pusher.gone.add('tok-bob');
      await checkIn(waitForPush: true);
      expect(pusher.sent.length, before + 2);
      final tokens = await db.execute('SELECT count(*)::int FROM push_tokens');
      expect(tokens.first.first, 0, reason: 'a token FCM no longer knows is dropped');
      pusher.gone.clear();

      // Shipped clients have no fetch key: a neutral notification, no details.
      await call('PUT', '/me/push-token', body: {...token}..remove('fetchKey'), token: bob);
      await resetLimit();
      await checkIn(waitForPush: true);
      expect(pusher.sent.last.title, 'Lieblingsdöner');
      expect(pusher.sent.last.body, neutralPushText('friend_check_in').$2);
      expect(pusher.sent.last.data, isEmpty);
      expect((await call('DELETE', '/me/push-tokens/tok-bob', token: bob)).$1, 204);
      expect((await db.execute('SELECT count(*)::int FROM push_tokens')).first.first, 0);
    });

    test('quiet hours: a window over midnight counts for the day it starts on', () async {
      Future<bool> quiet(int days, int start, int end, String local) async => (await db.execute(
            Sql.named('SELECT in_quiet_hours(@d:int4, @s:int4, @e:int4, @l:text::timestamp)'),
            parameters: {'d': days, 's': start, 'e': end, 'l': local},
          ))
              .single
              .single as bool;
      // 26.10.2026 is a Monday.
      expect(await quiet(127, 1320, 480, '2026-10-26 23:30'), isTrue);
      expect(await quiet(127, 1320, 480, '2026-10-26 07:59'), isTrue);
      expect(await quiet(127, 1320, 480, '2026-10-26 08:00'), isFalse);
      expect(await quiet(127, 1320, 480, '2026-10-26 21:59'), isFalse);
      const weekdays = 31;
      expect(await quiet(weekdays, 1320, 480, '2026-10-31 23:00'), isFalse, reason: 'Saturday night is free');
      expect(await quiet(weekdays, 1320, 480, '2026-10-31 07:00'), isTrue, reason: "Friday's night");
      expect(await quiet(weekdays, 1320, 480, '2026-11-02 07:00'), isFalse, reason: "Sunday's night");
      expect(await quiet(1, 780, 840, '2026-10-26 13:30'), isTrue);
      expect(await quiet(1, 780, 840, '2026-10-27 13:30'), isFalse);
      expect(await quiet(127, 600, 600, '2026-10-26 10:00'), isFalse, reason: 'an empty window');
    });

    test('push: pause and quiet hours hold check-ins back, friends close together become one notification', () async {
      final (dora, doraUser) = await signUp('dora@example.org', 'Dora');
      final key = 'q' * 43;
      final device = {'token': 'tok-dora-2', 'platform': 'ios', 'fetchKey': key, 'timeZone': 'Asia/Tokyo'};
      expect((await call('PUT', '/me/push-token', body: device, token: dora)).$1, 204);
      Future<Object?> zone() async =>
          (await db.execute(Sql.named('SELECT time_zone FROM users WHERE id = @id:uuid'), parameters: {'id': doraUser.id})).single.single;
      expect(await zone(), 'Asia/Tokyo');
      await call('PUT', '/me/push-token', body: {...device, 'timeZone': 'Mars/Olympus'}, token: dora);
      expect(await zone(), 'Asia/Tokyo', reason: 'unknown zones are ignored');
      await call('PUT', '/me/push-token', body: {...device, 'timeZone': 'Europe/Berlin'}, token: dora);

      final (emil, emilUser) = await signUp('emil@example.org', 'Emil');
      final (carl, carlUser) = await signUp('carl@example.org', 'Carl');
      for (final (token, user) in [(emil, emilUser), (carl, carlUser)]) {
        await call('POST', '/friends/requests', body: {'userId': doraUser.id}, token: token);
        await call('POST', '/friends/requests', body: {'userId': user.id}, token: dora);
      }

      var n = 0;
      Future<int> checkIn(String token, {bool waitForPush = false}) async {
        n++;
        await db.execute('UPDATE users SET check_in_pushed_at = NULL');
        final before = pusher.sent.length;
        final visit = {'id': '33333333-3333-4333-8333-${'$n'.padLeft(12, '0')}', 'visitedAt': DateTime.now().toUtc().toIso8601String()};
        expect((await call('POST', '/places/place-kebap/visits', body: visit, token: token)).$1, 201);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        for (var attempt = 0; waitForPush && pusher.sent.length == before && attempt < 50; attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        return pusher.sent.length - before;
      }

      final paused = DateTime.now().toUtc().add(const Duration(hours: 1));
      final (_, me) = await call('PATCH', '/users/me', body: {'pushPausedUntil': paused.toIso8601String()}, token: dora);
      expect(AccountDto.fromJson(me as Map<String, dynamic>).pushPaused, isTrue);
      expect(await checkIn(emil), 0, reason: 'paused');
      final (_, resumed) = await call('PATCH', '/users/me', body: {'pushPausedUntil': DateTime.now().toUtc().toIso8601String()}, token: dora);
      expect(resumed['pushPausedUntil'], isNull);

      final berlin = await db.execute(
          "SELECT (extract(hour FROM now() AT TIME ZONE 'Europe/Berlin') * 60 + extract(minute FROM now() AT TIME ZONE 'Europe/Berlin'))::int");
      final minute = berlin.single.single as int;
      final window = {'quietHours': true, 'quietDays': 127, 'quietStart': minute, 'quietEnd': (minute + 60) % 1440};
      final (_, quiet) = await call('PATCH', '/users/me', body: window, token: dora);
      expect([quiet['quietStart'], quiet['quietEnd']], [window['quietStart'], window['quietEnd']]);
      expect(await checkIn(emil), 0, reason: 'quiet hours');
      await call('PATCH', '/users/me', body: {'quietHours': false}, token: dora);

      await db.execute(Sql.named('DELETE FROM push_events WHERE user_id = @id:uuid'), parameters: {'id': doraUser.id});
      expect(await checkIn(emil, waitForPush: true), 1);
      final first = pusher.sent.last.data['id']!;
      expect(await checkIn(carl, waitForPush: true), 1);
      expect(pusher.sent.last.data['id'], first, reason: 'replaces the notification');
      final details = PushEventDto.fromJson((await pushEvent(first, key)).$2 as Map<String, dynamic>);
      expect(details.title, 'Emil und Carl essen gerade 🥙');
      expect(details.body, startsWith('zuletzt Carl bei Kebap Haus'));
      expect([details.actorId, details.actorName], [emilUser.id, 'Emil'], reason: 'for "Weniger davon"');
      await call('PUT', '/me/mutes/${emilUser.id}', token: dora);
      expect(await checkIn(carl, waitForPush: true), 1);
      expect(pusher.sent.last.data['id'], isNot(first), reason: "Emil's name would come back");

      expect((await call('PATCH', '/users/me', body: {'quietDays': 128}, token: dora)).$1, 400);
      expect((await call('PATCH', '/users/me', body: {'quietStart': 1440}, token: dora)).$1, 400);
      expect((await call('DELETE', '/me/push-tokens/tok-dora-2', token: dora)).$1, 204);
    });

    test('reviews upsert and feed community data', () async {
      final review = {'sauceRating': 5, 'fleischRating': 4, 'text': 'Top Soße'};
      expect((await call('PUT', '/places/place-kebap/review', body: review, token: anna)).$1, 200);
      final (_, updated) = await call('PUT', '/places/place-kebap/review', body: {...review, 'fleischRating': 5}, token: anna);
      expect(updated['rating'], 5, reason: 'derived from sauce, meat and bread');
      expect(updated['text'], 'Top Soße');
      expect((await call('PUT', '/places/place-kebap/review', body: {'sauceRating': 6}, token: anna)).$1, 400);
      expect((await call('PUT', '/places/place-kebap/review', body: {'ratings': {'sauce': 4.3}}, token: anna)).$1, 400);
      final (_, halves) = await call('PUT', '/places/place-kebap/review', body: {'ratings': {'sauce': 4.5, 'fleisch': 4, 'falafel': 3.5}}, token: anna);
      expect(halves['score'], 4.5, reason: 'the average 4.25 in half steps');
      expect(halves['ratings'], {'sauce': 4.5, 'fleisch': 4.0, 'falafel': 3.5});
      expect([halves['rating'], halves['sauceRating'], halves['items']['falafel']], [5, 5, 4], reason: 'whole numbers for shipped clients');
      await call('PUT', '/places/place-kebap/review', body: {...review, 'fleischRating': 5}, token: anna);

      final (_, place) = await call('GET', '/places/place-kebap');
      expect(place['reviewCount'], 1);
      expect(place['avgRating'], 5.0);

      final (_, summary) = await call('GET', '/places/place-kebap/summary');
      expect(summary['items']['sauce'], {'average': 5.0, 'count': 1});

      final (_, top) = await call('GET', '/places/top?lat=48&lon=7.85');
      expect((top as List).single['placeId'], 'place-kebap');
      final (_, trending) = await call('GET', '/places/trending?lat=48&lon=7.85');
      expect((trending as List).single['placeId'], 'place-kebap');
      expect((await call('GET', '/places/trending')).$1, 400, reason: 'trends are local');
    });

    test('public profile: tier and reviews for everyone, check-ins for friends', () async {
      final (_, own) = await call('GET', '/users/${annaUser.id}/profile', token: anna);
      expect(own['user'], {'id': annaUser.id, 'displayName': 'Anna', 'reviewedPlaces': 1, 'avatar': annaUser.avatar.name, 'photoId': null});
      expect((own['reviews'] as List).single['userReviewedPlaces'], 1);
      expect(own['checkIns'], greaterThan(0));
      expect(own['since'], isNotNull);

      final (_, asFriend) = await call('GET', '/users/${annaUser.id}/profile', token: bob);
      expect(asFriend['visits'], isNotEmpty);
      final (carla, _) = await signUp('carla@example.org', 'Carla');
      final (_, asStranger) = await call('GET', '/users/${annaUser.id}/profile', token: carla);
      expect(asStranger['reviews'], hasLength(1));
      expect([asStranger['checkIns'], asStranger['visits']], [null, null]);
      expect((await call('GET', '/users/00000000-0000-4000-8000-000000000000/profile', token: carla)).$1, 404);

      final (_, friends) = await call('GET', '/friends', token: bob);
      expect((friends as List).single['user']['reviewedPlaces'], 1, reason: 'the tier shows next to names');
      final (_, found) = await call('GET', '/users/search?q=ann', token: carla);
      expect((found as List).single['reviewedPlaces'], 1);
      final (_, feed) = await call('GET', '/feed', token: bob);
      expect((feed['items'] as List).firstWhere((i) => i['type'] == 'review')['user']['reviewedPlaces'], 1);
    });

    test('feed pages through many entries without gaps', () async {
      // 30 visits sharing one timestamp — the old feed stopped after 20 and
      // skipped same-second entries.
      final at = DateTime.utc(2026, 1, 1, 12).toIso8601String();
      for (var i = 0; i < 30; i++) {
        final id = '22222222-2222-4222-8222-${i.toString().padLeft(12, '0')}';
        await call('POST', '/places/place-kebap/visits', body: {'id': id, 'visitedAt': at}, token: anna);
      }

      final seen = <String>{};
      String? cursor;
      var pages = 0;
      do {
        final (status, body) = await call('GET', '/feed?limit=20${cursor == null ? '' : '&cursor=$cursor'}', token: bob);
        expect(status, 200);
        final page = FeedPage.fromJson(body as Map<String, dynamic>);
        seen.addAll(page.items.map((i) => i.id));
        cursor = page.cursor;
        pages++;
        expect(page.hasMore, cursor != null);
      } while (cursor != null);

      // 1 fresh visit + 30 backdated visits + 1 review.
      expect(seen, hasLength(32));
      expect(pages, 2);

      final (_, annaFeed) = await call('GET', '/feed', token: anna);
      expect(annaFeed['items'], isEmpty, reason: 'own activity is not in the friends feed');
    });

    test('friends react to posts in the feed, the author sees it, the shop page does not', () async {
      final (_, feed) = await call('GET', '/feed', token: bob);
      final items = FeedPage.fromJson(feed as Map<String, dynamic>).items;
      final review = items.firstWhere((i) => i.type == FeedItemType.review);
      final visit = items.firstWhere((i) => i.type == FeedItemType.visit);

      expect((await call('PUT', '/reviews/${review.id}/reaction', body: {'emoji': '🤤'}, token: bob)).$1, 204);
      expect((await call('PUT', '/reviews/${review.id}/reaction', body: {'emoji': '🙋'}, token: bob)).$1, 204);
      expect((await call('PUT', '/visits/${visit.id}/reaction', body: {'emoji': '🥙'}, token: bob)).$1, 204);
      expect((await call('PUT', '/visits/${visit.id}/reaction', body: {'emoji': '👍'}, token: bob)).$1, 400);
      expect((await call('PUT', '/reviews/${review.id}/reaction', body: {'emoji': '🤤'}, token: anna)).$1, 404, reason: 'not on own posts');
      final (rita, _) = await signUp('rita@example.org', 'Rita');
      expect((await call('PUT', '/reviews/${review.id}/reaction', body: {'emoji': '🤤'}, token: rita)).$1, 404, reason: 'friends only');

      final (_, after) = await call('GET', '/feed', token: bob);
      final reacted = FeedPage.fromJson(after as Map<String, dynamic>).items.firstWhere((i) => i.id == review.id);
      expect([reacted.reactions, reacted.myReaction], [{'🙋': 1}, '🙋'], reason: 'one per person, the last one counts');
      expect(reacted.reactors, isEmpty, reason: 'oneself is not named');

      final (_, myReviews) = await call('GET', '/me/reviews', token: anna);
      expect((myReviews as List).single['reactions'], {'🙋': 1});
      expect(myReviews.single['reactors'], [
        {'emoji': '🙋', 'user': {'id': bobUser.id, 'displayName': 'Bob', 'reviewedPlaces': 0, 'avatar': bobUser.avatar.name, 'photoId': null}},
      ], reason: 'the author sees which friends reacted');
      final (_, myVisits) = await call('GET', '/me/visits', token: anna);
      expect((myVisits as List).firstWhere((v) => v['id'] == visit.id)['reactions'], {'🥙': 1});
      final (_, shop) = await call('GET', '/places/place-kebap/reviews', token: bob);
      expect((shop as List).single.keys, isNot(anyOf(contains('reactions'), contains('reactors'))));

      expect((await call('DELETE', '/reviews/${review.id}/reaction', token: bob)).$1, 204);
      final (_, cleared) = await call('GET', '/feed', token: bob);
      expect(FeedPage.fromJson(cleared as Map<String, dynamic>).items.firstWhere((i) => i.id == review.id).reactions, isEmpty);
    });

    test('the bell: what friends did, reactions and requests, seen on every device', () async {
      final (_, forBob) = await call('GET', '/me/inbox', token: bob);
      final bobs = InboxDto.fromJson(forBob as Map<String, dynamic>);
      expect(bobs.items.map((i) => i.title), containsAll(['Anna hat bei Kebap Haus eingecheckt', 'Anna hat Kebap Haus bewertet']));
      expect(bobs.items.first.placeId, 'place-kebap');
      expect(bobs.unread, bobs.items.length, reason: 'never opened');

      final (sven, svenUser) = await signUp('sven@example.org', 'Sven');
      await call('POST', '/friends/requests', body: {'userId': annaUser.id}, token: sven);
      final (_, forAnna) = await call('GET', '/me/inbox', token: anna);
      final annas = InboxDto.fromJson(forAnna as Map<String, dynamic>);
      expect(annas.items.map((i) => i.title), containsAll(['Sven möchte mit dir befreundet sein', 'Bob reagiert 🥙 auf deinen Check-in bei Kebap Haus']));
      expect(annas.items.where((i) => i.title.startsWith('Anna ')), isEmpty, reason: 'not her own posts');
      expect(annas.items.firstWhere((i) => i.type == 'reaction').userId, bobUser.id);

      expect((await call('PUT', '/me/blocks/${annaUser.id}', token: sven)).$1, 204);
      final (_, blocked) = await call('GET', '/me/inbox', token: anna);
      expect(InboxDto.fromJson(blocked as Map<String, dynamic>).items.where((i) => i.userId == svenUser.id), isEmpty);

      expect((await call('POST', '/me/inbox/seen?until=nope', token: bob)).$1, 400);
      final loaded = bobs.loadedAt!;
      expect((await call('POST', '/me/inbox/seen?until=${Uri.encodeQueryComponent(loaded.toIso8601String())}', token: bob)).$1, 204);
      final (_, seen) = await call('GET', '/me/inbox', token: bob);
      final after = InboxDto.fromJson(seen as Map<String, dynamic>);
      expect(after.seenAt, loaded, reason: 'what came in after loading stays new');
      expect(after.unread, 0);
      final future = DateTime.now().toUtc().add(const Duration(days: 1)).toIso8601String();
      await call('POST', '/me/inbox/seen?until=${Uri.encodeQueryComponent(future)}', token: bob);
      final (_, capped) = await call('GET', '/me/inbox', token: bob);
      expect(InboxDto.fromJson(capped as Map<String, dynamic>).seenAt!.isBefore(DateTime.now().add(const Duration(minutes: 1))), isTrue,
          reason: 'not later than now');
      expect((await call('GET', '/me/inbox')).$1, 401);
    });

    test('reviews rate more than the Döner and tell about the place', () async {
      final (status, body) = await call('PUT', '/places/place-kebap/review', token: bob, body: {
        'brotRating': 3,
        'items': {'falafel': 4, 'hummus': 5, 'ayran': 3},
        'ingredients': ['tomate', 'granatapfel'],
        'meat': 'kalb',
      });
      expect(status, 200);
      final review = ReviewDto.fromJson(body as Map<String, dynamic>);
      expect(review.rating, isNull, reason: 'bread alone is no Döner rating');
      expect(review.ratings, {RatingItem.brot: 3, RatingItem.falafel: 4, RatingItem.hummus: 5, RatingItem.ayran: 3});
      expect(review.veganOptions, isTrue, reason: 'Bob rated hummus');
      expect(review.ayranHomemade, isTrue, reason: 'only homemade ayran gets rated');
      expect(review.meats, [Meat.kalb], reason: 'older apps send one meat');

      final place = PlaceDto.fromJson((await call('GET', '/places/place-kebap')).$2 as Map<String, dynamic>);
      expect(place.score(Diet.all), (average: 5.0, count: 1), reason: "only Anna's review rates the Döner");
      expect(place.score(Diet.vegan), (average: 4.0, count: 1));
      expect(place.score(Diet.vegetarian), (average: 3.5, count: 1), reason: 'falafel and bread');
      expect(place.veganOptions, isTrue);

      final summary = PlaceSummaryDto.fromJson((await call('GET', '/places/place-kebap/summary')).$2 as Map<String, dynamic>);
      expect(summary.items[RatingItem.hummus]!.average, 5);
      expect(summary.ayranHomemade, isTrue);
      expect(summary.ingredients, [Ingredient.tomate, Ingredient.granatapfel]);
      expect(summary.specials, [Ingredient.granatapfel]);
      expect(summary.meats, [Meat.kalb]);
      expect(summary.experts, 1);

      final (_, reviews) = await call('GET', '/places/place-kebap/reviews');
      final bobs = (reviews as List).map((r) => ReviewDto.fromJson(r as Map<String, dynamic>)).firstWhere((r) => r.userName == 'Bob');
      expect(bobs.ingredients, [Ingredient.tomate, Ingredient.granatapfel]);

      final (_, feed) = await call('GET', '/feed', token: anna);
      final item = FeedPage.fromJson(feed as Map<String, dynamic>).items.firstWhere((i) => i.type == FeedItemType.review);
      expect(item.ratings[RatingItem.hummus], 5, reason: 'friends see what Bob rated');

      Future<int> put(Map<String, dynamic> body) async => (await call('PUT', '/places/place-kebap/review', body: body, token: bob)).$1;
      expect(await put({'items': {'ayran': 3}, 'ayranHomemade': false}), 400);
      expect(await put({'items': {'hummus': 4}, 'veganOptions': false}), 400);
      expect(await put({'items': {'zwiebel': 3}}), 400);
      expect(await put({'ingredients': ['ketchup']}), 400);
      expect(await put({}), 400, reason: 'nothing to save');
      expect(await put({'meats': []}), 400, reason: 'no meat named is nothing');
      expect(await put({'veganOptions': false}), 200, reason: 'telling there is nothing vegan is enough');

      final (_, several) = await call('PUT', '/places/place-kebap/review', token: bob, body: {'meats': ['haehnchen', 'kalb', 'kalb']});
      expect(ReviewDto.fromJson(several as Map<String, dynamic>).meats, [Meat.kalb, Meat.haehnchen], reason: 'in menu order, once each');
      expect(several['meat'], 'kalb', reason: 'older apps show the first');
    });

    test('reviews carry a photo and tell who was there', () async {
      // SOI, an EXIF segment (stands in for location and camera), a scan, EOI.
      final exif = [0xff, 0xe1, 0x00, 0x0c, ...'Exif\x00\x00'.codeUnits, 1, 2, 3, 4];
      final image = [0xff, 0xda, 0x00, 0x02, 9, 8, 7, 0xff, 0xd9];
      final jpeg = [0xff, 0xd8, ...exif, ...image];
      final photo = base64.encode(jpeg);
      Future<(int, dynamic)> put(Map<String, dynamic> body) => call('PUT', '/places/place-kebap/review', body: body, token: bob);
      Future<ReviewDto> saved(Map<String, dynamic> body) async {
        final (status, json) = await put(body);
        expect(status, 200, reason: '$json');
        return ReviewDto.fromJson(json as Map<String, dynamic>);
      }

      final first = await saved({'sauceRating': 4, 'photoBase64': photo});
      expect(first.photoId, isNotNull);
      expect(first.onSite, isFalse, reason: 'Bob never checked in here');
      final response = await handler(Request('GET', Uri.parse('http://localhost/api/v1/photos/${first.photoId}')));
      expect(response.statusCode, 200);
      expect(response.headers['content-type'], 'image/jpeg');
      expect(response.headers['cache-control'], contains('immutable'));
      expect(await response.read().expand((chunk) => chunk).toList(), [0xff, 0xd8, ...image], reason: 'without metadata');

      expect((await saved({'sauceRating': 5})).photoId, first.photoId, reason: 'an edit without a photo keeps it');
      final replaced = await saved({'sauceRating': 5, 'photoBase64': photo});
      expect(replaced.photoId, allOf(isNotNull, isNot(first.photoId)), reason: 'a new photo gets a new URL');
      expect((await call('GET', '/photos/${first.photoId}')).$1, 404);
      expect((await saved({'sauceRating': 5, 'removePhoto': true})).photoId, isNull);
      expect((await call('GET', '/photos/${replaced.photoId}')).$1, 404);

      expect((await put({'photoBase64': base64.encode([1, 2, 3])})).$1, 400, reason: 'not an image');
      expect((await put({'photoBase64': 'kein Base64!'})).$1, 400);
      expect((await put({'photoBase64': base64.encode([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3])})).$1, 400, reason: 'a broken JPEG');
      expect((await put({'photoBase64': base64.encode([...jpeg, ...List.filled(Validation.reviewPhotoMaxBytes, 0)])})).$1, 413);

      await call('POST', '/places/place-kebap/visits',
          body: {'id': '33333333-2222-4333-8444-555555555555', 'visitedAt': DateTime.now().toUtc().toIso8601String()}, token: bob);
      final withCheckIn = await saved({'photoBase64': photo});
      expect(withCheckIn.photoId, isNotNull, reason: 'a photo alone is a review');
      expect(withCheckIn.onSite, isTrue);

      final (_, reviews) = await call('GET', '/places/place-kebap/reviews');
      final bobs = (reviews as List).map((r) => ReviewDto.fromJson(r as Map<String, dynamic>)).firstWhere((r) => r.userName == 'Bob');
      expect((bobs.photoId, bobs.onSite), (withCheckIn.photoId, true));
      final (_, feed) = await call('GET', '/feed', token: anna);
      final item = FeedPage.fromJson(feed as Map<String, dynamic>).items.firstWhere((i) => i.type == FeedItemType.review);
      expect((item.photoId, item.onSite), (withCheckIn.photoId, true));
      expect((withCheckIn.regular, item.regular), (false, false));

      // Photos stored before stripping lose their metadata once.
      await db.execute(Sql.named('UPDATE review_photos SET data = @data:bytea WHERE id = @id:uuid'),
          parameters: {'id': withCheckIn.photoId, 'data': jpeg});
      await db.execute("INSERT INTO schedules (name, next_run_at) VALUES ('photo_metadata', now()) ON CONFLICT (name) DO NOTHING");
      await stripStoredPhotos(db);
      final stored = await db.execute(Sql.named('SELECT data FROM review_photos WHERE id = @id:uuid'), parameters: {'id': withCheckIn.photoId});
      expect(stored.single.single, [0xff, 0xd8, ...image]);
      expect(await db.execute("SELECT 1 FROM schedules WHERE name = 'photo_metadata'"), isEmpty, reason: 'it runs once');

      // Days count by when the server got the check-in: a backdated one or a second on the same day
      // doesn't make a regular, check-ins received on three days do.
      Future<bool> bobIsRegular() async {
        final (_, reviews) = await call('GET', '/places/place-kebap/reviews');
        return (reviews as List).map((r) => ReviewDto.fromJson(r as Map<String, dynamic>)).firstWhere((r) => r.userName == 'Bob').regular;
      }

      for (final (id, daysAgo) in [('33333333-2222-4333-8444-555555555556', 0), ('33333333-2222-4333-8444-555555555557', 5)]) {
        await call('POST', '/places/place-kebap/visits',
            body: {'id': id, 'visitedAt': DateTime.now().toUtc().subtract(Duration(days: daysAgo)).toIso8601String()}, token: bob);
      }
      expect(await bobIsRegular(), isFalse);
      // Days back on the Berlin calendar the server counts by, also on the night the clocks change
      String daysAgo(int days) => "(now() AT TIME ZONE 'Europe/Berlin' - interval '$days days') AT TIME ZONE 'Europe/Berlin'";
      await db.execute("UPDATE visits SET created_at = ${daysAgo(1)} WHERE id = '33333333-2222-4333-8444-555555555556'");
      expect(await bobIsRegular(), isFalse, reason: 'two days');
      await db.execute("UPDATE visits SET created_at = ${daysAgo(2)} WHERE id = '33333333-2222-4333-8444-555555555557'");
      expect(await bobIsRegular(), isTrue, reason: 'check-ins on $regularVisits days make a regular');
      final (_, feedAgain) = await call('GET', '/feed', token: anna);
      expect(FeedPage.fromJson(feedAgain as Map<String, dynamic>).items.firstWhere((i) => i.type == FeedItemType.review).regular, isTrue);
    });

    test('feedback and shop reports', () async {
      final png = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3];
      final feedback = {
        'message': 'Karte ruckelt\nbeim Zoomen',
        'screenshotBase64': base64.encode(png),
        'appVersion': '1.0.0',
        'buildNumber': '42',
        'platform': 'iOS',
      };
      expect((await call('POST', '/feedback', body: feedback, token: bob)).$1, 204);
      final mail = mailer.sent.last;
      expect(mail.to, 'robin@doener.test');
      expect(mail.requestedLogin, isFalse);
      expect(mail.subject, 'Feedback von Bob: Karte ruckelt');
      expect(mail.replyTo, 'bob@example.org');
      expect(mail.text, allOf(contains('Karte ruckelt\nbeim Zoomen'), contains('Bob <bob@example.org>'), contains('1.0.0 (42), iOS')));
      expect(mail.attachment?.fileName, 'screenshot.png');
      expect(mail.attachment?.contentType, 'image/png');
      expect(mail.attachment?.bytes, png);

      expect((await call('POST', '/feedback', body: {'message': 'Ohne Bild'}, token: bob)).$1, 204);
      expect(mailer.sent.last.attachment, isNull);
      expect((await call('POST', '/feedback', body: {'message': 'x'}, token: bob)).$1, 400);
      final stored = await db.execute('SELECT count(*)::int, count(screenshot)::int FROM feedback');
      expect(stored.first, [2, 1]);
      expect((await call('POST', '/shop-reports', body: {'name': 'Erbil', 'latitude': 48.0}, token: bob)).$1, 204);
      final rows = await db.execute('SELECT count(*)::int FROM shop_reports');
      expect(rows.first.first, 1);
    });

    test('profile pictures: a random icon first, then an own icon or photo, shown wherever the account appears', () async {
      final avatars = await db.execute('SELECT avatar FROM users');
      expect([for (final [a] in avatars) a], everyElement(isIn(Avatar.values.map((a) => a.name))));
      Future<(int, dynamic)> patch(Map<String, dynamic> body) => call('PATCH', '/users/me', body: body, token: anna);
      Future<UserDto> saved(Map<String, dynamic> body) async {
        final (status, json) = await patch(body);
        expect(status, 200, reason: '$json');
        return UserDto.fromJson(json as Map<String, dynamic>);
      }

      expect((await saved({'avatar': 'zwiebel'})).avatar, Avatar.zwiebel);
      expect((await patch({'avatar': 'baklava'})).$1, 400);

      final exif = [0xff, 0xe1, 0x00, 0x0c, ...'Exif\x00\x00'.codeUnits, 1, 2, 3, 4];
      final image = [0xff, 0xda, 0x00, 0x02, 9, 8, 7, 0xff, 0xd9];
      final jpeg = [0xff, 0xd8, ...exif, ...image];
      final first = await saved({'photoBase64': base64.encode(jpeg)});
      expect(first.avatar, Avatar.zwiebel);
      expect(first.photoId, isNotNull);
      final response = await handler(Request('GET', Uri.parse('http://localhost/api/v1/photos/${first.photoId}')));
      expect(response.headers['content-type'], 'image/jpeg');
      expect(await response.read().expand((chunk) => chunk).toList(), [0xff, 0xd8, ...image], reason: 'without metadata');
      expect((await saved({'displayName': 'Anna'})).photoId, first.photoId, reason: 'other changes keep it');

      expect((await patch({'photoBase64': base64.encode([1, 2, 3])})).$1, 400);
      expect((await patch({'photoBase64': base64.encode([...jpeg, ...List.filled(Validation.profilePhotoMaxBytes, 0)])})).$1, 413);
      final photo = (await saved({'photoBase64': base64.encode(jpeg)})).photoId!;
      expect(photo, isNot(first.photoId), reason: 'a new photo gets a new URL');
      expect((await call('GET', '/photos/${first.photoId}')).$1, 404);

      // Everyone gets the picture with the name.
      void shows(dynamic user, String where) => expect((user['avatar'], user['photoId']), ('zwiebel', photo), reason: where);
      shows((await call('GET', '/auth/me', token: anna)).$2, 'account');
      shows((await call('GET', '/users/${annaUser.id}/profile', token: bob)).$2['user'], 'profile');
      shows(((await call('GET', '/users/search?q=an', token: bob)).$2 as List).single, 'search');
      shows(((await call('GET', '/friends', token: bob)).$2 as List).singleWhere((f) => f['user']['id'] == annaUser.id)['user'], 'friends');
      final (_, feed) = await call('GET', '/feed', token: bob);
      shows((feed['items'] as List).firstWhere((i) => i['user']['id'] == annaUser.id)['user'], 'feed');
      final (_, reviews) = await call('GET', '/places/place-kebap/reviews');
      final review = (reviews as List).singleWhere((r) => r['userId'] == annaUser.id);
      expect((review['userAvatar'], review['userPhotoId']), ('zwiebel', photo));
      final (_, invite) = await call('GET', '/me/invite', token: anna);
      shows((await call('GET', '/invites/${invite['code']}')).$2, 'invite');

      // Reports go to Robin, who takes the photo down: the icon shows again.
      final sent = mailer.sent.length;
      expect((await call('POST', '/photos/$photo/report', body: {'reason': 'offensive'}, token: anna)).$1, 400, reason: 'own photo');
      expect((await call('POST', '/photos/${first.photoId}/report', body: {'reason': 'offensive'}, token: bob)).$1, 404);
      expect((await call('POST', '/photos/$photo/report', body: {'reason': 'offensive'}, token: bob)).$1, 204);
      expect((await call('POST', '/photos/$photo/report', body: {'reason': 'offensive'}, token: bob)).$1, 204);
      expect(mailer.sent.length, sent + 1, reason: 'one mail per reporter and photo');
      expect(mailer.sent.last.subject, 'Gemeldet: Profilbild von Anna');
      expect(mailer.sent.last.text, contains('/api/v1/photos/$photo'));
      expect((await call('DELETE', '/photos/$photo', token: bob)).$1, 403, reason: 'admins only');
      final (robin, _) = await signUp('robin@doener.test', 'Robin');
      expect((await call('DELETE', '/photos/$photo', token: robin)).$1, 204);
      expect((await call('GET', '/photos/$photo')).$1, 404);
      final (_, me) = await call('GET', '/auth/me', token: anna);
      expect((me['avatar'], me['photoId']), ('zwiebel', null));

      await saved({'photoBase64': base64.encode(jpeg)});
      final picked = await saved({'avatar': 'chili'});
      expect((picked.avatar, picked.photoId), (Avatar.chili, null), reason: 'an icon replaces the photo');
    });

    test('the random icon covers exactly the pictures of the app', () {
      final sql = migrations.expand((steps) => steps).singleWhere((sql) => sql.contains('ADD COLUMN avatar'));
      expect([for (final m in RegExp("'([a-z]+)'").allMatches(sql)) m.group(1)], Avatar.values.map((a) => a.name));
      expect(sql, contains('random() * ${Avatar.values.length})'));
    });

    test('reporting reviews and blocking users', () async {
      final (_, before) = await call('GET', '/places/place-kebap/reviews', token: bob);
      final review = (before as List).singleWhere((r) => r['userName'] == 'Anna')['id'] as String;

      final sent = mailer.sent.length;
      final report = {'reason': 'spam', 'note': 'Werbung für einen anderen Laden'};
      expect((await call('POST', '/reviews/$review/report', body: report, token: anna)).$1, 400, reason: 'own review');
      expect((await call('POST', '/reviews/$review/report', body: {'reason': 'boring'}, token: bob)).$1, 400);
      expect((await call('POST', '/reviews/$review/report', body: report, token: bob)).$1, 204);
      expect((await call('POST', '/reviews/$review/report', body: report, token: bob)).$1, 204);
      expect(mailer.sent.length, sent + 1, reason: 'one mail per reporter and review');
      final mail = mailer.sent.last;
      expect(mail.to, 'robin@doener.test');
      expect(mail.requestedLogin, isFalse);
      expect(mail.subject, 'Gemeldet: Bewertung von Anna bei Kebap Haus');
      expect(mail.replyTo, 'bob@example.org');
      expect(mail.text, allOf(contains('Grund: Spam oder Werbung'), contains('Werbung für einen anderen Laden'), contains(review)));

      expect((await call('PUT', '/me/blocks/${annaUser.id}', token: bob)).$1, 204);
      expect((await call('PUT', '/me/blocks/${annaUser.id}', token: bob)).$1, 204, reason: 'idempotent');
      final (_, blocks) = await call('GET', '/me/blocks', token: bob);
      expect((blocks as List).map((u) => u['displayName']), ['Anna']);
      expect((await call('GET', '/friends', token: bob)).$2, isEmpty, reason: 'blocking ends the friendship');
      final (_, hidden) = await call('GET', '/places/place-kebap/reviews', token: bob);
      expect((hidden as List).map((r) => r['userName']), isNot(contains('Anna')));
      final (_, public) = await call('GET', '/places/place-kebap/reviews');
      expect((public as List).map((r) => r['userName']), contains('Anna'));
      expect((await call('GET', '/places/place-kebap')).$2['reviewCount'], 1, reason: 'the rating still counts');
      final (_, feed) = await call('GET', '/feed?lat=48&lon=7.85', token: bob);
      expect((feed['items'] as List).map((i) => i['user']['displayName']), isNot(contains('Anna')));
      expect((await call('GET', '/users/search?q=an', token: bob)).$2, isEmpty);
      expect((await call('GET', '/users/search?q=bo', token: anna)).$2, isEmpty, reason: 'both ways');
      expect((await call('POST', '/friends/requests', body: {'userId': bobUser.id}, token: anna)).$1, 404);
      final (_, invite) = await call('GET', '/me/invite', token: bob);
      expect((await call('POST', '/invites/${invite['code']}/accept', token: anna)).$1, 404);

      expect((await call('DELETE', '/me/blocks/${annaUser.id}', token: bob)).$1, 204);
      expect(((await call('GET', '/users/search?q=an', token: bob)).$2 as List).single['displayName'], 'Anna');

      expect((await call('DELETE', '/reviews/$review', token: bob)).$1, 403, reason: 'admins only');
      final (robin, _) = await signUp('robin@doener.test', 'Robin');
      expect((await call('DELETE', '/reviews/$review', token: robin)).$1, 204);
      expect((await call('GET', '/places/place-kebap')).$2['reviewCount'], 0);
      final reports = await db.execute('SELECT count(*)::int FROM review_reports');
      expect(reports.first.first, 0, reason: 'reports go with the review');
    });

    test('deleting the account removes the user data', () async {
      expect((await call('DELETE', '/users/me', token: anna)).$1, 204);
      expect((await call('GET', '/auth/me', token: anna)).$1, 401);
      final (_, place) = await call('GET', '/places/place-kebap');
      expect(place['reviewCount'], 0);
      final (_, friends) = await call('GET', '/friends', token: bob);
      expect(friends, isEmpty);
    });
  });

  group('community around a city', () {
    // A city of its own, far away from the places of the other tests.
    late String ute;
    late String vic;
    late String wim;
    late UserDto vicUser;

    Future<void> place(String id, String name, double lat, String city) => db.execute(
          Sql.named('INSERT INTO places (google_place_id, name, latitude, longitude, city) '
              'VALUES (@id, @name, @lat, 8.0, @city)'),
          parameters: {'id': id, 'name': name, 'lat': lat, 'city': city},
        );

    Future<void> review(String token, String placeId, Map<String, dynamic> ratings) async {
      final (status, _) = await call('PUT', '/places/$placeId/review', body: ratings, token: token);
      expect(status, 200);
    }

    List<String> ids(dynamic places) => [for (final p in places as List) p['placeId'] as String];

    setUpAll(() async {
      late UserDto uteUser;
      (ute, uteUser) = await signUp('ute@example.org', 'Ute');
      (vic, vicUser) = await signUp('vic@example.org', 'Vic');
      (wim, _) = await signUp('wim@example.org', 'Wim');
      // Ute and Vic are friends, Wim is a stranger to both.
      await call('POST', '/friends/requests', body: {'userId': vicUser.id}, token: ute);
      await call('POST', '/friends/requests', body: {'userId': uteUser.id}, token: vic);

      await place('t-steady', 'Steady Kebap', 50.0, 'Testheim');
      await place('t-solo', 'Solo Döner', 50.01, 'Testheim');
      await place('t-meh', 'Meh Imbiss', 50.02, 'Testheim');
      await place('t-new', 'Neuer Laden', 50.001, 'Testheim');
      await place('t-far', 'Fern Grill', 50.5, 'Fernstadt'); // 55 km away

      // Döner scores 5 (4.5 rounded), 4 and 5 for Steady; sauces 4 and 3.
      await review(ute, 't-steady', {'sauceRating': 4, 'fleischRating': 5});
      await review(vic, 't-steady', {'sauceRating': 3, 'fleischRating': 5});
      await review(wim, 't-steady', {'fleischRating': 5});
      await review(wim, 't-solo', {'sauceRating': 5, 'fleischRating': 5});
      await review(ute, 't-meh', {'fleischRating': 2});
      await review(wim, 't-meh', {'fleischRating': 2});
      await review(wim, 't-far', {'fleischRating': 5});
    });

    test('ranking is per city and weighted', () async {
      final (status, body) = await call('GET', '/ranking?lat=50&lon=8', token: ute);
      expect(status, 200);
      final ranking = RankingDto.fromJson(body as Map<String, dynamic>);
      expect(ranking.city, 'Testheim');
      // A single 5 doesn't beat 5, 5 and 4; unrated and other cities' places are left out.
      expect(ranking.entries.map((e) => e.place.placeId), ['t-steady', 't-solo', 't-meh']);
      expect(ranking.entries.first.average, closeTo(4.5, 1e-9), reason: '4.5, 4 and 5');
      expect(ranking.entries.first.count, 3);
      expect(ranking.by, RankBy.overall);
      expect(ranking.entries.first.friends.map((f) => (f.user.displayName, f.rating)), [('Vic', 4)]);
      expect(ranking.entries[1].friends, isEmpty, reason: 'Wim is no friend');

      final (_, sauce) = await call('GET', '/ranking?lat=50&lon=8&by=sauce', token: ute);
      final bySauce = RankingDto.fromJson(sauce as Map<String, dynamic>);
      expect(bySauce.entries.map((e) => e.place.placeId), ['t-solo', 't-steady']);
      expect(bySauce.entries[1].friends.single.rating, 3);

      final (_, chosen) = await call('GET', '/ranking?lat=10&lon=10&city=Testheim', token: ute);
      expect(RankingDto.fromJson(chosen as Map<String, dynamic>).entries.length, 3, reason: 'a chosen city wins over the position');

      final (_, cities) = await call('GET', '/cities', token: ute);
      expect([for (final c in cities as List) c['name']], containsAllInOrder(['Testheim', 'Fernstadt']), reason: 'most rated places first');
      final testheim = CityDto.fromJson(cities.first as Map<String, dynamic>);
      expect((testheim.name, testheim.ratedPlaces), ('Testheim', 3));
      expect(testheim.latitude, closeTo(50, 0.2));
      expect((await call('GET', '/cities')).$1, 401);

      final (_, nowhere) = await call('GET', '/ranking?lat=10&lon=10', token: ute);
      expect(nowhere['city'], isNull);
      expect(nowhere['entries'], isEmpty);
      expect((await call('GET', '/ranking?lat=50&lon=8&by=zwiebel', token: ute)).$1, 400);
      expect((await call('GET', '/ranking?lat=50&lon=8')).$1, 401);
    });

    test('top places are weighted and filled up with unrated ones nearby', () async {
      final (_, top) = await call('GET', '/places/top?lat=50&lon=8&limit=3');
      expect(ids(top), ['t-steady', 't-solo', 't-meh']);
      final (_, more) = await call('GET', '/places/top?lat=50&lon=8&limit=5');
      expect(ids(more), ['t-steady', 't-solo', 't-meh', 't-new'], reason: 'Fern Grill is beyond 10 km');
      expect(more.last['reviewCount'], 0);
    });

    test('trends are local', () async {
      final (_, trending) = await call('GET', '/places/trending?lat=50&lon=8');
      expect(ids(trending), ['t-steady', 't-meh', 't-solo']);
    });

    test('feed: friends everywhere, everyone else\'s reviews around', () async {
      await call('POST', '/places/t-far/visits',
          body: {'id': '44444444-4444-4444-8444-444444444444', 'visitedAt': DateTime.now().toUtc().toIso8601String()},
          token: vic);

      final (_, around) = await call('GET', '/feed?lat=50&lon=8', token: ute);
      final items = FeedPage.fromJson(around as Map<String, dynamic>).items;
      expect(
        items.map((i) => (i.type, i.user.displayName, i.place.placeId, i.fromFriend)).toSet(),
        {
          (FeedItemType.visit, 'Vic', 't-far', true),
          (FeedItemType.review, 'Vic', 't-steady', true),
          (FeedItemType.review, 'Wim', 't-steady', false),
          (FeedItemType.review, 'Wim', 't-solo', false),
          (FeedItemType.review, 'Wim', 't-meh', false),
        },
        reason: 'own reviews and strangers far away are left out',
      );

      final (_, friendsOnly) = await call('GET', '/feed', token: ute);
      expect((friendsOnly['items'] as List).map((i) => i['user']['displayName']).toSet(), {'Vic'});
    });

    test('salad counts for the Döner, the price is the median', () async {
      await place('t-salad', 'Salat Kebap', 52.0, 'Salatdorf');
      await review(ute, 't-salad', {'sauceRating': 5, 'fleischRating': 4, 'brotRating': 3, 'newRatings': {'salat': 2}, 'price': 650});
      await review(vic, 't-salad', {'newRatings': {'salat': 5}, 'price': 800});
      await review(wim, 't-salad', {'price': 700});

      final (_, reviews) = await call('GET', '/places/t-salad/reviews');
      final utes = (reviews as List).firstWhere((r) => r['userName'] == 'Ute') as Map<String, dynamic>;
      expect(utes['score'], 3.5, reason: '(5 + 4 + 2 + 3) / 4');
      expect((utes['ratings'] as Map).containsKey('salat'), isFalse, reason: 'shipped apps fail on unknown items');
      expect(ReviewDto.fromJson(utes).ratings[RatingItem.salat], 2);
      expect(ReviewDto.fromJson(utes).price, 650);

      final (_, body) = await call('GET', '/places/t-salad/summary');
      expect((body['items'] as Map).containsKey('salat'), isFalse);
      final summary = PlaceSummaryDto.fromJson(body as Map<String, dynamic>);
      expect(summary.items[RatingItem.salat]!.average, 3.5);
      expect(summary.price, 700, reason: 'median of 6,50, 7 and 8 €');

      final (_, ranking) = await call('GET', '/ranking?lat=52&lon=8&by=salat', token: ute);
      expect([for (final e in ranking['entries'] as List) (e['place']['placeId'], e['average'])], [('t-salad', 3.5)]);
      expect((await call('PUT', '/places/t-salad/review', body: {'price': 50}, token: ute)).$1, 400);

      final (_, cheap) = await call('GET', '/ranking?lat=52&lon=8&maxPrice=700', token: ute);
      expect([for (final e in cheap['entries'] as List) (e['place']['placeId'], e['price'])], [('t-salad', 700)]);
      final (_, cheaper) = await call('GET', '/ranking?lat=52&lon=8&maxPrice=600', token: ute);
      expect(cheaper['entries'], isEmpty);
      expect((await call('GET', '/ranking?lat=52&lon=8&maxPrice=billig', token: ute)).$1, 400);
    });

    test('size, value for money, halal and skewer rank on their own, the city has a usual price', () async {
      final (paula, _) = await signUp('paula@example.org', 'Paula');
      final (quin, _) = await signUp('quin@example.org', 'Quin');
      await place('t-big', 'Groß Kebap', 53.0, 'Preisstadt');
      await place('t-cheap', 'Billig Kebap', 53.0, 'Preisstadt');
      await place('t-none', 'Ohne Preis Kebap', 53.0, 'Preisstadt');
      await review(ute, 't-big', {'sauceRating': 5, 'fleischRating': 5, 'newerRatings': {'groesse': 5}, 'price': 900, 'halal': true, 'skewer': 'homemade'});
      await review(vic, 't-big', {'sauceRating': 5, 'newerRatings': {'groesse': 4}, 'price': 1000, 'halal': true, 'skewer': 'homemade'});
      await review(wim, 't-big', {'sauceRating': 4, 'halal': false});
      await review(ute, 't-cheap', {'sauceRating': 4, 'fleischRating': 4, 'newerRatings': {'groesse': 2}, 'price': 500, 'skewer': 'industrial'});
      await review(vic, 't-cheap', {'sauceRating': 4, 'price': 500, 'halal': false});
      await review(paula, 't-none', {'sauceRating': 5, 'fleischRating': 5});

      final (_, mine) = await call('GET', '/me/reviews', token: ute);
      final big = (mine as List).map((r) => ReviewDto.fromJson(r as Map<String, dynamic>)).firstWhere((r) => r.placeId == 't-big');
      expect((big.ratings[RatingItem.groesse], big.halal, big.rating), (5, true, 5), reason: 'the size counts for no score');
      expect((mine.firstWhere((r) => r['placeId'] == 't-big')['ratings'] as Map).containsKey('groesse'), isFalse,
          reason: 'apps up to 1.0.9 fail on unknown items');

      final (_, body) = await call('GET', '/places/t-big/summary');
      final summary = PlaceSummaryDto.fromJson(body as Map<String, dynamic>);
      expect((summary.items[RatingItem.groesse]!.average, summary.halal, summary.skewer), (4.5, true, Skewer.homemade));

      Future<RankingDto> ranking(String query) async {
        final (status, body) = await call('GET', '/ranking?lat=53&lon=8&city=Preisstadt&$query', token: ute);
        expect(status, 200, reason: '$body');
        return RankingDto.fromJson(body as Map<String, dynamic>);
      }

      List<String> ids(RankingDto r) => [for (final e in r.entries) e.place.placeId];
      expect(ids(await ranking('by=overall')), ['t-none', 't-big', 't-cheap']);
      expect(ids(await ranking('by=groesse')), ['t-big', 't-cheap']);
      final value = await ranking('by=value');
      expect(ids(value), ['t-cheap', 't-big'], reason: 'per euro, without the place nobody paid at');
      expect(value.by, const RankBy.value(Diet.all));
      expect(ids(await ranking('halal=true')), ['t-big']);
      expect(ids(await ranking('skewer=homemade')), ['t-big']);
      expect(ids(await ranking('skewer=industrial')), ['t-cheap']);
      expect((await call('GET', '/ranking?lat=53&lon=8&halal=ja', token: ute)).$1, 400);
      expect((await call('GET', '/ranking?lat=53&lon=8&skewer=dreh', token: ute)).$1, 400);

      final few = await ranking('by=overall');
      expect((few.cityPrice, few.cityPriceReports), (null, 4), reason: 'not shown below $cityPriceMinReports prices');
      await review(quin, 't-cheap', {'price': 600});
      final enough = await ranking('by=overall');
      expect((enough.cityPrice, enough.cityPriceReports), (600, 5), reason: 'median of 5, 5, 6, 9 and 10 €');
    });

    test('regression: ranking and place summary agree on half-cent medians', () async {
      await place('half-cent', 'Half Cent Döner', 52.0, 'Rundstadt');
      for (var i = 0; i < 6; i++) {
        final (token, _) = await signUp('round$i@example.org', 'Round$i');
        await review(token, 'half-cent', {'price': i < 3 ? 750 : 751, 'sauceRating': 4});
      }
      expect((await usualPrice(db, 'Rundstadt')).$1, median([750, 750, 750, 751, 751, 751]));
      expect((await usualPrice(db, 'Rundstadt')).$1, 751);
      final (_, summary) = await call('GET', '/places/half-cent/summary');
      expect(summary['price'], 751);
      final (_, ranking) = await call('GET', '/ranking?lat=52&lon=8&city=Rundstadt&by=value', token: ute);
      expect(ranking['entries'].single['price'], 751);
      final (_, filtered) = await call('GET', '/ranking?lat=52&lon=8&city=Rundstadt&maxPrice=750', token: ute);
      expect(filtered['entries'], isEmpty);
    });

    test('regression: pasta and extra sauces are missing from the shop summary', () async {
      await place('t-pasta', 'Pasta Grill', 52.0, 'Pastastadt');
      await review(ute, 't-pasta', {
        'newerRatings': {'nudeln': 4.5},
        'newIngredients': ['senf', 'joghurt'],
      });
      final (_, summary) = await call('GET', '/places/t-pasta/summary');
      expect(summary['newIngredients'], unorderedEquals(['senf', 'joghurt']));
      expect(summary['newerItems']['nudeln']['average'], 4.5);
      expect(summary['items'], isNot(contains('nudeln')));
      final (_, legacy) = await call('GET', '/places/t-pasta/summary', legacyIngredients: true);
      expect(legacy['newIngredients'], isEmpty);
      final (_, ranking) = await call('GET', '/ranking?lat=52&lon=8&city=Pastastadt&by=nudeln', token: ute);
      expect(ranking['entries'].single['place']['placeId'], 't-pasta');
    });

    test('cheese and meat distribution are expert facts with majority and tie', () async {
      await place('t-expert', 'Expert Döner', 52.0, 'Expertstadt');
      await review(ute, 't-expert', {'newIngredients': ['kaese'], 'meatDistribution': 'distributed'});
      final (_, first) = await call('GET', '/places/t-expert/summary');
      expect(first['newIngredients'], ['kaese']);
      expect(first['ingredients'], isNot(contains('kaese')));
      expect(first['meatDistribution'], 'distributed');
      final (_, legacy) = await call('GET', '/places/t-expert/summary', legacyIngredients: true);
      expect(legacy['newIngredients'], isNot(contains('kaese')));
      final (_, mine) = await call('GET', '/me/reviews', token: ute);
      expect((mine as List).firstWhere((r) => r['placeId'] == 't-expert')['meatDistribution'], 'distributed');
      await review(vic, 't-expert', {'meatDistribution': 'clumped'});
      expect((await call('GET', '/places/t-expert/summary')).$2['meatDistribution'], isNull);
      await review(wim, 't-expert', {'meatDistribution': 'distributed'});
      expect((await call('GET', '/places/t-expert/summary')).$2['meatDistribution'], 'distributed');
      await review(ute, 't-expert', {'meatDistribution': 'clumped'});
      expect((await call('GET', '/places/t-expert/summary')).$2['meatDistribution'], 'clumped');
    });

    test('ranking by an ingredient most experts got', () async {
      await place('t-onion', 'Zwiebel Kebap', 52.0, 'Zwiebelstadt');
      await place('t-plain', 'Ohne Kebap', 52.0, 'Zwiebelstadt');
      await review(ute, 't-onion', {'sauceRating': 4, 'ingredients': ['tomate'], 'newIngredients': ['roteZwiebel']});
      await review(vic, 't-onion', {'sauceRating': 3, 'ingredients': ['tomate']});
      await review(wim, 't-onion', {'sauceRating': 5});
      await review(ute, 't-plain', {'sauceRating': 5, 'ingredients': ['zwiebel']});
      await review(vic, 't-plain', {'sauceRating': 5, 'ingredients': ['tomate']});
      await review(wim, 't-plain', {'sauceRating': 5, 'newIngredients': ['roteZwiebel']});

      final (_, body) = await call('GET', '/places/t-onion/summary');
      expect(body['ingredients'], ['tomate'], reason: 'shipped apps fail on unknown ingredients');
      expect(PlaceSummaryDto.fromJson(body as Map<String, dynamic>).ingredients, [Ingredient.tomate, Ingredient.roteZwiebel]);

      Future<List<String>> ranked(String ingredient) async {
        final (_, ranking) = await call('GET', '/ranking?lat=52&lon=8&city=Zwiebelstadt&ingredient=$ingredient', token: ute);
        return [for (final e in ranking['entries'] as List) e['place']['placeId'] as String];
      }

      expect(await ranked('roteZwiebel'), ['t-onion'], reason: 'one of two experts there, one of three at t-plain');
      expect(await ranked('tomate'), ['t-onion']);
      expect(await ranked('mais'), isEmpty);
      expect((await call('GET', '/ranking?lat=52&lon=8&ingredient=lauch', token: ute)).$1, 400);
    });

    test('rankings for vegans and single dishes', () async {
      final (xen, _) = await signUp('xen@example.org', 'Xen');
      await review(xen, 't-meh', {'brotRating': 4, 'items': {'falafel': 5, 'veganSauce': 5}});
      await review(vic, 't-steady', {'sauceRating': 3, 'fleischRating': 5, 'items': {'falafel': 3}});

      final (_, body) = await call('GET', '/ranking?lat=50&lon=8&by=vegan', token: ute);
      final vegan = RankingDto.fromJson(body as Map<String, dynamic>);
      expect(vegan.by, const RankBy.score(Diet.vegan));
      expect(vegan.entries.map((e) => e.place.placeId), ['t-meh', 't-steady']);
      expect(vegan.entries.first.average, closeTo(4.5, 1e-9), reason: 'falafel, sauce and bread: 4.67, stored as 4.5');
      expect(vegan.entries[1].friends.single.rating, 3, reason: "Vic's falafel");

      final (_, falafel) = await call('GET', '/ranking?lat=50&lon=8&by=falafel', token: ute);
      expect([for (final e in falafel['entries'] as List) (e['place']['placeId'], e['average'])], [('t-meh', 5.0), ('t-steady', 3.0)]);

      final (_, overall) = await call('GET', '/ranking?lat=50&lon=8', token: ute);
      expect((overall['entries'] as List).first['count'], 3, reason: "Xen's review has no Döner score");

      final (_, top) = await call('GET', '/places/top?lat=50&lon=8&limit=3&by=vegan');
      expect(ids(top), ['t-meh', 't-steady', 't-new'], reason: 'filled up with the nearest unrated place');
      expect((await call('GET', '/places/top?lat=50&lon=8&by=sauce')).$1, 400, reason: 'top lists go by main scores');

      // Yan found nothing vegan at Steady: the falafel there wasn't vegan then.
      final (yan, _) = await signUp('yan@example.org', 'Yan');
      await review(yan, 't-steady', {'veganOptions': false, 'items': {'falafel': 5}});
      final (_, after) = await call('GET', '/ranking?lat=50&lon=8&by=vegan', token: ute);
      expect([for (final e in after['entries'] as List) (e['place']['placeId'], e['count'])], [('t-meh', 1), ('t-steady', 1)]);
      final (_, veganTop) = await call('GET', '/places/top?lat=50&lon=8&limit=3&by=vegan');
      expect(ids(veganTop), ['t-meh', 't-new', 't-solo'], reason: 'most say there is nothing vegan at Steady');
    });

    test('"eating now" lasts an hour', () async {
      final ninetyMinutesAgo = DateTime.now().toUtc().subtract(const Duration(minutes: 90));
      await call('DELETE', '/me/live-status', token: vic);
      await call('POST', '/places/t-steady/visits',
          body: {'id': '55555555-5555-4555-8555-555555555555', 'visitedAt': ninetyMinutesAgo.toIso8601String()},
          token: vic);
      expect((await call('GET', '/feed/live', token: ute)).$2, isEmpty);

      await call('POST', '/places/t-steady/visits',
          body: {'id': '55555555-5555-4555-8555-555555555556', 'visitedAt': DateTime.now().toUtc().toIso8601String()},
          token: vic);
      final (_, live) = await call('GET', '/feed/live', token: ute);
      final until = DateTime.parse((live as List).single['until'] as String);
      expect(until.difference(DateTime.now()).inMinutes, inInclusiveRange(58, 60));
    });
  });

  test('regression: public registration still leads to a tester application', () async {
    for (final path in ['/', '/en', '/index.md', '/index.md?lang=en']) {
      final response = await handler(Request('GET', Uri.parse('http://localhost$path')));
      final page = await response.readAsString();
      expect(page, contains('apps.apple.com/de/app/lieblingsd%C3%B6ner/id6792510350'), reason: path);
      expect(page, contains('play.google.com/store/apps/details?id=com.robinchoice.doener'));
      expect(page, contains(path.contains('.md') ? 'https://doener.test/app)' : 'href="/app"'));
      expect(page, isNot(contains('tester-requests')));
      expect(page, isNot(contains('TestFlight')));
    }
    final before = mailer.sent.length;
    expect((await call('POST', '/tester-requests', body: {'email': 'retired@example.org', 'platform': 'ios'})).$1, 404);
    expect(mailer.sent.length, before);
    expect(await db.execute("SELECT 1 FROM tester_requests WHERE email = 'retired@example.org'"), isEmpty);
  });

  test('Android gets the latest APK', () async {
    final download = await handler(Request('GET', Uri.parse('http://localhost/android')));
    expect((download.statusCode, download.headers['location']),
        (302, 'https://github.com/robinchoice/doenerapp/releases/download/android-latest/doener.apk'));
    expect((await call('GET', '/android')).$2, {'build': 42, 'url': 'https://doener.test/android'});
  });

  test('comments stay with posts and only the author and contacts can read or write', () async {
    final (owner, ownerUser) = await signUp('comment-owner@example.org', 'CommentOwner');
    final (friend, friendUser) = await signUp('comment-friend@example.org', 'CommentFriend');
    final (other, otherUser) = await signUp('comment-other@example.org', 'CommentOther');
    final (stranger, _) = await signUp('comment-stranger@example.org', 'CommentStranger');
    for (final (token, user) in [(friend, friendUser), (other, otherUser)]) {
      await call('POST', '/friends/requests', token: owner, body: {'userId': user.id});
      await call('POST', '/friends/requests', token: token, body: {'userId': ownerUser.id});
    }
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude, city) VALUES ('comment-place', 'Comment Grill', 48, 7.85, 'Commentstadt')");
    final (_, review) = await call('PUT', '/places/comment-place/review', token: owner, body: {'sauceRating': 4});
    final (_, visit) = await call('POST', '/places/comment-place/visits', token: owner,
        body: {'id': '78900000-0000-4000-8000-000000000001', 'visitedAt': DateTime.now().toUtc().subtract(const Duration(hours: 1)).toIso8601String()});
    for (final (table, id) in [('reviews', review['id']), ('visits', visit['id'])]) {
      final path = '/$table/$id/comments';
      expect((await call('GET', path)).$1, 401);
      expect((await call('GET', path, token: stranger)).$1, 404);
      expect((await call('POST', path, token: stranger, body: {'text': 'private'})).$1, 404);
      for (final text in ['', '  ', 'x' * 1001, 12]) {
        expect((await call('POST', path, token: friend, body: {'text': text})).$1, 400);
      }
      final (status, first) = await call('POST', path, token: friend, body: {'text': '  Guten Appetit!  '});
      expect(status, 201);
      expect(first['text'], 'Guten Appetit!');
      expect(first['user']['id'], friendUser.id);
      expect((first['user'] as Map).keys, unorderedEquals(['id', 'displayName', 'reviewedPlaces', 'avatar', 'photoId']));
      final (_, second) = await call('POST', path, token: owner, body: {'text': 'Danke!'});
      final (_, page) = await call('GET', '$path?limit=1', token: friend);
      expect(page['hasMore'], isTrue);
      expect(page['comments'].single['id'], second['id']);
      final (_, older) = await call('GET', '$path?limit=1&cursor=${Uri.encodeQueryComponent(page['cursor'] as String)}', token: friend);
      expect(older['comments'].single['id'], first['id']);
      expect(older['hasMore'], isFalse);
      expect((await call('DELETE', '$path/${first['id']}', token: owner)).$1, 404);
      expect((await call('DELETE', '$path/${first['id']}', token: friend)).$1, 204);
      final (emojiStatus, emojiComment) = await call('POST', path, token: friend, body: {'text': '🥙' * 1000});
      expect(emojiStatus, 201);
      expect((await call('DELETE', '$path/${emojiComment['id']}', token: friend)).$1, 204);
      final (_, postFeed) = await call('GET', '/feed?lat=48&lon=7.85', token: friend);
      expect((postFeed['items'] as List).firstWhere((p) => p['id'] == id)['commentCount'], 1);
    }
    final path = "/reviews/${review['id']}/comments";
    final (_, hidden) = await call('POST', path, token: other, body: {'text': 'Not visible after blocking'});
    await call('PUT', '/me/blocks/${otherUser.id}', token: friend);
    final (_, blocked) = await call('GET', path, token: friend);
    expect((blocked['comments'] as List).any((c) => c['id'] == hidden['id']), isFalse);
    final (_, nearby) = await call('GET', '/feed?lat=48&lon=7.85', token: stranger);
    expect((nearby['items'] as List).firstWhere((p) => p['id'] == review['id'])['commentCount'], 0);
    final (_, mine) = await call('POST', path, token: friend, body: {'text': 'Mine'});
    await call('PUT', '/me/blocks/${friendUser.id}', token: owner);
    expect((await call('GET', path, token: friend)).$1, 404);
    expect((await call('POST', path, token: friend, body: {'text': 'No access'})).$1, 404);
    expect((await call('DELETE', "$path/${mine['id']}", token: friend)).$1, 204);
    final (_, shopReviews) = await call('GET', '/places/comment-place/reviews');
    expect((shopReviews as List).single.containsKey('comments'), isFalse);
    final (_, limited) = await call('POST', '/visits/${visit['id']}/comments', token: owner, body: {'text': 'One'});
    await db.execute(Sql.named("UPDATE rate_limits SET count = 60 WHERE key = @key"), parameters: {'key': 'comments:${ownerUser.id}'});
    expect((await call('POST', '/visits/${visit['id']}/comments', token: owner, body: {'text': 'Over limit'})).$1, 429);
    await db.execute(Sql.named('DELETE FROM visits WHERE id = @id:uuid'), parameters: {'id': visit['id']});
    expect(await queryOne(db, 'SELECT 1 FROM post_comments WHERE id = @id:uuid', {'id': limited['id']}), isNull);
  });

  test('regression: old applications outlive the 90-day limit after the form is retired', () async {
    await db.execute("INSERT INTO tester_requests (email, platform, created_at) VALUES "
        "('expired@example.org', 'ios', now() - interval '91 days'), ('recent@example.org', 'ios', now())");
    await signUp('direct@example.org', 'Direct');
    final rows = await db.execute("SELECT email FROM tester_requests WHERE email IN ('expired@example.org', 'recent@example.org')");
    expect(rows.single.single, 'recent@example.org');
  });

  group('closed sign-up', () {
    Future<(int, dynamic)> login(String email, {String? inviteCode}) =>
        call('POST', '/auth/login', body: {'email': email, 'inviteCode': ?inviteCode}, closed: true);
    Future<(int, dynamic)> verify(String email, {String? inviteCode}) => call('POST', '/auth/verify',
        body: {'email': email, 'code': lastCode(), 'inviteCode': ?inviteCode}, closed: true);

    test('strangers get a message in both languages and no mail', () async {
      final before = mailer.sent.length;
      final (status, body) = await login('fremd@example.org');
      expect(status, 403);
      expect(body['error'], allOf(contains('Registrierung ist noch geschlossen'), contains('Sign-up is still closed')));
      expect(mailer.sent.length, before);
      expect((await login('fremd@example.org', inviteCode: 'unknown')).$1, 403, reason: 'an unknown code opens nothing');
    });

    test('tester requests from before the closing still sign up', () async {
      await db.execute("INSERT INTO tester_requests (email, platform, created_at) VALUES "
          "('frueh@example.org', 'ios', '2026-10-15 13:00+00'), ('spaet@example.org', 'ios', '2026-10-15 15:00+00')");
      expect((await login('frueh@example.org')).$1, 204);
      expect((await verify('frueh@example.org')).$2['isNewUser'], isTrue);
      expect((await login('spaet@example.org')).$1, 403);
    });

    test('existing accounts and the allowlist log in', () async {
      await signUp('bestand@example.org', 'Bestand');
      expect((await login('Bestand@example.org')).$1, 204);
      expect((await verify('bestand@example.org')).$2['isNewUser'], isFalse);

      expect((await login(' Liste@Example.org ')).$1, 204);
      expect((await verify('liste@example.org')).$2['isNewUser'], isTrue);
    });

    test('admins sign up without an invite, or nobody could invite', () async {
      expect((await login('Chefin@example.org')).$1, 204);
      expect((await verify('chefin@example.org')).$2['isNewUser'], isTrue);
    });

    test('the login link for agents opens the test account once, without a mail', () async {
      final before = mailer.sent.length;
      final link = Uri.parse(await loginLink(deps, 'agent@example.org'));
      expect('${link.origin}${link.path}', 'https://doener.test/login');
      expect(mailer.sent.length, before);
      final token = link.queryParameters['token'];
      final (status, body) = await call('POST', '/auth/verify', body: {'token': token}, closed: true);
      expect(status, 200);
      expect(body['isNewUser'], isFalse);
      expect((await call('POST', '/auth/verify', body: {'token': token}, closed: true)).$1, 401);
    });

    test("a friend's invite link opens no account, testers can't bring in others", () async {
      final (frieda, _) = await signUp('frieda@example.org', 'Frieda');
      final code = (await call('GET', '/me/invite', token: frieda)).$2['code'] as String;
      final before = mailer.sent.length;
      expect((await login('freund@example.org', inviteCode: code)).$1, 403);
      expect(mailer.sent.length, before);
    });

    test('admins invite testers, everyone else may not', () async {
      final (robin, _) = await signUp('robin@doener.test', 'Robin');
      final (gast, _) = await signUp('gast@example.org', 'Gast');
      expect((await call('GET', '/auth/me', token: robin)).$2['admin'], isTrue);
      expect((await call('GET', '/auth/me', token: gast)).$2['admin'], isFalse);

      expect((await call('POST', '/auth/invite', body: {'email': 'tess@example.org'})).$1, 401);
      expect((await call('POST', '/auth/invite', body: {'email': 'tess@example.org'}, token: gast)).$1, 403);
      expect((await call('POST', '/auth/invite', body: {'email': 'kaputt'}, token: robin)).$1, 400);
      final (invited, result) = await call('POST', '/auth/invite', body: {'email': ' Tess@Example.org'}, token: robin, closed: true);
      expect((invited, result['testFlight']), (200, null), reason: 'no iPhone, no TestFlight');
      expect(mailer.sent.last.to, 'tess@example.org');
      expect(mailer.sent.last.requestedLogin, isFalse);
      expect(mailer.sent.last.subject, 'Robin lädt dich zu Lieblingsdöner ein');

      final (status, body) = await verify('tess@example.org');
      expect(status, 200);
      expect(body['isNewUser'], isFalse, reason: 'the invite created the account');
      expect((await login('tess@example.org')).$1, 204, reason: 'logs in like any account later on');
      expect((await call('POST', '/auth/invite', body: {'email': 'tess@example.org'}, token: robin)).$1, 200,
          reason: 'inviting twice mails again');
      final (_, iphone) = await call('POST', '/auth/invite', body: {'email': 'ida@example.org', 'platform': 'ios'}, token: robin);
      expect(iphone['testFlight'], 'off', reason: 'without an App Store Connect key nothing goes to TestFlight');
    });

    test('admins see tester requests with the inviter and let them in or turn them down', () async {
      final (robin, _) = await signUp('robin@doener.test', 'Robin');
      final (gast, _) = await signUp('gast2@example.org', 'Gastgeber');
      await db.execute("INSERT INTO tester_requests (email, platform, invited_by) VALUES "
          "('neu@example.org', 'android', (SELECT id FROM users WHERE email = 'gast2@example.org')), "
          "('nein@example.org', 'ios', NULL)");

      expect((await call('GET', '/tester-requests', token: gast)).$1, 403);
      final (_, list) = await call('GET', '/tester-requests', token: robin);
      final requests = [for (final r in list as List) TesterRequestDto.fromJson(r as Map<String, dynamic>)];
      final neu = requests.firstWhere((r) => r.email == 'neu@example.org');
      expect((neu.platform, neu.invitedBy), ('android', 'Gastgeber'));
      final nein = requests.firstWhere((r) => r.email == 'nein@example.org');

      expect((await call('POST', '/tester-requests/${neu.id}/invite', token: gast)).$1, 403);
      final (status, result) = await call('POST', '/tester-requests/${neu.id}/invite', token: robin);
      expect((status, result['testFlight']), (200, null));
      expect(mailer.sent.last.to, 'neu@example.org');
      expect(mailer.sent.last.text, contains('https://doener.test/android'), reason: 'Android gets the APK');
      expect((await login('neu@example.org')).$1, 204, reason: 'the account exists now');
      final (_, friends) = await call('GET', '/friends', token: gast);
      expect((friends as List).map((f) => f['status']), contains('accepted'), reason: 'friends with whoever brought them');

      expect((await call('DELETE', '/tester-requests/${nein.id}', token: robin)).$1, 204);
      final (_, after) = await call('GET', '/tester-requests', token: robin);
      expect((after as List).map((r) => r['email']), isNot(anyOf(contains('neu@example.org'), contains('nein@example.org'))));
    });
  });

  group('invites', () {
    test('opening the link makes friends without a request', () async {
      final (ina, inaUser) = await signUp('ina@example.org', 'Ina');
      final (status, invite) = await call('GET', '/me/invite', token: ina);
      expect(status, 200);
      final code = invite['code'] as String;
      expect(invite['url'], 'https://doener.test/i/$code');
      expect((await call('GET', '/me/invite', token: ina)).$2['code'], code, reason: 'stays until reset');
      expect((await call('GET', '/invites/$code')).$2['displayName'], 'Ina');

      // A new account remembers whose link brought it in.
      await call('POST', '/auth/login', body: {'email': 'jan@example.org'});
      final (_, auth) = await call('POST', '/auth/verify', body: {'email': 'jan@example.org', 'code': lastCode(), 'inviteCode': code});
      final jan = auth['token'] as String;
      final invitedBy = await db.execute(
        Sql.named('SELECT invited_by FROM users WHERE id = @id:uuid'),
        parameters: {'id': auth['user']['id']},
      );
      expect(invitedBy.single.single, inaUser.id);

      final (accepted, friendship) = await call('POST', '/invites/$code/accept', token: jan);
      expect(accepted, 200);
      expect(friendship['status'], 'accepted');
      expect(friendship['user']['id'], inaUser.id);
      final (_, inasFriends) = await call('GET', '/friends', token: ina);
      expect((inasFriends as List).single['status'], 'accepted');
      expect((await call('POST', '/invites/$code/accept', token: jan)).$1, 200, reason: 'opening it twice is harmless');

      expect((await call('POST', '/invites/$code/accept', token: ina)).$1, 400);
      expect((await call('POST', '/invites/$code/accept')).$1, 401);
      expect((await call('POST', '/invites/unknown/accept', token: jan)).$1, 404);
    });

    test('the link settles an open request, a reset kills the old link', () async {
      final (kai, kaiUser) = await signUp('kai@example.org', 'Kai');
      final (lea, _) = await signUp('lea@example.org', 'Lea');
      await call('POST', '/friends/requests', body: {'userId': kaiUser.id}, token: lea);

      final (_, invite) = await call('GET', '/me/invite', token: kai);
      final (_, friendship) = await call('POST', '/invites/${invite['code']}/accept', token: lea);
      expect(friendship['status'], 'accepted');

      final (_, fresh) = await call('POST', '/me/invite/reset', token: kai);
      expect(fresh['code'], isNot(invite['code']));
      expect((await call('GET', '/invites/${invite['code']}')).$1, 404);
      expect((await call('GET', '/invites/${fresh['code']}')).$1, 200);
    });

    test('invite page previews the inviter without injecting markup', () async {
      final (nora, _) = await signUp('nora@example.org', '<i>Nora</i>');
      final code = (await call('GET', '/me/invite', token: nora)).$2['code'] as String;

      Future<(int, String)> page(String path) async {
        final response = await handler(Request('GET', Uri.parse('http://localhost$path')));
        return (response.statusCode, await response.readAsString());
      }

      final (status, html) = await page('/i/$code');
      expect(status, 200);
      expect(html, contains('<meta property="og:title" content="&lt;i&gt;Nora&lt;/i&gt; lädt dich zu Lieblingsdöner ein">'));
      expect(html, isNot(contains('<i>Nora')));
      expect(html, contains('<meta property="og:image" content="https://doener.test/icons/Icon-512.png">'));
      expect(html, contains('href="/app?invite=$code"'));
      expect(html, contains('registrieren'));
      expect(html, isNot(contains('#test')));

      final (missing, notFound) = await page('/i/%3Cscript%3E');
      expect(missing, 404);
      expect(notFound, isNot(contains('<script')));
    });

    test('review link and poster of a shop', () async {
      Future<(int, String)> page(String path) async {
        final response = await handler(Request('GET', Uri.parse('http://localhost$path')));
        return (response.statusCode, await response.readAsString());
      }

      final (status, html) = await page('/b/place-kebap');
      expect(status, 200);
      expect(html, contains('Kebap Haus'));
      expect(html, contains('href="/app?review=place-kebap"'));
      expect(html, contains('registrieren'));
      expect(html, isNot(contains('#test')));
      expect(html, contains('Ortsdaten: Google Maps'));

      final (posterStatus, poster) = await page('/aushang/place-kebap');
      expect(posterStatus, 200);
      expect(poster, contains('<svg'));
      expect(poster, contains('https://doener.test/b/place-kebap'));

      final (unknownStatus, unknown) = await page('/b/place-unknown');
      expect(unknownStatus, 200, reason: 'a poster outlives the 30-day cache; the app loads the shop again');
      expect(unknown, allOf(contains('href="/app?review=place-unknown"'), isNot(contains('Ortsdaten'))));
      expect((await page('/b/%3Cscript%3E')).$1, 404);
      expect((await page('/aushang/%3Cscript%3E')).$1, 404);

      expect((await call('GET', '/places/place-gone')).$1, 404, reason: 'Google only for signed-in users');
      final (plakat, _) = await signUp('poster@example.org', 'Plakat');
      final (status2, gone) = await call('GET', '/places/place-gone', token: plakat);
      expect((status2, gone['name']), (200, 'Kebap Haus'));
    });
  });

  test('place cache stays within Google\'s 30 days', () async {
    final (carla, _) = await signUp('carla@example.org', 'Carla');
    await call('POST', '/places/place-kebap/visits',
        body: {'id': '33333333-3333-4333-8333-333333333333', 'visitedAt': '2026-01-01T12:00:00Z'}, token: carla);
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude) VALUES ('place-unused', 'Alt', 48, 7.85)");
    await db.execute("UPDATE places SET synced_at = now() - interval '31 days', name = 'Veraltet' "
        "WHERE google_place_id IN ('place-kebap', 'place-unused')");

    await maintainPlaceCache(deps);

    final (_, kept) = await call('GET', '/places/place-kebap');
    expect(kept['name'], 'Kebap Haus', reason: 'visited place is refreshed from Google');
    expect((await call('GET', '/places/place-unused')).$1, 404, reason: 'unused stale place is dropped');
  });

  test('regression: vanished Google places close without losing visits or daily retries', () async {
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude) VALUES ('place-vanished', 'Alt', 48, 7.85)");
    final (_, visitor) = await signUp('vanished@example.org', 'Vanished');
    await db.execute(Sql.named("INSERT INTO visits (id, user_id, place_id, visited_at) "
        "SELECT gen_random_uuid(), @user:uuid, id, now() FROM places WHERE google_place_id = 'place-vanished'"),
        parameters: {'user': visitor.id});
    var requests = 0;
    final gone = Deps(db: db, config: deps.config, mailer: mailer, httpClient: MockClient((_) async {
      requests++;
      return http.Response('{"error":{"status":"NOT_FOUND"}}', 404);
    }));
    await db.execute("UPDATE places SET synced_at = now() - interval '26 days' WHERE google_place_id = 'place-vanished'");
    await maintainPlaceCache(gone);
    final row = await queryOne(db, "SELECT id, business_status, opening_hours FROM places WHERE google_place_id = 'place-vanished'");
    expect(row!['business_status'], 'CLOSED_PERMANENTLY');
    expect(row['opening_hours'], isNull);
    expect((await db.execute(Sql.named('SELECT 1 FROM visits WHERE place_id = @id:uuid'), parameters: {'id': row['id']})), isNotEmpty);
    expect(await queryOne(db, "SELECT 1 FROM active_place_view WHERE google_place_id = 'place-vanished'"), isNull);
    final afterFirst = requests;
    await maintainPlaceCache(gone);
    expect(requests, afterFirst);
    await maintainPlaceCache(deps);
  });

  test('regression: an announcement Google withdrew is dropped, not kept as a closed shop', () async {
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude, business_status) "
        "VALUES ('place-withdrawn', 'Nie eröffnet', 48, 7.85, 'FUTURE_OPENING')");
    // Google only lost this one; every other shop stays as it is.
    final gone = Deps(db: db, config: deps.config, mailer: mailer, httpClient: MockClient((request) async {
      return request.url.path.endsWith('/place-withdrawn')
          ? http.Response('{"error":{"status":"NOT_FOUND"}}', 404)
          : http.Response('unavailable', 503);
    }));
    await maintainPlaceCache(gone);
    expect(await queryOne(db, "SELECT 1 FROM places WHERE google_place_id = 'place-withdrawn'"), isNull);
  });

  test('the prefetch searches areas block by block and splits full blocks', () async {
    var requests = 0;
    // Blocks wider than 0.1° are full: three pages and more behind them.
    final google = MockClient((request) async {
      requests++;
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final rect = body['locationRestriction']['rectangle'] as Map<String, dynamic>;
      final (lat, lon) = (rect['low']['latitude'] as num, rect['low']['longitude'] as num);
      final full = (rect['high']['latitude'] as num) - lat > 0.1;
      final page = body['pageToken'] as String? ?? '0';
      return http.Response(
        jsonEncode({
          'places': [
            {
              'id': 'prefetch-$lat-$lon-${rect['high']['latitude']}-$page',
              'displayName': {'text': 'Prefetch Döner'},
              'location': {'latitude': lat + 0.01, 'longitude': lon + 0.01},
            },
          ],
          if (full) 'nextPageToken': '${int.parse(page) + 1}',
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final prefetchDeps = Deps(db: db, config: deps.config, mailer: LogMailer(), httpClient: google);
    // One block of 8 × 8 tiles far from the other tests.
    const area = [PrefetchArea('Testsee', 60.01, 30.01, 60.02, 30.02)];

    await prefetchPlaces(prefetchDeps, areas: area);
    expect(requests, 3 + 4 * 3 + 16, reason: 'block and quarters are full, their quarters are not');
    final tiles = await queryOne(db, "SELECT count(*)::int AS n FROM search_tiles WHERE tile_key LIKE '10__:200_'");
    expect(tiles!['n'], 64);
    final places = await queryOne(db, "SELECT count(*)::int AS n FROM places WHERE name = 'Prefetch Döner'");
    expect(places!['n'], 3 + 4 * 3 + 16);

    await prefetchPlaces(prefetchDeps, areas: area);
    expect(requests, 31, reason: 'searched blocks wait 25 days');
  });

  test('the prefetch splits a full tile further', () async {
    var requests = 0;
    // Everything around the hotspot is full down to 0.015°.
    const hotspot = (61.015, 31.015);
    final google = MockClient((request) async {
      requests++;
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final r = body['locationRestriction']['rectangle'] as Map<String, dynamic>;
      final (s, w, n, e) = (r['low']['latitude'] as num, r['low']['longitude'] as num, r['high']['latitude'] as num, r['high']['longitude'] as num);
      final full = n - s > 0.01 && s <= hotspot.$1 && hotspot.$1 < n && w <= hotspot.$2 && hotspot.$2 < e;
      final page = body['pageToken'] as String? ?? '0';
      return http.Response(jsonEncode({'places': [], if (full) 'nextPageToken': '${int.parse(page) + 1}'}), 200,
          headers: {'content-type': 'application/json'});
    });
    final prefetchDeps = Deps(db: db, config: deps.config, mailer: LogMailer(), httpClient: google);
    const area = [PrefetchArea('Testfjord', 61.01, 31.01, 61.02, 31.02)];

    // The blocks of 8, 4, 2 and 1 tiles and the tile's quarter around it are
    // full, each next to three that aren't.
    await prefetchPlaces(prefetchDeps, areas: area);
    expect(requests, 3 + 4 * (3 + 3) + 4, reason: 'the full quarter\'s quarters hold everything');
    final tiles = await queryOne(db, "SELECT count(*)::int AS n FROM search_tiles WHERE tile_key LIKE '103_:203_'");
    expect(tiles!['n'], 64);
  });

  test('a schedule runs once per period, and again an hour after a failed run', () async {
    var runs = 0;
    Future<void> run() => runSchedule(db, 'place_cache', const Duration(hours: 24), () async => runs++);
    await Future.wait([run(), run()]);
    expect(runs, 1, reason: 'claimed by one instance only');
    await run();
    expect(runs, 1, reason: 'not due again yet');
    final next = await db.execute("SELECT next_run_at > now() + interval '23 hours' FROM schedules WHERE name = 'place_cache'");
    expect(next.first.first, isTrue);

    await db.execute("UPDATE schedules SET next_run_at = now() WHERE name = 'place_cache'");
    await expectLater(runSchedule(db, 'place_cache', const Duration(hours: 24), () => throw StateError('down')), throwsStateError);
    final retry = await db.execute("SELECT next_run_at BETWEEN now() + interval '59 minutes' AND now() + interval '1 hour' "
        "FROM schedules WHERE name = 'place_cache'");
    expect(retry.first.first, isTrue);
  });

  test('announced openings become news once they open', () async {
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude, city, business_status, opening_date) VALUES "
        "('place-announced', 'Neuer Grill', 48.003, 7.853, 'Freiburg', 'FUTURE_OPENING', to_char(current_date, 'YYYY-MM-DD')), "
        "('place-later', 'Später Grill', 48.004, 7.854, 'Freiburg', 'FUTURE_OPENING', '2099-01')");
    final before = NewPlacesDto.fromJson((await call('GET', '/places/new?lat=48&lon=7.85')).$2 as Map<String, dynamic>);
    expect(before.opened, isEmpty);
    expect(before.upcoming.map((p) => p.placeId), ['place-announced', 'place-later']);
    expect(before.upcoming.last.opensOn, '2099-01');
    expect((await call('GET', '/places/place-announced')).$1, 404, reason: 'not open yet');
    final (olga, _) = await signUp('olga@example.org', 'Olga');
    await call('PUT', '/me/push-token', body: {'token': 'tok-olga', 'platform': 'ios', 'latitude': 48.003, 'longitude': 7.853}, token: olga);
    await call('PATCH', '/users/me', body: {'quietHours': false}, token: olga);
    final (pia, piaUser) = await signUp('pia@example.org', 'Pia');
    final piaDevice = {'token': 'tok-pia', 'platform': 'android', 'latitude': 48.003, 'longitude': 7.853, 'fetchKey': 'p' * 43};
    await call('PUT', '/me/push-token', body: piaDevice, token: pia);
    final pause = {'quietHours': false, 'pushPausedUntil': DateTime.now().toUtc().add(const Duration(hours: 1)).toIso8601String()};
    await call('PATCH', '/users/me', body: pause, token: pia);
    final pushes = pusher.sent.length;

    await maintainPlaceCache(deps);
    expect(pusher.sent.length, pushes + 1);
    expect(pusher.sent.last.tokens, ['tok-olga'], reason: 'everyone in the city who takes pushes now');
    expect(pusher.sent.last.title, 'Lieblingsdöner', reason: 'no fetch key, neutral');
    final event = await db.execute("SELECT title, body, pending FROM push_events WHERE type = 'new_place' ORDER BY pending");
    expect(event, [
      ['Neuer Döner in Freiburg', 'Neuer Grill hat aufgemacht', false],
      ['Neuer Döner in Freiburg', 'Neuer Grill hat aufgemacht', true],
    ]);
    await maintainPlaceCache(deps);
    expect(pusher.sent.length, pushes + 1, reason: 'once per opening');

    await pushPending(deps);
    expect(pusher.sent.length, pushes + 1, reason: 'Pia is still paused');
    await call('PATCH', '/users/me', body: {'pushPausedUntil': DateTime.now().toUtc().toIso8601String()}, token: pia);
    await pushPending(deps);
    expect(pusher.sent.length, pushes + 2, reason: 'after the pause');
    expect([pusher.sent.last.tokens, pusher.sent.last.data['type']], [['tok-pia'], 'new_place']);
    await pushPending(deps);
    expect(pusher.sent.length, pushes + 2, reason: 'once');
    final (_, bell) = await call('GET', '/me/inbox', token: pia);
    expect(InboxDto.fromJson(bell as Map<String, dynamic>).items.map((i) => (i.title, i.body)),
        contains(('Neuer Döner in Freiburg', 'Neuer Grill hat aufgemacht')));
    final (noPush, _) = await signUp('quentin@example.org', 'Quentin');
    Future<Iterable<InboxItemDto>> shops(String path) async =>
        InboxDto.fromJson((await call('GET', path, token: noPush)).$2 as Map<String, dynamic>).items.where((i) => i.type == 'new_place');
    expect(await shops('/me/inbox'), isEmpty, reason: 'no city known');
    expect(await shops('/me/inbox?lat=48.003&lon=7.853'), hasLength(1), reason: 'the city where the app is');
    await call('POST', '/me/inbox/seen', token: pia);
    await db.execute(
      Sql.named("UPDATE push_events SET pending = true, created_at = now() - interval '1 minute' WHERE user_id = @id:uuid"),
      parameters: {'id': piaUser.id},
    );
    await pushPending(deps);
    expect(pusher.sent.length, pushes + 2, reason: 'seen in the bell already');

    final after = NewPlacesDto.fromJson((await call('GET', '/places/new?lat=48&lon=7.85')).$2 as Map<String, dynamic>);
    expect(after.opened.single.placeId, 'place-announced');
    expect(after.opened.single.openedOn, isNotNull);
    expect(after.upcoming.single.placeId, 'place-later', reason: 'checked only from the announced day on');
    expect((await call('GET', '/places/place-announced')).$1, 200);
  });

  test('regression: a falafel filling counts towards the ranking and can be changed back to an extra', () async {
    final (token, _) = await signUp('filling@example.org', 'Sam');
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude, city) VALUES ('filling', 'Grill', 51, 9, 'Füllstadt')");
    Future<dynamic> save(String filling, Map<String, double> ratings) async {
      final (status, body) = await call('PUT', '/places/filling/review', body: {'filling': filling, 'ratings': ratings}, token: token);
      expect(status, 200);
      return body;
    }

    final saved = await save('falafel', {'sauce': 4, 'falafel': 5, 'fleisch': 1});
    expect([saved['filling'], saved['score']], ['falafel', 4.5]);
    final (_, ranking) = await call('GET', '/ranking?lat=51&lon=9', token: token);
    expect(ranking['entries'][0]['average'], 4.5);
    expect((await save('halloumi', {'halloumi': 3}))['score'], 3);
    expect((await save('halloumi', {'halloumi': 5}))['score'], 5);
    expect((await save('fleisch', {'halloumi': 5}))['score'], isNull);
    final (invalid, _) = await call('PUT', '/places/filling/review', body: {'filling': 'pizza', 'sauceRating': 5}, token: token);
    expect(invalid, 400);
  });

  test('regression: editing a falafel review from a build without fillings keeps the falafel', () async {
    final (token, _) = await signUp('oldbuild@example.org', 'Ole');
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude, city) VALUES ('oldbuild', 'Grill', 51, 9, 'Altstadt')");
    final ratings = {'sauce': 5, 'falafel': 5, 'brot': 3};
    await call('PUT', '/places/oldbuild/review', body: {'filling': 'falafel', 'ratings': ratings}, token: token);
    final (status, edited) = await call('PUT', '/places/oldbuild/review', body: {'ratings': ratings, 'price': 750}, token: token);
    expect(status, 200);
    expect([edited['filling'], edited['score']], ['falafel', 4.5]);
  });

  test('editing an older review keeps its overall rating', () async {
    final (ida, idaUser) = await signUp('ida@example.org', 'Ida');
    await db.execute(
      Sql.named("INSERT INTO reviews (user_id, place_id, rating) SELECT @user:uuid, id, 4 FROM places WHERE google_place_id = 'place-kebap'"),
      parameters: {'user': idaUser.id},
    );
    final (_, kept) = await call('PUT', '/places/place-kebap/review', body: {'text': 'Immer noch gut'}, token: ida);
    expect(kept['rating'], 4, reason: 'no sauce, meat or bread to derive it from');
    final (_, derived) = await call('PUT', '/places/place-kebap/review', body: {'sauceRating': 2}, token: ida);
    expect(derived['rating'], 2, reason: 'rated Döner items take over');
  });

  test('best-of lists: frozen once per year, on their page, the seal, the summary and the ranking', () async {
    Future<(int, String)> page(String path) async {
      final response = await handler(Request('GET', Uri.parse('http://localhost$path')));
      return (response.statusCode, await response.readAsString());
    }

    // Teststadt, far from the other shops: shop i is rated 5.5 - 0.5 i by ten fans in 2026, shop 6
    // only by nine. A review from 2025 doesn't count, vegan scores only exist at one shop.
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude, address, city) SELECT "
        "'best-' || i, 'Grill ' || i, 50 + i * 0.001, 10, 'Hauptstr. ' || i, 'Teststadt' FROM generate_series(1, 6) i");
    await db.execute("INSERT INTO users (email, display_name) SELECT 'fan' || u || '@best.test', 'Fan ' || u FROM generate_series(1, 11) u");
    await db.execute("INSERT INTO reviews (user_id, place_id, rating, vegan_rating, text, updated_at) "
        "SELECT u.id, p.id, 5.5 - 0.5 * substr(p.google_place_id, 6)::int, "
        "CASE WHEN p.google_place_id = 'best-2' THEN 5 END, "
        "CASE u.display_name WHEN 'Fan 1' THEN 'Kurz' WHEN 'Fan 2' THEN 'Die längste Bewertung, mit <Soße>' END, "
        "'2026-06-01 12:00+02' FROM users u, places p WHERE u.email LIKE '%@best.test' AND p.google_place_id LIKE 'best-%' "
        "AND u.display_name <> 'Fan 11' AND NOT (p.google_place_id = 'best-6' AND u.display_name = 'Fan 10')");
    await db.execute("INSERT INTO reviews (user_id, place_id, rating, updated_at) SELECT u.id, p.id, 5, '2025-12-31 23:30+01' "
        "FROM users u, places p WHERE u.display_name = 'Fan 11' AND p.google_place_id = 'best-5'");

    await computeBestOf(db, 2026);
    await computeBestOf(db, 2026);
    final rows = await db.execute("SELECT category, rank, (SELECT google_place_id FROM places WHERE id = place_id), count "
        "FROM best_of WHERE city = 'Teststadt' ORDER BY category, rank");
    expect([for (final r in rows) r.join(' ')], [
      for (var i = 1; i <= 5; i++) 'overall $i best-$i 10',
    ], reason: 'best-6 has nine reviews, the 2025 one is not counted, one vegan shop is fewer than $bestOfMinPlaces');

    final (status, html) = await page('/bestenliste/teststadt/2026');
    expect(status, 200);
    expect(html, contains('Die besten Döner in Teststadt 2026'));
    expect(html, contains('<q>Die längste Bewertung, mit &lt;Soße&gt;</q>'));
    expect(html, isNot(contains('Fan 2')), reason: 'quotes without names');
    expect(html, contains('Plätze 4–5'));
    expect((await page('/bestenliste/teststadt/2026?lang=en')).$2, contains('The best döner in Teststadt 2026'));
    expect((await page('/bestenliste/teststadt/2025')).$1, 404);
    expect((await page('/bestenliste/nirgendwo/2026')).$1, 404);

    final (sealStatus, seal) = await page('/siegel/best-1');
    expect(sealStatus, 200);
    expect(seal, allOf(contains('DÖNER-RANKING TESTSTADT'), contains('Platz 1<tspan'), contains('Ø 5,0 aus 10 Bewertungen im Jahr 2026')));
    expect((await page('/siegel/best-1?lang=en')).$2, contains('Avg. 5.0 from 10 reviews in 2026'));
    expect((await page('/siegel/best-4')).$1, 404, reason: 'only the first $bestOfAwardedRanks get a seal');
    expect((await page('/b/best-2')).$2, contains('Platz 2 in Teststadt 2026'));

    final (_, summary) = await call('GET', '/places/best-1/summary');
    final award = PlaceSummaryDto.fromJson(summary as Map<String, dynamic>).awards.single;
    expect((award.year, award.rank, award.category, award.path), (2026, 1, BestOfCategory.overall, '/bestenliste/teststadt/2026'));
    expect(PlaceSummaryDto.fromJson((await call('GET', '/places/best-4/summary')).$2 as Map<String, dynamic>).awards, isEmpty);

    final (token, _) = await signUp('bestenliste@example.org', 'Bestenleser');
    final (_, ranking) = await call('GET', '/ranking?lat=50.001&lon=10&by=overall', token: token);
    final bestOf = RankingDto.fromJson(ranking as Map<String, dynamic>).bestOf!;
    expect(bestOf.entries.map((e) => e.name), ['Grill 1', 'Grill 2', 'Grill 3']);
    expect(bestOf.path, '/bestenliste/teststadt/2026');
    final (_, vegan) = await call('GET', '/ranking?lat=50.001&lon=10&by=vegan', token: token);
    expect(RankingDto.fromJson(vegan as Map<String, dynamic>).bestOf, isNull);
  });

  for (final publicUrl in [null, 'https://public.doener.test/preview']) {
    test('public links use ${publicUrl ?? 'the request origin with its port'}', () async {
      final config = Config(database: deps.config.database, publicUrl: publicUrl, webDir: '/nonexistent');
      final pages = buildHandler(Deps(db: db, config: config, mailer: mailer, httpClient: deps.httpClient));
      final base = publicUrl ?? 'http://localhost:9876';

      for (final path in ['/b/best-1', '/i/unknown', '/bestenliste/teststadt/2026']) {
        final response = await pages(Request('GET', Uri.parse('http://localhost:9876$path')));
        expect(response.statusCode, path == '/i/unknown' ? 404 : 200);
        final html = await response.readAsString();
        expect(html.replaceAll('&#47;', '/'),
            contains('content="$base/${path.startsWith('/bestenliste') ? 'og-image-de.png' : 'icons/Icon-512.png'}"'));
      }

      final response = await pages(Request('GET', Uri.parse('http://localhost:9876/llms.txt')));
      expect(response.statusCode, 200);
      expect(await response.readAsString(), contains('($base/index.md)'));
    });
  }

  test('public pages for agents: llms.txt, Markdown per page, no reviews or profiles', () async {
    Future<Response> get(String path, [Map<String, String> headers = const {}]) async =>
        await handler(Request('GET', Uri.parse('http://localhost$path'), headers: headers));

    final llms = await get('/llms.txt');
    expect(llms.headers['content-type'], 'text/plain; charset=utf-8');
    final text = await llms.readAsString();
    expect(text, startsWith('# Lieblingsdöner\n\n> Döner bewertet nach Soße'));
    expect(text, contains('https://doener.test/llms-full.txt'));
    expect(text, contains('https://doener.test/llms.txt?lang=en'));
    expect(text, contains('- [Lieblingsdöner – Der beste Döner deiner Stadt](https://doener.test/index.md): '));
    expect(text, contains('- [Die besten Döner in Teststadt 2026](https://doener.test/bestenliste/teststadt/2026.md): 1. Grill 1 · 2. Grill 2 · 3. Grill 3'));
    expect(text, contains('(https://doener.test/datenschutz.md)'));

    final english = await (await get('/llms.txt?lang=en', {'accept-language': 'de'})).readAsString();
    expect(english, contains('The best döner in your city'));
    expect(english, contains('https://doener.test/index.md?lang=en'));
    expect(await (await get('/index.md', {'accept-language': 'en-US,en'})).readAsString(), contains('Rate honestly'));

    final full = await (await get('/llms-full.txt')).readAsString();
    for (final path in ['/index.md', '/bestenliste/teststadt/2026.md', '/datenschutz.md']) {
      final response = await get(path);
      expect(response.statusCode, 200, reason: path);
      expect(response.headers['content-type'], 'text/markdown; charset=utf-8');
      final markdown = await response.readAsString();
      expect(markdown, startsWith('# '));
      expect(full, contains(markdown.trim()));
    }

    final list = await (await get('/bestenliste/teststadt/2026.md?lang=en')).readAsString();
    expect(list, contains('1. Grill 1 – Hauptstr. 1 · Avg. 5.0 · 10 reviews'));
    expect(list, isNot(contains('längste Bewertung')), reason: 'no quotes from single reviews');
    expect(await (await get('/datenschutz.md')).readAsString(), allOf(contains('## 1. Verantwortlich'), isNot(contains('<'))));

    // Accept: text/markdown gets the Markdown under the page's own URL, everyone else the HTML.
    const md = {'accept': 'text/markdown'};
    expect(await (await get('/', md)).readAsString(), startsWith('# Lieblingsdöner – Der beste Döner deiner Stadt'));
    expect(await (await get('/en', md)).readAsString(), startsWith('# Lieblingsdöner – The best döner in your city'));
    expect(await (await get('/bestenliste/teststadt/2026/', md)).readAsString(), startsWith('# Die besten Döner in Teststadt 2026'));
    expect((await get('/')).headers['content-type'], 'text/html; charset=utf-8');

    for (final path in ['/app.md', '/i/abc.md', '/b/best-1.md', '/bestenliste/teststadt/2025.md']) {
      expect((await get(path)).statusCode, 404, reason: path);
    }
    expect((await get('/api/v1/health', md)).headers['content-type'], startsWith('application/json'));
  });

  test('closures leave discovery but keep reviews, visits, feeds and frozen awards after migration', () async {
    final (owner, user) = await signUp('history@example.org', 'HistoryFan');
    final (reader, _) = await signUp('history-reader@example.org', 'HistoryReader');
    await db.execute("INSERT INTO places (google_place_id, name, latitude, longitude, city, business_status, opened_on) VALUES "
        "('archive-open', 'Still Open', 49, 11, 'Archivstadt', 'OPERATIONAL', current_date), "
        "('archive-closed', 'Now Closed', 49, 11, 'Archivstadt', 'OPERATIONAL', current_date), "
        "('archive-temporary', 'Temporary Closure', 49, 11, 'Archivstadt', 'CLOSED_TEMPORARILY', current_date), "
        "('archive-unknown', 'Unknown Status', 49, 11, 'Archivstadt', NULL, current_date), "
        "('archive-unrated', 'Closed Unrated', 49, 11, 'Archivort', 'CLOSED_PERMANENTLY', current_date)");
    await db.execute(
      Sql.named('INSERT INTO reviews (user_id, place_id, rating, sauce_rating) '
          "SELECT @user:uuid, id, 4, 4 FROM places WHERE city = 'Archivstadt'"),
      parameters: {'user': user.id},
    );
    await db.execute(
      Sql.named('INSERT INTO visits (id, user_id, place_id, visited_at) '
          "SELECT gen_random_uuid(), @user:uuid, id, now() - interval '1 day' FROM places WHERE google_place_id = 'archive-closed'"),
      parameters: {'user': user.id},
    );
    await db.execute("UPDATE places SET business_status = 'CLOSED_PERMANENTLY' WHERE google_place_id = 'archive-closed'");

    // Replays the migration of active_place_view and the ones after it.
    await db.execute('DROP VIEW active_place_view');
    await db.execute('DROP TABLE rate_limits');
    await db.execute('DROP TABLE push_events, update_deliveries, update_dismissals, updates');
    await db.execute('ALTER TABLE push_tokens DROP COLUMN fetch_key_hash, DROP COLUMN social_pushes');
    await db.execute('ALTER TABLE users DROP COLUMN updates_consent_at, DROP COLUMN unsubscribe_token');
    await db.execute('DROP TABLE post_comments');
    await db.execute('DROP TABLE reactions');
    await db.execute('ALTER TABLE users DROP COLUMN push_friend_requests, DROP COLUMN push_reactions');
    await db.execute(
      'ALTER TABLE users DROP COLUMN push_paused_until, DROP COLUMN quiet_hours, DROP COLUMN quiet_days, '
        'DROP COLUMN quiet_start, DROP COLUMN quiet_end, DROP COLUMN time_zone, DROP COLUMN inbox_seen_at');
    await db.execute('DROP FUNCTION in_quiet_hours');
    await db.execute('ALTER TABLE places DROP COLUMN hours_synced_at');
    await db.execute("DELETE FROM schedules WHERE name = 'place_prefetch'");
    await db.execute('ALTER TABLE reviews ADD COLUMN meat text');
    await db.execute('UPDATE reviews SET meat = meats[1]');
    await db.execute('ALTER TABLE reviews DROP COLUMN meats');
    await db.execute("DELETE FROM schedules WHERE name = 'photo_metadata'");
    await db.execute('ALTER TABLE reviews DROP COLUMN halal, DROP COLUMN meat_distribution, DROP COLUMN filling');
    await db.execute('DROP TABLE phone_codes');
    await db.execute('ALTER TABLE users DROP COLUMN phone_key, DROP COLUMN avatar');
    await db.execute('DROP TABLE user_photo_reports, user_photos');
    final activeViewVersion = migrations.indexWhere((steps) => steps.any((sql) => sql.startsWith('CREATE VIEW active_place_view'))) + 1;
    await db.execute(Sql.named('DELETE FROM schema_migrations WHERE version >= @version'), parameters: {'version': activeViewVersion});
    await migrate(db);
    await migrate(db);

    Future<List<PlaceDto>> placesAt(String path) async {
      final (status, body) = await call('GET', path, token: owner);
      expect(status, 200, reason: path);
      return [for (final p in body as List) PlaceDto.fromJson(p as Map<String, dynamic>)];
    }

    const bounds = '/places?minLat=48.99&minLon=10.99&maxLat=49.01&maxLon=11.01';
    const active = ['archive-open', 'archive-temporary', 'archive-unknown'];
    for (final path in [bounds, '/places/top?lat=49&lon=11', '/places/trending?lat=49&lon=11&limit=1']) {
      final list = await placesAt(path);
      expect(list, isNotEmpty);
      expect(list.every((p) => active.contains(p.placeId)), isTrue, reason: path);
    }
    expect((await placesAt(bounds)).map((p) => p.placeId), unorderedEquals(active));
    final synced = await placesAt('$bounds&includeClosed=true');
    expect(synced.where((p) => p.isClosed).map((p) => p.placeId), unorderedEquals(['archive-closed', 'archive-unrated']));

    final (_, newBody) = await call('GET', '/places/new?lat=49&lon=11');
    expect(NewPlacesDto.fromJson(newBody as Map<String, dynamic>).opened.map((p) => p.placeId), unorderedEquals(active));
    final (_, rankBody) = await call('GET', '/ranking?lat=49&lon=11&city=Archivstadt', token: owner);
    expect(RankingDto.fromJson(rankBody as Map<String, dynamic>).entries.map((e) => e.place.placeId), unorderedEquals(active));
    final (_, cities) = await call('GET', '/cities', token: owner);
    expect([for (final c in cities as List) c['name']], isNot(contains('Archivort')));

    expect((await placesAt('/me/places')).map((p) => p.placeId), contains('archive-closed'));
    final (_, detail) = await call('GET', '/places/archive-closed', token: owner);
    expect((detail['isClosed'], detail['reviewCount']), (true, 1));
    for (final path in ['/me/reviews', '/me/visits', '/places/archive-closed/reviews']) {
      final (status, body) = await call('GET', path, token: owner);
      expect(status, 200);
      expect([for (final entry in body as List) entry['placeId']], contains('archive-closed'), reason: path);
    }
    final (_, profileBody) = await call('GET', '/users/${user.id}/profile', token: owner);
    final profile = ProfileDto.fromJson(profileBody as Map<String, dynamic>);
    expect(profile.reviews.map((r) => r.placeId), contains('archive-closed'));
    expect(profile.visits!.single.placeId, 'archive-closed');
    final (feedStatus, feedBody) = await call('GET', '/feed?lat=49&lon=11', token: reader);
    expect(feedStatus, 200);
    expect(FeedPage.fromJson(feedBody as Map<String, dynamic>).items.map((i) => i.place.placeId), contains('archive-closed'));

    await db.execute("UPDATE places SET business_status = 'CLOSED_PERMANENTLY' WHERE google_place_id = 'best-1'");
    final awardPage = await handler(Request('GET', Uri.parse('http://localhost/bestenliste/teststadt/2026')));
    expect(awardPage.statusCode, 200);
    expect(await awardPage.readAsString(), contains('Grill 1'));
  });

  test('regression: the next pending news delivery uses an ordered index scan', () async {
    final plan = await db.runTx((tx) async {
      await tx.execute('SET LOCAL enable_seqscan = off');
      await tx.execute('SET LOCAL enable_bitmapscan = off');
      return tx.execute(
        "EXPLAIN SELECT id FROM update_deliveries WHERE status = 'pending' "
        "AND (attempted_at IS NULL OR attempted_at < now() - interval '1 minute') "
        'ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED',
      );
    });
    final steps = plan.map((row) => row.first).join('\n');
    expect(steps, contains('Index Scan using update_deliveries_pending'));
    expect(steps, isNot(contains('Sort')));
  });

  test('news: admins publish a card and a mail for those who opted in', () async {
    final (admin, _) = await signUp('robin@doener.test', 'Robin');
    final (reader, _) = await signUp('leser@example.org', 'Leser');
    final (other, _) = await signUp('andere@example.org', 'Andere');
    final (_, me) = await call('PATCH', '/users/me', body: {'updateMails': true}, token: reader);
    expect(me['updateMails'], isTrue);
    expect((await call('PATCH', '/users/me', body: {'displayName': 'Leserin'}, token: reader)).$2['updateMails'], isTrue,
        reason: 'unchanged when not sent');

    expect((await call('GET', '/admin/updates', token: reader)).$1, 403);
    expect((await call('POST', '/admin/updates', body: {'title': 'Leer', 'features': ['  ']}, token: admin)).$1, 400);
    final (created, draft) = await call('POST', '/admin/updates', body: {'title': 'Neu', 'features': ['Karte']}, token: admin);
    expect(created, 200);
    final id = draft['id'] as String;
    final (edited, body) = await call('PUT', '/admin/updates/$id', body: {'title': 'Neue Karte', 'features': ['Eins', 'Zwei']}, token: admin);
    expect(edited, 200);
    expect(body['features'], ['Eins', 'Zwei']);
    expect((await call('GET', '/updates/current', token: reader)).$1, 204, reason: 'not published yet');

    expect((await call('POST', '/admin/updates/$id/test', token: admin)).$1, 204);
    final test = mailer.sent.last;
    expect((test.to, test.subject), ('robin@doener.test', '[Test] Neu bei Lieblingsdöner: Neue Karte'));
    expect(test.html, contains('Zwei'));

    final (published, update) = await call('POST', '/admin/updates/$id/publish', token: admin);
    expect(published, 200);
    expect((update['publishedAt'] != null, update['pending']), (true, 1), reason: 'only the reader opted in');
    expect((await call('POST', '/admin/updates/$id/publish', token: admin)).$1, 409);
    expect((await call('PUT', '/admin/updates/$id', body: {'title': 'X', 'features': ['Y']}, token: admin)).$1, 409);

    final (shown, card) = await call('GET', '/updates/current', token: other);
    expect((shown, card['title']), (200, 'Neue Karte'));
    expect((await call('POST', '/updates/$id/dismiss', token: other)).$1, 204);
    expect((await call('GET', '/updates/current', token: other)).$1, 204);
    expect((await call('GET', '/updates/current', token: reader)).$1, 200, reason: 'dismissed per account');

    final mails = mailer.sent.length;
    await deliverUpdateMails(deps, pause: Duration.zero);
    expect(mailer.sent.length, mails + 1);
    final mail = mailer.sent.last;
    expect(mail.requestedLogin, isFalse);
    expect((mail.to, mail.subject), ('leser@example.org', 'Neu bei Lieblingsdöner: Neue Karte'));
    expect(mail.headers['List-Unsubscribe-Post'], 'List-Unsubscribe=One-Click');
    final (_, list) = await call('GET', '/admin/updates', token: admin);
    final listed = AdminUpdatesDto.fromJson(list as Map<String, dynamic>);
    expect(listed.subscribers, 1);
    expect([for (final u in listed.updates) if (u.id == id) (u.sent, u.pending)], [(1, 0)]);

    final unsubscribeToken = RegExp(r'abmelden\?token=([0-9a-f-]+)').firstMatch(mail.text)!.group(1)!;
    Future<Response> page(String method, String token) async =>
        await handler(Request(method, Uri.parse('http://localhost/abmelden?token=$token')));
    final confirm = await page('GET', unsubscribeToken);
    expect(await confirm.readAsString(), contains('<form method="post"'));
    expect((await call('GET', '/auth/me', token: reader)).$2['updateMails'], isTrue, reason: 'opening the link changes nothing');
    expect((await page('POST', 'nope')).statusCode, 400);
    final done = await page('POST', unsubscribeToken);
    expect(done.statusCode, 200);
    expect(await done.readAsString(), contains('Abbestellt'));
    expect((await call('GET', '/auth/me', token: reader)).$2['updateMails'], isFalse);

    // Unsubscribed with one click after publishing: skipped.
    await call('PATCH', '/users/me', body: {'updateMails': true}, token: reader);
    final (_, second) = await call('POST', '/admin/updates', body: {'title': 'Noch was', 'features': ['Drei']}, token: admin);
    await call('POST', '/admin/updates/${second['id']}/publish', token: admin);
    expect((await call('POST', '/updates/unsubscribe?token=$unsubscribeToken')).$1, 204);
    await deliverUpdateMails(deps, pause: Duration.zero);
    expect(mailer.sent.length, mails + 1);
    final skipped = await db.execute(Sql.named('SELECT status FROM update_deliveries WHERE update_id = @id:uuid'), parameters: {'id': second['id']});
    expect(skipped.single.single, 'skipped');
  });
  group('contacts by phone number', () {
    String lastSmsCode() => RegExp(r'Lieblingsdöner: (\d{6})').firstMatch(sms.sent.last.text)!.group(1)!;

    Future<void> confirm(String token, String phone) async {
      expect((await call('POST', '/me/phone', body: {'phone': phone}, token: token, phones: true)).$1, 204);
      expect(sms.sent.last.to, phone);
      final (status, account) =
          await call('POST', '/me/phone/verify', body: {'phone': phone, 'code': lastSmsCode()}, token: token, phones: true);
      expect(status, 200);
      expect(account['discoverable'], isTrue);
    }

    /// What the app does: blind, let the server evaluate, unblind, look up the tags and open the boxes.
    Future<List<Map<String, dynamic>>> search(String token, List<String> numbers) async {
      final client = OprfClient();
      final blinded = [for (final n in numbers) client.blind(utf8.encode(n))];
      final (status, answer) = await call('POST', '/discover/evaluate',
          body: {'blinded': [for (final b in blinded) base64Encode(b.element)]}, token: token, phones: true);
      expect(status, 200);
      final evaluated = (answer['evaluated'] as List).cast<String>();
      final (_, directory) = await call('GET', '/discover/directory', token: token, phones: true);
      final boxes = {for (final e in directory['entries'] as List) e['tag']: e['box'] as String};
      return [
        for (var i = 0; i < numbers.length; i++)
          if (client.finalize(blinded[i], base64Decode(evaluated[i])) case final output when boxes[discoverTag(output)] != null)
            openBox(output, boxes[discoverTag(output)]!)!,
      ];
    }

    test('confirmed numbers find each other without the server storing a number', () async {
      final (anna, _) = await signUp('telefon-anna@example.org', 'Telefon-Anna');
      final (ben, benUser) = await signUp('telefon-ben@example.org', 'Telefon-Ben');
      final (cem, cemUser) = await signUp('telefon-cem@example.org', 'Telefon-Cem');

      expect((await call('GET', '/discover/directory', token: anna, phones: true)).$1, 403, reason: 'own number first');
      expect((await call('POST', '/me/phone', body: {'phone': '0151 kaputt'}, token: anna, phones: true)).$1, 400);
      expect((await call('POST', '/me/phone', body: {'phone': '+4915100000001'}, token: anna, phones: true)).$1, 204);
      final code = lastSmsCode();
      final wrong = code == '000000' ? '111111' : '000000';
      expect((await call('POST', '/me/phone/verify', body: {'phone': '+4915100000001', 'code': wrong}, token: anna, phones: true)).$1, 400);
      expect((await call('POST', '/me/phone/verify', body: {'phone': '+4915100000009', 'code': code}, token: anna, phones: true)).$1, 400,
          reason: 'the code counts only for its number');
      expect((await call('POST', '/me/phone/verify', body: {'phone': '+4915100000001', 'code': code}, token: anna, phones: true)).$1, 200);
      await confirm(ben, '+4915100000002');
      await confirm(cem, '+4915100000003');

      final stored = await db.execute("SELECT phone_key FROM users WHERE email LIKE 'telefon-%' ORDER BY email");
      expect(stored.map((r) => r.single as String), everyElement(matches(RegExp(r'^[0-9a-f]{64}$'))));

      final found = await search(anna, ['+4915100000002', '+4915100000003', '+4915100000009', '+4915100000001']);
      expect(found, [
        {'id': benUser.id, 'name': 'Telefon-Ben'},
        {'id': cemUser.id, 'name': 'Telefon-Cem'},
      ]);

      // Blocked people don't find each other.
      expect((await call('PUT', '/me/blocks/${cemUser.id}', token: anna)).$1, 204);
      expect(await search(anna, ['+4915100000002', '+4915100000003']), [
        {'id': benUser.id, 'name': 'Telefon-Ben'},
      ]);
      expect(await search(cem, ['+4915100000001']), isEmpty);

      // A number confirmed again moves to the newer account.
      await confirm(cem, '+4915100000002');
      expect((await call('GET', '/auth/me', token: ben)).$2['discoverable'], isFalse);
      expect(await search(anna, ['+4915100000002']), isEmpty);

      final (removed, account) = await call('DELETE', '/me/phone', token: anna, phones: true);
      expect((removed, account['discoverable']), (200, false));
      expect((await call('GET', '/discover/directory', token: anna, phones: true)).$1, 403);
    });

    test('evaluate refuses invalid points, too many numbers and more than the daily quota', () async {
      final (token, _) = await signUp('telefon-dora@example.org', 'Telefon-Dora');
      await confirm(token, '+4915100000004');
      final element = base64Encode(OprfClient().blind(utf8.encode('+4915100000005')).element);
      Future<int> evaluate(List<String> blinded) async =>
          (await call('POST', '/discover/evaluate', body: {'blinded': blinded}, token: token, phones: true)).$1;
      expect(await evaluate([]), 400);
      expect(await evaluate([base64Encode(Uint8List(33))]), 400);
      expect(await evaluate(['kein base64']), 400);
      expect(await evaluate(List.filled(evaluateChunk + 1, element)), 400);
      expect(await evaluate([element]), 200);

      final (fresh, _) = await signUp('telefon-fritz@example.org', 'Telefon-Fritz');
      await confirm(fresh, '+4915100000006');
      Future<int> evaluateFresh(List<String> blinded) async =>
          (await call('POST', '/discover/evaluate', body: {'blinded': blinded}, token: fresh, phones: true)).$1;
      for (var sent = 0; sent < maxDiscoverNumbersPerDay; sent += evaluateChunk) {
        expect(await evaluateFresh(List.filled(evaluateChunk, element)), 200);
      }
      expect(await evaluateFresh([element]), 429);
    });

    test('SMS per account are limited, and without a sender or key there is no search', () async {
      final (token, _) = await signUp('telefon-emil@example.org', 'Telefon-Emil');
      for (var i = 0; i < 3; i++) {
        expect((await call('POST', '/me/phone', body: {'phone': '+491510000001$i'}, token: token, phones: true)).$1, 204);
      }
      expect((await call('POST', '/me/phone', body: {'phone': '+4915100000019'}, token: token, phones: true)).$1, 429);
      expect((await call('POST', '/me/phone', body: {'phone': '+4915100000020'}, token: token)).$1, 503);
      expect((await call('GET', '/auth/me', token: token)).$2['discoverable'], isFalse);
    });
  });
}
