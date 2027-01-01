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

final messages = baclet.database
    .table('messages')
    .where('chatId', isEqualTo: chatId)
    .orderBy('createdAt', descending: true)
    .limit(50)
    .snapshots();

StreamBuilder(
  stream: messages, // create it once, in initState
  builder: (context, snapshot) => Text('${snapshot.data?.length ?? 0} messages'),
);

await baclet.storage.ref('avatars/ada.png').putData(bytes, contentType: 'image/png');
final receipt = await baclet.functions.call<Map<String, dynamic>>('charge', {'orderId': orderId});
```

Change rows together, or not at all, and never twice:

```dart
final batch = db.batch(requestId: 'order-$orderId');
batch.update(db.table('products').row(id), {'stock': increment(-1, min: 0)});
batch.add(db.table('orders'), {'product': id});
await batch.commit();
```

With `offline: true` in `Baclet.initialize`, live lists show saved rows without a connection, and changes wait until they can be sent: https://www.baclet.app/docs/flutter/offline

Push notifications for Android, iPhone and the web are in [baclet_push](https://pub.dev/packages/baclet_push).

Use the publishable key only. Never put a secret key in an app.

Build a private chat with typing, online status and read receipts: https://www.baclet.app/docs/chat/chat-in-flutter

Setup for provider sign-in and the full guide: https://www.baclet.app/docs/flutter/quickstart
