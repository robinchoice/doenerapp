import 'dart:async';
import 'dart:convert';

import 'package:doener_app/src/core/app_data.dart';
import 'package:doener_app/src/core/location.dart';
import 'package:doener_app/src/core/session.dart';
import 'package:doener_app/src/features/inbox/inbox.dart';
import 'package:doener_app/src/features/news/news.dart';
import 'package:doener_app/src/features/place/check_in_sheet.dart';
import 'package:doener_app/src/features/ranking/ranking_screen.dart';
import 'package:doener_app/src/features/settings/quiet_hours.dart';
import 'package:doener_app/src/features/social/friends.dart';
import 'package:doener_app/src/features/start/start_screen.dart';
import 'package:doener_app/src/features/profile/profile_screen.dart';
import 'package:doener_app/src/features/settings/settings_screen.dart';
import 'package:doener_app/src/ui/widgets.dart';
import 'package:doener_models/doener_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:provider/provider.dart';
import 'package:sembast/sembast_memory.dart';

const _me = AccountDto(id: 'u1', displayName: 'Robin');
const _tom = UserDto(id: 'u2', displayName: 'Tom');
const _ina = UserDto(id: 'u3', displayName: 'Ina');
const _rated = PlaceDto(placeId: 'p1', name: 'Kebap Haus', latitude: 48, longitude: 7.85, avgRating: 4.5, reviewCount: 4);
const _unrated = PlaceDto(placeId: 'p2', name: 'Neuer Laden', latitude: 48.001, longitude: 7.85);
const _meatOnly = PlaceDto(placeId: 'p3', name: 'Fleischerei Grill', latitude: 48.002, longitude: 7.85, veganOptions: false);

class FakeServer {
  final saveDraft = Completer<void>();
  final requests = <Uri>[];
  final settings = <Map<String, dynamic>>[];

  Iterable<Uri> calls(String path) => requests.where((u) => u.path == '/api/v1$path');

  Future<http.Response> handle(http.Request request) async {
    requests.add(request.url);
    http.Response json(Object body) => http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json'});
    final now = DateTime.now().toUtc();
    final path = request.url.path.replaceFirst('/api/v1', '');
    if (path == '/admin/updates') {
      await saveDraft.future;
      return json(const UpdateDto(id: 'n1', title: 'Neu', features: ['Karte']).toJson());
    }
    if (path.endsWith('/visits')) {
      final body = CreateVisitRequest.fromJson(jsonDecode(request.body) as Map<String, dynamic>);
      return json(VisitDto(
        id: body.id,
        userId: _me.id,
        userName: _me.displayName,
        placeId: request.url.pathSegments[3],
        placeName: 'Laden',
        visitedAt: body.visitedAt,
        foodType: body.foodType,
      ).toJson());
    }
    if (path == '/users/me') settings.add(jsonDecode(request.body) as Map<String, dynamic>);
    return switch (path) {
      '/auth/verify' => json(const AuthResponse(token: 't', user: _me, isNewUser: false).toJson()),
      '/users/me' => json(AccountDto(
          id: _me.id,
          displayName: _me.displayName,
          diet: Diet.values.byName((jsonDecode(request.body) as Map<String, dynamic>)['diet'] as String? ?? 'all'),
          updateMails: (jsonDecode(request.body) as Map<String, dynamic>)['updateMails'] as bool? ?? false,
        ).toJson()),
      '/me/inbox' => json(InboxDto(seenAt: now.subtract(const Duration(hours: 1)), items: [
          InboxItemDto(type: 'friend_visit', id: 'v1', timestamp: now, title: 'Tom hat bei Kebap Haus eingecheckt', placeId: 'p1', userId: 'u2', userName: 'Tom'),
          InboxItemDto(type: 'news', id: 'n1', timestamp: now.subtract(const Duration(days: 2)), title: 'Neu bei Lieblingsdöner', body: 'Die Glocke'),
        ]).toJson()),
      '/updates/current' => json(const UpdateDto(id: 'n1', title: 'Neuigkeiten in der App', features: ['Eine Karte auf Start']).toJson()),
      '/places/new' => json(NewPlacesDto(
          opened: [PlaceDto(placeId: 'p4', name: 'Anatolia Grill', latitude: 48, longitude: 7.86, city: 'Freiburg', openedOn: DateTime(2026, 10, 2))],
          upcoming: const [PlaceDto(placeId: 'p5', name: 'Grillhaus Dreisam', latitude: 48, longitude: 7.87, opensOn: '2026-10-15')],
        ).toJson()),
      '/places/top' => json([_rated.toJson(), _unrated.toJson()]),
      '/feed' => json(FeedPage(hasMore: false, items: [
          FeedItem(id: 'v1', type: FeedItemType.visit, user: _tom, place: _rated, timestamp: now, fromFriend: true, foodType: 'yufka'),
          FeedItem(id: 'r1', type: FeedItemType.review, user: _ina, place: _rated, timestamp: now, fromFriend: false, ratings: const {RatingItem.sauce: 4}),
        ]).toJson()),
      '/ranking' => json(RankingDto(
          city: 'Freiburg im Breisgau',
          by: RankBy.parse(request.url.queryParameters['by']!)!,
          entries: [
            RankingEntryDto(place: _rated, average: 4.5, count: 4, friends: [FriendRatingDto(user: _tom, rating: 5)]),
            const RankingEntryDto(place: _meatOnly, average: 3.5, count: 2),
          ],
          bestOf: request.url.queryParameters['by'] == 'vegan'
              ? null
              : const BestOfDto(year: 2026, city: 'Freiburg im Breisgau', category: BestOfCategory.overall, path: '/bestenliste/freiburg-im-breisgau/2026', entries: [
                  BestOfEntryDto(rank: 1, placeId: 'b1', name: 'Bosporus Grill'),
                  BestOfEntryDto(rank: 2, placeId: 'b2', name: 'Mardin Döner'),
                  BestOfEntryDto(rank: 3, placeId: 'b3', name: 'Yufka-Ecke'),
                ]),
        ).toJson()),
      _ => json([]),
    };
  }
}

