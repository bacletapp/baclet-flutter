// Make the platform folders first, with the package name that you added in the Baclet dashboard under Push:
//   flutter create --org com.example --project-name shop --platforms android,ios,web .
// Then run it with your own project:
//   flutter run --dart-define=BACLET_API_URL=... --dart-define=BACLET_KEY=pb_...
import 'package:baclet/baclet.dart';
import 'package:baclet_push/baclet_push.dart';
import 'package:flutter/material.dart';

final navigator = GlobalKey<NavigatorState>();

Future<void> main() async {
  await Baclet.initialize(
    apiUrl: const String.fromEnvironment('BACLET_API_URL'),
    publishableKey: const String.fromEnvironment('BACLET_KEY'),
  );
  runApp(MaterialApp(navigatorKey: navigator, home: const Home()));
}

class Home extends StatefulWidget {
  const Home({super.key});

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  String _status = '';

  @override
  void initState() {
    super.initState();
    // On each start, for somebody who is signed in already.
    if (Baclet.instance.auth.currentUser != null) _enable();
  }

  Future<void> _enable() async {
    String status;
    try {
      if (Baclet.instance.auth.currentUser == null) await Baclet.instance.auth.signInAnonymously();
      final result = await Baclet.instance.push.enable(onOpen: _open);
      status = result.enabled ? 'Notifications are on' : result.reason;
    } on BacletException catch (error) {
      status = error.message;
    }
    if (mounted) setState(() => _status = status);
  }

  void _open(PushNotification notification) => navigator.currentState?.push(MaterialPageRoute<void>(
        builder: (_) => Scaffold(appBar: AppBar(title: Text(notification.title)), body: Center(child: Text(notification.url))),
      ));

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(_status, textAlign: TextAlign.center),
            FilledButton(onPressed: _enable, child: const Text('Turn on notifications')),
          ]),
        ),
      );
}
