// Vizor reads the mailbox as it comes to the front (zeconnect_hub.dart
// pollOnResume, wired in app.dart), and not while it goes to the back.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcash_wallet/src/features/zeconnect/zeconnect_hub.dart';

void main() {
  testWidgets('resumed reads once; inactive, hidden and paused do not', (t) async {
    var polls = 0;
    final b = t.binding;
    b.handleAppLifecycleStateChanged(AppLifecycleState.resumed); // in front, as at launch
    final l = pollOnResume(() async {
      polls++;
      return true;
    });
    b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    b.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    b.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    b.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(polls, 0, reason: 'going to the back reads nothing');
    b.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(polls, 1);
    l.dispose();
    b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    b.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(polls, 1, reason: 'a disposed listener reads nothing');
  });
}
