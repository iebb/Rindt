import 'package:flutter_test/flutter_test.dart';
import 'package:rinkx/main.dart';

void main() {
  testWidgets('shows the login page', (tester) async {
    await tester.pumpWidget(const RindtApp());
    await tester.pump();
    expect(find.textContaining('Sign in'), findsWidgets);
  });
}
