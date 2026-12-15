import 'package:doener_app/src/ui/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('regression: dragging to the first fork produces an invalid half point', (tester) async {
    var value = 0.0;
    final changes = <double>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: StatefulBuilder(
            builder: (context, setState) => DoenerRating(
              value: value,
              size: 40,
              onChanged: (v) => setState(() {
                value = v;
                changes.add(v);
              }),
            ),
          ),
        ),
      ),
    ));

    final rect = tester.getRect(find.byType(DoenerRating));
    final cell = rect.width / 5;
    Offset at(double cells) => rect.centerLeft + Offset(cell * cells, 0);
    final gesture = await tester.startGesture(at(0.1));
    await gesture.moveTo(at(2.75));
    await tester.pump();
    expect(value, 3);
    await gesture.moveTo(at(4.9));
    await tester.pump();
    expect(value, 5);
    await gesture.moveTo(at(0.1));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(value, 1);
    expect(changes, [3, 5, 1]);

    await tester.tapAt(at(2.75));
    await tester.pumpAndSettle();
    expect(value, 3);
    expect(changes.last, 3);
    await tester.tapAt(at(0.1));
    await tester.pumpAndSettle();
    expect(value, 1);
  });

  testWidgets('regression: keyboard focus skips the rating and its value is unnamed', (tester) async {
    var value = 0.0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => DoenerRating(
            value: value,
            label: 'Soße',
            onChanged: (v) => setState(() => value = v),
          ),
        ),
      ),
    ));
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    await press(LogicalKeyboardKey.tab);
    await press(LogicalKeyboardKey.arrowRight);
    expect(value, 1);
    await press(LogicalKeyboardKey.arrowUp);
    expect(value, 1.5);
    expect(tester.getSemantics(find.bySemanticsLabel('Soße')).value, '1,5 von 5');
    await press(LogicalKeyboardKey.arrowLeft);
    await press(LogicalKeyboardKey.arrowDown);
    expect(value, 1);
  });
}
