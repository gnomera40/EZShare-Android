# EZShare

EZShare is an Android-first Flutter app for file transfers on a local network.

- **Share Server** serves a chosen folder to a browser or another EZShare device. Start sharing, then copy the session link or scan its QR code. Uploads from a folder in the browser are saved to that folder.
- **Nearby** is the main tab for sending and receiving. Use **Connect manually**
  for the original QR code, receiver link, or IP-and-code workflow.

Sharing sessions use a fresh link on your local network. Use them on a trusted
network. Anyone on that network with an active link can use it.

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

Paired devices stay in Nearby even when offline. Nearby identifies Windows
and Android peers when they advertise their platform. Sending checks that
the paired receiver responds for up to six seconds before uploading.

Both devices remember the pairing across app restarts. Android keeps receiving
from paired devices while EZShare is minimized by default. Turn this off in
**Nearby → Receive in background** or use **Stop** in the ongoing notification.
Incoming files show a silent progress bar in Android notifications. Once a
file is saved, Android posts a separate **File received** alert with sound.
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

Choose **QR Code** in the Android share sheet to share files with a browser.
Scan the code from a device on the same Wi-Fi to download the file directly.
Multiple files download together in a ZIP. Tap **FINISH** to close the link.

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
**Generate Code** on Windows, then tap **Pair** next to the PC in Android's
**Nearby** tab and enter the code displayed on the button. The button returns
to **Generate Code** after two minutes.

To send from Windows, select a paired nearby Android device or Windows PC,
click **Send files**, and select one or more files. Android can send from
**Nearby** or by choosing a paired device in Android's share sheet. Android
controls which device shortcuts appear. The **EZShare** and **QR Code** share
entries are also available.

Use **Send folder** on Windows or in a paired device's menu in Android
**Nearby**. EZShare streams the folder's files and recreates its subfolders,
including empty ones. Both devices need a version with folder transfer support.

The Windows app adds each paired device to Explorer's **Send to** menu.
With EZShare running, select files or folders in Explorer and choose **Show more options
→ Send to → [device name]** to send them directly to that device. If EZShare
is hidden in the tray, it opens to show progress and returns to the tray when
the send finishes. If EZShare is closed, the shortcut asks you to open it first.

Set your **Device name** at the top of the Windows app and click **Save name**.
The Windows window shows progress while sending and receiving, with the
sender's name on incoming files and receipt notifications.
Nearby transfers are saved in a folder named for the sender inside the
receive folder. On Android, **Received files** opens the inbox in the system
Files app when shared storage is available.
The PC accepts files automatically while EZShare is running. It saves them
in **Downloads → EZShareReceived** by default. Use **Choose folder** to
change the destination and **Open folder** to view it. Duplicate files get
names like `report (2).pdf` and `report (3).pdf`.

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
