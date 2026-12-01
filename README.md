# EZShare

EZShare is an Android-first Flutter app for file transfers on a local network.

- **Share Server** serves a chosen folder to a browser or another EZShare device. Start sharing, then copy the session link or scan its QR code. Uploads from a folder in the browser are saved to that folder.
- **Send / Receive** transfers files between devices. Open Receive Files first. On the sender, select files and tap **Pair with code**, then enter the receiver's address (including its port) and six-digit code. You can also scan the QR code or paste the receiver link. Pairing lasts while the Receive Files screen is open. Each successful pairing generates a new code. After five incorrect attempts, tap the pairing code button on the receiver to generate a new one.

Both servers listen on the advertised local address and generate a fresh access link for each session. They use plain HTTP. Use them on a trusted local network. Anyone with the active link can use its endpoints. A restarted server requires a new link.

Uploads reject duplicate names. If a multi-file upload fails partway through, earlier completed files remain in the destination.

## Nearby devices

Open **Nearby** on both devices. Devices on the
same IPv4 local network appear automatically. Discovery needs a network that
allows devices to reach one another and carry an outgoing discovery broadcast.
Devices can answer discovery requests directly if their own broadcasts are
filtered.

1. On either device, tap **Show my pairing code**.
2. On the other device, tap **Pair** next to the device's name and enter the code.
3. Tap **Send** next to a paired device and choose files. Open **Send/Receive →
   Receive Files** to view received files.

Both devices remember the pairing across app restarts. Android keeps receiving
from paired devices while EZShare is minimized by default. Turn this off in
**Nearby → Receive in background** or use **Stop** in the ongoing notification.
Incoming files show a silent progress bar in Android notifications.
If the device pauses Nearby after minimizing, use **Nearby → Allow background
activity** to adjust Android's battery settings for EZShare.
Removing EZShare from recent apps ends background receiving.

Open **Nearby → Received files** to browse the inbox with image thumbnails.
Long-press a file or tap **Select files** to choose files to delete.
Use **Forget device** to revoke its access locally. Nearby uses plain HTTP on
the LAN, so use it on a trusted network.

From another Android app, share one or more files and choose **Nearby Share**.
EZShare keeps the files selected while it looks for paired
devices. Tap a device to send the files. The **EZShare** share target opens
the regular Send Files screen.

EZShare shows system notifications for files sent or received through
**Nearby** and **Send/Receive** when system notifications are enabled.
Tap a notification to view the received files in EZShare on Android.
Windows shows notifications for incoming files. Click the receipt popup to
select the received files in File Explorer.

## Windows tray app

Build the native Rust app from the repo root on Windows.

~~~powershell
cargo build --release --locked --manifest-path windows-tray/Cargo.toml
.\windows-tray\target\release\ezshare-tray.exe
~~~

Open EZShare on both devices on the same local network. To pair from Windows,
show a pairing code on the other device, select it in the **Nearby devices**
list, enter the code, and click **Pair device**. The list updates automatically.
Click **Refresh** to scan immediately. To pair from Android, choose
**Show my code** on Windows, then tap **Pair** next to the PC in Android's
**Nearby** tab and enter the code.

To send from Windows, select a paired nearby Android device or Windows PC,
click **Send files**, and select one or more files. Android can send from
**Nearby** or the system **Nearby Share** option.
Set your **Device name** at the top of the Windows app and click **Save name**.
The Windows window shows progress while sending and receiving, with the
sender's name on incoming files and receipt notifications.
The PC accepts files automatically while EZShare is running. It saves them
in **Downloads → EZShareReceived** by default. Use **Choose folder** to
change the destination and **Open folder** to view it. Duplicate files get
names like `report - Copy.pdf` and `report - Copy (2).pdf`.

The receive folder and pairings survive restarts. Close the window or choose
**Hide to tray** to keep receiving in the background. Click the EZShare icon
by the clock to reopen it. The icon may be under **Show hidden icons**. Use
**Quit EZShare** in the tray menu to stop the app.
If Windows Firewall prompts for access, allow EZShare on the private network
you use for sharing.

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
