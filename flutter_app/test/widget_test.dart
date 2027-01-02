import 'package:anime_aggregator/app.dart';
import 'package:anime_aggregator/core/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('AnimeAggregatorApp renders primary navigation shell', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith((ref) => ConnectionNotifier(autoInit: false)),
        ],
        child: const AnimeAggregatorApp(),
      ),
    );
    await tester.pump();

    expect(find.text('探索'), findsOneWidget);
    expect(find.text('追更'), findsOneWidget);
    expect(find.text('图集'), findsOneWidget);
    expect(find.text('收藏'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
  });
}
