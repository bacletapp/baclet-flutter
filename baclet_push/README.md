# Push notifications for Baclet

Notifications on Android, iPhone and the web for Flutter apps built on [Baclet](https://baclet.app). You need no Firebase account and no `google-services.json`.

1. Add your app under Push in the Baclet dashboard.
2. `flutter pub add baclet_push`, then stop the app and run it again.
3. iPhone only: in Xcode, add the Push Notifications capability to the Runner target.
4. Turn it on after sign-in, and each time the app starts:

```dart
import 'package:baclet/baclet.dart';
import 'package:baclet_push/baclet_push.dart';

final result = await Baclet.instance.push.enable(
  onOpen: (notification) => router.go(notification.url),
  shouldShow: (notification) => notification.url != '/chats/$openChatId',
);
if (!result.enabled) debugPrint(result.reason);
```

`onOpen` runs once for each tap, also when the tap started the app. `Baclet.instance.auth.signOut()` removes the phone.

Some Android phones stop apps to save battery, and then notifications do not show. Ask people once to let your app run in the background. The code is in the guide.

An app that has its own Firebase project on Android cannot use this package too.

Send with a rule in the dashboard, or from your server. An app can never send.

Full guide: https://www.baclet.app/docs/flutter/push-notifications
