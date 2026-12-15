import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:doener_app/src/core/app_data.dart';
import 'package:doener_app/src/core/location.dart';
import 'package:doener_app/src/core/session.dart';
import 'package:doener_app/src/features/map/place_search_sheet.dart';
import 'package:doener_models/doener_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:sembast/sembast_memory.dart';

const _place = PlaceDto(placeId: 'p1', name: 'Kebap Haus', latitude: 48, longitude: 7.85);
const _user = AccountDto(id: 'u1', displayName: 'Robin');

/// Server stand-in: [mode] decides how write requests are answered.
class FakeServer {
  String mode = 'ok';
  final requests = <String>[];
  Map<String, dynamic>? lastBody;
  List<PlaceDto> areaPlaces = [];
  List<PlaceDto> searchPlaces = [];

  http.Response _json(Object body, [int status = 200]) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path.replaceFirst('/api/v1', '');
    requests.add('${request.method} $path');
    if (path == '/auth/verify') return _json(AuthResponse(token: 't', user: _user, isNewUser: false).toJson());
    if (path.startsWith('/me/')) return _json([]);
    if (path == '/places/search') return _json([for (final p in searchPlaces) p.toJson()]);
    if (path == '/places') {
      return _json([
        for (final p in areaPlaces)
          if (!p.isClosed || request.url.queryParameters['includeClosed'] == 'true') p.toJson(),
      ]);
    }
    if (mode == 'offline') throw http.ClientException('offline');
    if (mode == '401') return _json({'error': 'Sitzung abgelaufen'}, 401);
    if (mode == '400') return _json({'error': 'Ungültig'}, 400);
    if (mode == '426') return _json({'error': 'Bitte aktualisieren', 'url': 'https://example.org'}, 426);

    final body = lastBody = jsonDecode(request.body) as Map<String, dynamic>;
    final now = DateTime.now().toUtc();
    if (path.endsWith('/visits')) {
      return _json(VisitDto(
        id: body['id'] as String,
        userId: _user.id,
        userName: _user.displayName,
        placeId: _place.placeId,
        placeName: _place.name,
        visitedAt: DateTime.parse(body['visitedAt'] as String),
        foodType: body['foodType'] as String?,
      ).toJson(), 201);
    }
    return _json(ReviewDto(
      id: 'r1',
      userId: _user.id,
      userName: _user.displayName,
      placeId: _place.placeId,
      placeName: _place.name,
      ratings: UpsertReviewRequest.fromJson(body).ratings,
      photoId: body['photoBase64'] == null ? null : 'ph1',
      createdAt: now,
      updatedAt: now,
    ).toJson());
  }
}

class CountingVisits extends ListBase<LocalVisit> {
  final List<LocalVisit> rows;
  int reads = 0;
  CountingVisits(this.rows);
  @override
  int get length => rows.length;
  @override
  set length(int value) => throw UnsupportedError('read only');
  @override
  LocalVisit operator [](int index) {
    reads++;
    return rows[index];
  }

  @override
  void operator []=(int index, LocalVisit value) =>
      throw UnsupportedError('read only');
}

