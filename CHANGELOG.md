## 0.3.1

- `db.batch()`: up to 100 changes that happen together, or not at all. With a `requestId` the same request happens once, however often it is sent.
- `increment()`: adds to a number in the database, and refuses to go below `min`.

## 0.3.0

- Everything an app follows shares one connection. A screen can follow as many lists, rows and rooms as it needs, and no longer runs out of connections on Android.
- When somebody else signs in, live lists start anew at once.
- Auth: `updateProfile()`, `changePassword()` and `deleteAccount()`. `user.isAdmin` is true for the admins you choose in the dashboard.
- A list that is refused reports it once, and starts by itself when the rule allows it.
- Needs a Baclet backend from 1 January 2027 or later.

## 0.2.0

- `Baclet.initialize(offline: true)`: live lists show saved rows without a connection, and changes wait on the phone until they can be sent. `detailedSnapshots()` says what is saved or waiting, and `rejectedWrites()` gives the changes that the server refused later.
- Database: `row.transaction()`, `startAfter()`, `serverTimestamp`, and `DateTime` values.
- Auth: `capabilities()`, `reloadUser()`, `verifyEmail()`, `resetPassword()`, and `getSignInUrl()` with `handleRedirect()` for websites.
- Storage: `list()`, `getInfo()`, `copyTo()` and `moveTo()`. `putData()` returns the file's details.
- `Baclet.initialize(name: ...)` and `Baclet.app(name)` connect to more than one project.
- Push notifications are in the new package `baclet_push`.
- `add()` returns the right key for tables that count their keys up.

## 0.1.1

- Private chats and shared rows: `where()` works together with `orderBy()`, and `row.presence()` and `row.markRead()` show who is online, typing and has read.
- Live queries receive only the rows that changed.
- `where()` compares with more operators, and several calls narrow the query further.
- Needs a Baclet backend from 29 December 2026 or later.

## 0.1.0

- First release: auth, database, storage, realtime and functions.
