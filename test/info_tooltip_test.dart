import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:purer/widgets/common/basic/info_tooltip.dart';

void main() {
  testWidgets('tapping the info icon shows the description without toggling the row', (tester) async {
    var value = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SwitchListTile(
            title: Row(
              children: [
                const Flexible(child: Text('option')),
                InfoTooltip('the explanation'),
              ],
            ),
            value: value,
            onChanged: (v) => value = v,
          ),
        ),
      ),
    );

    await tester.tap(find.byIcon(Icons.info_outline));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('the explanation'), findsOneWidget);
    expect(value, isFalse);

    // the icon looks small but the tap target is the 48dp minimum: the drawn
    // icon is the only way to reach the explanation of a settings row
    final size = tester.getSize(find.byType(InfoTooltip));
    expect(size.width, greaterThanOrEqualTo(48));
    expect(size.height, greaterThanOrEqualTo(48));
  });
}