void main() {
  late FakeServer server;
  late Database db;
  late Session session;
  late AppData data;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    server = FakeServer();
    db = await newDatabaseFactoryMemory().openDatabase('test.db');
    session = Session(db, httpClient: MockClient(server.handle));
    await session.load();
    data = AppData(db, session);
    await data.load();
    await session.verify(const VerifyRequest(email: 'r@example.org', code: '123456'));
    await data.onSignedIn(_user.id);
  });

  Future<void> pumpSearch(WidgetTester tester) => tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: data),
          ChangeNotifierProvider(create: (_) => LocationService()),
        ],
        child: const MaterialApp(home: Scaffold(body: PlaceSearchSheet())),
      ));

  test('regression: grouping visits for all shops reads history only once', () {
    for (final n in [64, 256, 1024]) {
      final visits = CountingVisits([
        for (var i = 0; i < n; i++)
          LocalVisit(
            VisitDto(
              id: '$i',
              userId: 'u1',
              userName: 'Robin',
              placeId: 'p${i ~/ 2}',
              placeName: 'Shop ${i ~/ 2}',
              visitedAt: DateTime.utc(2026).subtract(Duration(minutes: i)),
            ),
            pending: i.isEven,
          ),
      ]);
      data.visits = visits;
      final ids = {...visits.map((v) => v.dto.placeId)};
      final expected = {for (final id in ids) id: data.visitsAt(id)};
      final before = visits.reads;
      visits.reads = 0;
      final grouped = data.visitsByPlace;
      expect(grouped, expected);
      expect(grouped.keys.toList(), ids.toList());
      expect(visits.reads, n);
      debugPrint(
        'visit grouping n=$n history reads $before -> ${visits.reads}; identical groups and order',
      );
      data.visits = [visits.last];
      expect(data.visitsByPlace, {
        visits.last.dto.placeId: [visits.last],
      });
    }
    data.visits = [];
    expect(data.visitsByPlace, isEmpty);
  });

  test('offline check-ins wait in the queue and sync later', () async {
    server.mode = 'offline';
    await data.checkIn(_place, foodType: 'yufka');
    await data.sync();
    expect(data.pendingCount, 1);
    expect(data.visits.single.pending, isTrue);
    expect(data.lastSyncError, isNotNull);

    server.mode = 'ok';
    await data.sync();
    expect(data.pendingCount, 0);
    expect(data.visits.single.pending, isFalse);
    expect(data.visits.single.dto.foodType, 'yufka');
  });

  test('an expired session keeps queued entries', () async {
    server.mode = '401';
    await data.checkIn(_place);
    await data.sync();
    expect(session.isLoggedIn, isFalse);
    expect(session.expired, isTrue);
    expect(data.pendingCount, 1);

    server.mode = 'ok';
    await session.verify(const VerifyRequest(email: 'r@example.org', code: '123456'));
    await data.onSignedIn(_user.id);
    expect(data.pendingCount, 0, reason: 'same account — queue is sent after re-login');
  });

  test('only the latest review edit is queued; rejected ones are dropped', () async {
    server.mode = 'offline';
    await data.saveReview(_place, const UpsertReviewRequest(ratings: {RatingItem.sauce: 3}));
    await data.saveReview(_place, const UpsertReviewRequest(ratings: {RatingItem.sauce: 5, RatingItem.falafel: 4}));
    await data.sync();
    expect(data.pendingCount, 1);
    expect(data.reviews['p1']!.dto.ratings, {RatingItem.sauce: 5, RatingItem.falafel: 4});
    expect(data.reviews['p1']!.dto.rating, 5, reason: 'the Döner score is derived right away');

    server.mode = '400';
    await data.sync();
    expect(data.pendingCount, 0);
    expect(data.reviews, isEmpty);
    expect(data.lastSyncError, contains('verworfen'));
  });

  test('regression: an outdated build keeps queued entries until updated', () async {
    server.mode = '426';
    await data.checkIn(_place);
    await data.sync();
    expect(data.pendingCount, 1);
    expect(data.visits.single.pending, isTrue);
  });

  test('a review photo waits with the review, also across a restart', () async {
    server.mode = 'offline';
    final photo = Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0, 1]);
    await data.checkIn(_place);
    await data.saveReview(_place, UpsertReviewRequest(ratings: const {RatingItem.sauce: 4}, photoBase64: base64.encode(photo)));
    expect(data.reviews['p1']!.dto.onSite, isTrue, reason: 'checked in here');

    final restarted = AppData(db, session);
    await restarted.load();
    expect(restarted.reviews['p1']!.photo, photo);

    server.mode = 'ok';
    await restarted.sync();
    expect(server.lastBody?['photoBase64'], base64.encode(photo));
    expect(restarted.reviews['p1']!.photo, isNull, reason: 'uploaded');
    expect(restarted.reviews['p1']!.dto.photoId, 'ph1');
  });

  test('half an hour after a check-in, the place is to review until it gets one', () async {
    server.mode = 'offline'; // the fake server only knows p1
    await data.checkIn(_place);
    final later = DateTime.now().add(const Duration(minutes: 31));
    expect(data.toReview(DateTime.now()), isEmpty, reason: 'still eating');
    expect(data.toReview(later).map((v) => v.dto.placeId), ['p1']);
    expect(data.toReview(DateTime.now().add(const Duration(days: 15))), isEmpty, reason: 'too long ago');

    const other = PlaceDto(placeId: 'p2', name: 'Zweiter', latitude: 48.001, longitude: 7.85);
    await data.checkIn(other);
    await data.checkIn(_place);
    expect(data.toReview(later).map((v) => v.dto.placeId), ['p1', 'p2'], reason: 'one card per place, latest first');

    await data.dismissToReview(data.toReview(later).first);
    final restarted = AppData(db, session);
    await restarted.load();
    expect(restarted.toReview(later).map((v) => v.dto.placeId), ['p2'], reason: 'closed stays closed');

    await data.checkIn(_place);
    expect(data.toReview(later).map((v) => v.dto.placeId), ['p1', 'p2'], reason: 'a new check-in asks again');
    await data.saveReview(_place, const UpsertReviewRequest(ratings: {RatingItem.sauce: 4}));
    expect(data.toReview(later).map((v) => v.dto.placeId), ['p2']);
  });

  test('a review asked for by link waits for the next start until taken', () async {
    await data.requestReview('p1');
    final restarted = AppData(db, session);
    await restarted.load();
    expect(restarted.reviewRequest.value, 'p1');
    expect(await restarted.takeReviewRequest(), 'p1');
    expect(await restarted.takeReviewRequest(), isNull);
    final again = AppData(db, session);
    await again.load();
    expect(again.reviewRequest.value, isNull);
  });

  test('places within the check-in radius, nearest first', () async {
    data.places['p1'] = _place;
    data.places['near'] = const PlaceDto(placeId: 'near', name: 'Nebenan', latitude: 48.0005, longitude: 7.85);
    data.places['far'] = const PlaceDto(placeId: 'far', name: 'Weit weg', latitude: 48.01, longitude: 7.85);
    expect(data.placesWithin(48.0001, 7.85, 150).map((p) => p.placeId), ['p1', 'near']);
  });

  test('a refreshed closure stays in history but leaves discovery, also after restart', () async {
    const closed = PlaceDto(placeId: 'p2', name: 'Kebap Closed', latitude: 48, longitude: 7.85, isClosed: true);
    data.places.addAll({'p1': _place, 'p2': const PlaceDto(placeId: 'p2', name: 'Kebap Closed', latitude: 48, longitude: 7.85)});
    server.areaPlaces = [_place, closed];
    await data.loadArea(south: 47.99, west: 7.84, north: 48.01, east: 7.86);
    expect(data.places['p2']!.isClosed, isTrue);
    expect(data.activePlaces.map((p) => p.placeId), ['p1']);
    expect(data.placesWithin(48, 7.85, 150).map((p) => p.placeId), ['p1']);
    await db.transaction((_) async {});

    final restarted = AppData(db, session);
    await restarted.load();
    expect((await restarted.place('p2')).isClosed, isTrue);
    expect(restarted.activePlaces.map((p) => p.placeId), ['p1']);
  });

  testWidgets('search hides closed places kept in the cache', (tester) async {
    data.places.addAll({
      'p1': _place,
      'p2': const PlaceDto(placeId: 'p2', name: 'Kebap Closed', latitude: 48, longitude: 7.85, isClosed: true),
    });
    await pumpSearch(tester);
    await tester.enterText(find.byType(TextField), 'Kebap');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('Kebap Haus'), findsOneWidget);
    expect(find.text('Kebap Closed'), findsNothing);
  });

  testWidgets('regression: shop search drops matches by city or combined name and city', (tester) async {
    data.places.addAll({
      'p1': _place,
      'p2': const PlaceDto(placeId: 'p2', name: 'Kebap Grill', latitude: 52.5, longitude: 13.4, city: 'Berlin'),
    });
    await pumpSearch(tester);
    for (final query in ['Berlin', 'KEBAP  ber', 'ber kebap']) {
      await tester.enterText(find.byType(TextField), query);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(find.text('Kebap Grill'), findsOneWidget);
      expect(find.text('Kebap Haus'), findsNothing);
    }
  });

  testWidgets('search finds shops only the server knows', (tester) async {
    server.searchPlaces = [const PlaceDto(placeId: 'p3', name: 'Izmir Grill', latitude: 52.5, longitude: 13.4, city: 'Berlin')];
    await pumpSearch(tester);
    await tester.enterText(find.byType(TextField), 'izmir');
    await tester.pump();
    expect(find.text('Izmir Grill'), findsNothing);

    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(server.requests, contains('GET /places/search'));
    expect(find.text('Izmir Grill'), findsOneWidget);
    expect(data.places['p3']?.city, 'Berlin', reason: 'cached like any other place');
  });

  test('logging in as someone else clears the previous account data', () async {
    server.mode = 'offline';
    await data.checkIn(_place);
    await data.onSignedIn('someone-else');
    expect(data.visits, isEmpty);
    expect(data.pendingCount, 0);
  });
}
