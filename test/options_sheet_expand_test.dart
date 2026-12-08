import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:purer/widgets/cloud/cloud_options_sheet.dart';

// Expanding a group must not move the sheet itself: a bottom-anchored sheet
// that hugs its content grows upwards, so the tapped row (and every row above
// it) would jump under the finger. The sheet keeps the route's height instead,
// and only the rows below the tapped group move.
void main() {
  testWidgets('expanding a group does not move the sheet or the rows above it', (tester) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  showDragHandle: true,
                  isScrollControlled: true,
                  constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .85, maxWidth: 1000),
                  builder: (context) => const CloudOptionsSheet(
                    title: 'options',
                    header: null,
                    children: [
                      CloudOptionSection(icon: Icons.looks_one, title: 'first', children: [SizedBox(height: 24)]),
                      CloudOptionSection(icon: Icons.looks_two, title: 'second', children: [SizedBox(height: 24)]),
                      CloudOptionSection(icon: Icons.looks_3, title: 'third', children: [SizedBox(height: 24)]),
                      CloudOptionSection(icon: Icons.looks_4, title: 'fourth', children: [SizedBox(height: 24)]),
                      CloudOptionSection(icon: Icons.looks_5, title: 'fifth', children: [SizedBox(height: 24)]),
                    ],
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final sheetSize = tester.getSize(find.byType(CloudOptionsSheet));
    final sheetTop = tester.getTopLeft(find.byType(CloudOptionsSheet)).dy;
    final firstTitle = tester.getTopLeft(find.text('first')).dy;
    final secondTitle = tester.getTopLeft(find.text('second')).dy;
    final thirdTitle = tester.getTopLeft(find.text('third')).dy;

    await tester.tap(find.text('second'));
    await tester.pumpAndSettle();

    // the sheet itself stays put: same height, same top edge
    expect(tester.getSize(find.byType(CloudOptionsSheet)), sheetSize);
    expect(tester.getTopLeft(find.byType(CloudOptionsSheet)).dy, sheetTop);
    // the rows above the tapped group do not move
    expect(tester.getTopLeft(find.text('first')).dy, firstTitle);
    // the tapped row stays under the finger too
    expect(tester.getTopLeft(find.text('second')).dy, secondTitle);
    // only what follows it made room
    expect(tester.getTopLeft(find.text('third')).dy, greaterThan(thirdTitle));
  });
}