/// [child] with a signed-in session and the app's providers.
Future<FakeServer> _pump(WidgetTester tester, Widget child, {LatLng? position}) async {
  tester.view.physicalSize = const Size(1170, 6000);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);

  FlutterSecureStorage.setMockInitialValues({});
  final server = FakeServer();
  final (db, session) = (await tester.runAsync(() async {
    final db = await newDatabaseFactoryMemory().openDatabase('start.db');
    final session = Session(db, httpClient: MockClient(server.handle));
    await session.load();
    await session.verify(const VerifyRequest(email: 'r@example.org', code: '123456'));
    return (db, session);
  }))!;

  await tester.pumpWidget(MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: session),
      ChangeNotifierProvider(create: (_) => AppData(db, session)),
      ChangeNotifierProvider(create: (_) => LocationService()..position = position),
      ChangeNotifierProvider(create: (_) => Friends(session)),
    ],
    child: MaterialApp(home: child),
  ));
  await tester.pumpAndSettle();
  return server;
}

void main() {
  setUpAll(() => initializeDateFormatting('de'));

  testWidgets('regression: start stays bounded and keeps its filter across window resizing', (tester) async {
    final server = await _pump(tester, StartScreen(onCheckIn: () {}, onOpenMap: () {}, onOpenRanking: () {}));
    await tester.ensureVisible(find.text('Nur Kontakte'));
    await tester.tap(find.text('Nur Kontakte'));
    await tester.pumpAndSettle();
    final calls = server.calls('/feed').length;
    for (final size in [const Size(1200, 900), const Size(390, 700), const Size(900, 390)]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.padding = const FakeViewPadding(left: 30, right: 20, bottom: 24);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byType(RefreshIndicator)).width, lessThanOrEqualTo(720));
      tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.widgetWithText(FilterChip, 'Nur Kontakte'), 150, scrollable: find.byType(Scrollable).first);
      expect(tester.widget<FilterChip>(find.widgetWithText(FilterChip, 'Nur Kontakte')).selected, isTrue);
      expect(server.calls('/feed').length, calls);
    }
  });

  testWidgets('regression: profile stays inside safe areas and readable width after resizing', (tester) async {
    await _pump(tester, const ProfileScreen());
    for (final size in [const Size(1200, 900), const Size(320, 700), const Size(900, 390)]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.padding = const FakeViewPadding(left: 30, right: 20, bottom: 24);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final rect = tester.getRect(find.byType(RefreshIndicator));
      expect(rect.width, lessThanOrEqualTo(720));
      expect(rect.left, greaterThanOrEqualTo(30));
      expect(rect.right, lessThanOrEqualTo(size.width - 20));
    }
  });

  testWidgets('regression: feedback keeps its draft and send action when resized with keyboard', (tester) async {
    await _pump(
      tester,
      Builder(
        builder: (context) => Scaffold(
          body: TextButton(onPressed: () => showAppSheet(context, (_) => const FeedbackSheet()), child: const Text('Open feedback')),
        ),
      ),
    );
    await tester.tap(find.text('Open feedback'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Feedback draft survives resizing');
    for (final size in [const Size(1200, 900), const Size(390, 700), const Size(900, 390)]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.padding = const FakeViewPadding(left: 30, right: 20, bottom: 24);
      tester.view.viewInsets = const FakeViewPadding(bottom: 160);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'Feedback draft survives resizing');
      final send = tester.getRect(find.widgetWithText(FilledButton, 'Senden'));
      expect(send.bottom, lessThanOrEqualTo(size.height - 160));
      expect(send.left, greaterThanOrEqualTo(30));
      expect(send.right, lessThanOrEqualTo(size.width - 20));
    }
  });

  testWidgets('start shows the best places around, marks friends and helps newcomers', (tester) async {
    var rankingOpened = false;
    final server = await _pump(tester, StartScreen(onCheckIn: () {}, onOpenMap: () {}, onOpenRanking: () => rankingOpened = true), position: const LatLng(48, 7.85));

    expect(find.text('Kebap Haus'), findsWidgets);
    expect(find.text('noch unbewertet'), findsOneWidget);
    expect(find.text('Bewerte deinen Stammladen'), findsOneWidget);
    expect(find.text('Finde deine Kontakte'), findsOneWidget);
    expect(find.text('Dönerneuling · Checked in at', findRichText: true), findsOneWidget, reason: 'the tier leads the line');
    expect(find.text('Dönerneuling · Reviewed', findRichText: true), findsOneWidget);
    expect(find.byIcon(Icons.group), findsOneWidget, reason: 'only Tom is a friend');
    expect(find.text('🎉 Neu in Freiburg'), findsOneWidget);
    expect(find.text('Anatolia Grill hat am 2. Oktober aufgemacht'), findsOneWidget);
    expect(find.text('🗓️ Bald: Grillhaus Dreisam. Laut Google am 15. Oktober'), findsOneWidget);
    expect(server.calls('/feed').single.queryParameters['lat'], '48.0');

    await tester.tap(find.text('Nur Kontakte'));
    await tester.pumpAndSettle();
    expect(server.calls('/feed').last.queryParameters.containsKey('lat'), isFalse);

    await tester.ensureVisible(find.text('Ganze Rangliste'));
    await tester.tap(find.text('Ganze Rangliste'));
    expect(rankingOpened, isTrue);
  });

  testWidgets('news show as a card that offers the mail and goes away when dismissed', (tester) async {
    final server = await _pump(tester, StartScreen(onCheckIn: () {}, onOpenMap: () {}, onOpenRanking: () {}), position: const LatLng(48, 7.85));

    expect(find.text('Neuigkeiten in der App'), findsOneWidget);
    expect(find.text('Eine Karte auf Start'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('Auch per Mail bekommen'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('Kommt auch per Mail'), findsOneWidget);
    expect(server.calls('/users/me'), isNotEmpty);

    await tester.runAsync(() async {
      await tester.tap(find.text('Ausblenden'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('Neuigkeiten in der App'), findsNothing);
    expect(server.calls('/updates/n1/dismiss'), hasLength(1));
  });

  testWidgets('regression: saving news blocks edits and overlapping actions until the response', (tester) async {
    final server = await _pump(tester, const NewsEditor(subscribers: 2));
    final fields = find.byType(TextField);
    final channels = find.byType(CheckboxListTile);
    await tester.enterText(fields.first, 'Neu');
    await tester.enterText(fields.last, 'Karte');
    await tester.tap(find.text('Speichern'));
    await tester.tap(find.text('Testmail an mich'));
    await tester.pump();

    expect(server.calls('/admin/updates'), hasLength(1));
    expect(tester.widgetList<TextField>(fields).map((field) => field.enabled), [false, false]);
    expect(tester.widgetList<CheckboxListTile>(channels).map((tile) => tile.onChanged), [null, null]);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);

    server.saveDraft.complete();
    await tester.pumpAndSettle();
    expect(find.text('Entwurf gespeichert.'), findsOneWidget);
    expect(tester.widgetList<TextField>(fields).map((field) => field.enabled), [true, true]);
    expect(tester.widgetList<CheckboxListTile>(channels).map((tile) => tile.onChanged), everyElement(isNotNull));
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNotNull);
  });

  testWidgets('the bell shows what is new, marks it seen and offers less of it', (tester) async {
    final server = await _pump(tester, StartScreen(onCheckIn: () {}, onOpenMap: () {}, onOpenRanking: () {}), position: const LatLng(48, 7.85));
    expect(find.descendant(of: find.byType(InboxButton), matching: find.text('1')), findsOneWidget, reason: 'one since last time');

    await tester.runAsync(() async {
      await tester.tap(find.byType(InboxButton));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('Tom hat bei Kebap Haus eingecheckt'), findsOneWidget);
    expect(find.text('Neu bei Lieblingsdöner'), findsOneWidget);
    expect(server.calls('/me/inbox/seen'), hasLength(1));

    await tester.tap(find.byTooltip('Weniger davon'));
    await tester.pumpAndSettle();
    expect(find.text('Tom stummschalten'), findsOneWidget);
    expect(find.text('Keine neuen Läden mehr'), findsNothing);
    await tester.runAsync(() async {
      await tester.tap(find.text('Übernehmen'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(server.calls('/me/mutes/u2'), hasLength(1));
    expect(find.text('Tom ist stumm. Rückgängig unter Kontakte.'), findsOneWidget);
  });

  testWidgets('quiet hours: days and the summary in the settings', (tester) async {
    final server = await _pump(tester, const QuietHoursScreen());
    expect(quietHoursText(const AccountDto(id: 'u1', displayName: 'Robin')), 'Jeden Tag 22–8 Uhr');
    expect(quietHoursText(const AccountDto(id: 'u1', displayName: 'Robin', quietDays: 31, quietStart: 1350)), 'Mo–Fr 22:30–8:00 Uhr');
    expect(quietHoursText(const AccountDto(id: 'u1', displayName: 'Robin', quietHours: false)), 'Aus');
    expect(find.text('22:00 Uhr'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.text('Sa'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(server.settings.last, {'quietDays': 127 ^ 32});
  });

  testWidgets('ranking shows the city, the friends per place and switches dimensions', (tester) async {
    final server = await _pump(tester, const RankingScreen(), position: const LatLng(48, 7.85));

    expect(find.text('Ranking Freiburg im Breisgau'), findsOneWidget);
    expect(find.text('Tom 5'), findsOneWidget);
    expect(find.text('4,5'), findsOneWidget);
    expect(server.calls('/ranking').single.queryParameters['by'], 'overall');
    expect(find.text('Die besten Döner in Freiburg im Breisgau 2026'), findsOneWidget);
    expect(find.text('Mardin Döner'), findsOneWidget);

    await tester.tap(find.text('Preis-Leistung'));
    await tester.pumpAndSettle();
    expect(server.calls('/ranking').last.queryParameters['by'], 'value');
    expect(find.textContaining('Note pro Euro'), findsOneWidget);

    await tester.ensureVisible(find.text('Soße'));
    await tester.tap(find.text('Soße'));
    await tester.pumpAndSettle();
    expect(server.calls('/ranking').last.queryParameters['by'], 'sauce');
    expect(find.text('Fleischerei Grill'), findsOneWidget);

    await tester.tap(find.text('Halal'));
    await tester.pumpAndSettle();
    expect(server.calls('/ranking').last.queryParameters, allOf(containsPair('by', 'sauce'), containsPair('halal', 'true')));
  });

  testWidgets('vegans rank by vegan food and miss the places without any', (tester) async {
    final server = await _pump(tester, const RankingScreen(), position: const LatLng(48, 7.85));
    final session = tester.element(find.byType(RankingScreen)).read<Session>();
    await tester.runAsync(() => session.updateSettings(const UpdateMeRequest(diet: Diet.vegan)));
    await tester.pumpAndSettle();

    expect(server.calls('/ranking').last.queryParameters['by'], 'vegan');
    expect(find.text('Vegan-Ranking Freiburg im Breisgau'), findsOneWidget);
    expect(find.text('Fleisch'), findsNothing);
    expect(find.text('Kebap Haus'), findsOneWidget);
    expect(find.text('Fleischerei Grill'), findsNothing, reason: 'people found nothing vegan there');
    expect(find.textContaining('Am 1. Januar erscheint die Bestenliste'), findsOneWidget, reason: 'no vegan list yet');
  });

  testWidgets('check-in lets the user pick between shops next to each other', (tester) async {
    final server = await _pump(
      tester,
      Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => showAppSheet(context, (_) => const CheckInSheet(places: [_rated, _unrated])),
              child: const Text('Öffnen'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Öffnen'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing, reason: 'check-ins come without a comment');

    await tester.tap(find.text('Neuer Laden'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.check));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(server.calls('/places/p2/visits'), hasLength(1));
    expect(find.text('Einchecken'), findsNothing, reason: 'the sheet closes');
  });

  testWidgets('closing the check-in sheet during the confetti keeps the screen behind it', (tester) async {
    await _pump(
      tester,
      Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => showAppSheet(context, (_) => const CheckInSheet(places: [_rated])),
              child: const Text('Öffnen'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Öffnen'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.check));
    await tester.pump(const Duration(milliseconds: 1500));
    await tester.tap(find.byTooltip('Schließen'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(find.text('Öffnen'), findsOneWidget);
  });
}
