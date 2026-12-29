# Baclet for Flutter

Auth, database, storage, realtime and functions for apps built on [Baclet](https://baclet.app).

```dart
import 'package:baclet/baclet.dart';

Future<void> main() async {
  await Baclet.initialize(
    apiUrl: 'https://eu.api.baclet.app',
    publishableKey: 'pb_...',
  );
  runApp(const MyApp());
}
```

```dart
final baclet = Baclet.instance;

await baclet.auth.signInWithEmailAndPassword(email: email, password: password);
await baclet.auth.signInWithProvider(AuthProvider.google, redirectTo: 'com.example.shop://callback');

final products = await baclet.database.table('products').orderBy('price').limit(20).get();
final orderId = await baclet.database.table('orders').add({'total': 4200});

StreamBuilder(
  stream: baclet.database.table('messages').snapshots(),
  builder: (context, snapshot) => Text('${snapshot.data?.length ?? 0} messages'),
);

await baclet.storage.ref('avatars/ada.png').putData(bytes, contentType: 'image/png');
final receipt = await baclet.functions.call<Map<String, dynamic>>('charge', {'orderId': orderId});
```

Use the publishable key only. Never put a secret key in an app.

Setup for provider sign-in and the full guide: https://www.baclet.app/docs/flutter/quickstart
