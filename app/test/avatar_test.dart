import 'dart:convert';

import 'package:doener_app/src/core/session.dart';
import 'package:doener_app/src/features/profile/avatar_sheet.dart';
import 'package:doener_app/src/features/social/moderation.dart';
import 'package:doener_app/src/ui/avatar.dart';
import 'package:doener_models/doener_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:sembast/sembast_memory.dart' hide Finder;

const _me = AccountDto(id: 'me', displayName: 'Robin', avatar: Avatar.doener, photoId: 'p1');

Future<Session> _pump(WidgetTester tester, Widget child, Future<http.Response> Function(http.Request) handle) async {
  final session = (await tester.runAsync(() async =>
      Session(await newDatabaseFactoryMemory().openDatabase('avatar.db'), httpClient: MockClient(handle))..user = _me))!;
  await tester.pumpWidget(ChangeNotifierProvider.value(value: session, child: MaterialApp(home: Scaffold(body: child))));
  await tester.pumpAndSettle();
  return session;
}

/// Taps [finder] and lets the request and the local database finish.
Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await tester.pumpAndSettle();
}

Finder _choice(Avatar avatar) => find.bySemanticsLabel(avatar.label);

void main() {
  testWidgets('every picture of the collection is part of the app', (tester) async {
    for (final avatar in Avatar.values) {
      expect(await rootBundle.loadString('assets/avatars/${avatar.name}.svg'), startsWith('<svg'));
    }
  });

  testWidgets('picking an icon replaces the own photo, a refusal takes it back', (tester) async {
    final sent = <Object?>[];
    var refuse = false;
    final session = await _pump(tester, const AvatarSheet(), (request) async {
      sent.add(jsonDecode(request.body));
      if (refuse) return http.Response(jsonEncode({'error': 'Interner Fehler'}), 500);
      return http.Response(jsonEncode(const AccountDto(id: 'me', displayName: 'Robin', avatar: Avatar.chili).toJson()), 200,
          headers: {'content-type': 'application/json; charset=utf-8'});
    });

    await _tap(tester, _choice(Avatar.chili));
    expect(sent, [{'avatar': 'chili'}]);
    expect((session.user!.avatar, session.user!.photoId), (Avatar.chili, null));

    refuse = true;
    await _tap(tester, _choice(Avatar.ayran));
    expect(session.user!.avatar, Avatar.chili);
    expect(find.textContaining('Interner Fehler'), findsOneWidget);
  });

  testWidgets('a photo that does not load shows the icon instead', (tester) async {
    await _pump(tester, const AvatarView(UserDto(id: 'u', displayName: 'Tom', avatar: Avatar.spiess, photoId: 'gone')),
        (_) async => http.Response('', 404));
    expect(find.byWidgetPredicate((w) => w is AvatarIcon && w.avatar == Avatar.spiess), findsOneWidget);
  });

  testWidgets('only an own photo can be reported, not an icon', (tester) async {
    Future<void> open(UserDto user) async {
      await _pump(tester, ContentMenu(key: UniqueKey(), user: user, onBlocked: () {}, small: false), (_) async => http.Response('', 204));
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
    }

    await open(const UserDto(id: 'u', displayName: 'Tom'));
    expect(find.text('Profilbild melden'), findsNothing);
    await tester.tapAt(Offset.zero);
    await tester.pumpAndSettle();
    await open(const UserDto(id: 'u', displayName: 'Tom', photoId: 'p2'));
    expect(find.text('Profilbild melden'), findsOneWidget);
  });
}
