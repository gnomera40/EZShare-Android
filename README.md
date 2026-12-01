# EZShare

EZShare is an Android-first Flutter app for file transfers on a local network.

- **Share Server** serves a chosen folder to a browser or another EZShare device. Start sharing, then copy the session link or scan its QR code. Uploads from a folder in the browser are saved to that folder.
- **Send / Receive** transfers files between devices. Open Receive Files first, then scan its QR code from the sender or paste the receiver link. Receive Files can run while the Share Server is active.

Both servers listen on the advertised local address and generate a fresh access link for each session. They use plain HTTP. Use them on a trusted local network. Anyone with the active link can use its endpoints. A restarted server requires a new link.

Uploads reject duplicate names. If a multi-file upload fails partway through, earlier completed files remain in the destination.

## Development

Use Flutter 3.32.8 and JDK 17 for Android builds. If Flutter selects
a different Java installation, run `flutter config --jdk-dir "<path to JDK 17>"`
before building.

```sh
flutter pub get
flutter analyze
flutter test
flutter build apk --debug
```

For a signed Android release, put the following properties in the local
`android/key.properties` file before running `flutter build apk --release`.
Use an absolute keystore path or a path relative to `android/app`.

```properties
storeFile=path/to/release.jks
storePassword=...
keyAlias=...
keyPassword=...
```
