# EZShare

EZShare transfers files and folders between Android and Windows on a local
network. The [Rust Android app](#rust-android-app) uses Slint for its interface
and shares its Nearby transfer engine with the [Windows tray app](#windows-tray-app).

## Nearby transfers

Open EZShare on both devices on the same IPv4 local network. Select the
receiving device, choose **Pair**, then accept the request on that device
within one minute. Once paired, choose **Send files** or **Send folder**.
Both devices remember their pairings across restarts.

Choose **Unpair** on either device to remove the pairing. The other device
removes it when it receives the request. If it is offline, EZShare retries
when both apps are running and can reach each other. Both devices need
version 0.1.1 or newer for this to work.

## Rust Android app

The ARM64 Android app uses Slint for the UI and shares its Nearby engine
with the Windows tray app through `nearby-core`. It has Nearby discovery,
pairing requests, file and folder transfers, and an Android share-sheet entry.
Install the APK as **EZShare Rust**. Allow storage access when prompted at
launch to receive files directly
in **Internal storage → EZShareReceived → [sender name]**. The first launch with
storage access also copies files from the preview's old private inbox. Tap
**Open received folder** in Nearby to open the shared folder in Android's
Files app.

To build on Windows, use JDK 17, Android SDK 35, Android NDK 30.0.16248370, and
the Rust Android target.

~~~powershell
rustup target add aarch64-linux-android
powershell -NoProfile -ExecutionPolicy Bypass -File android-native/build-android.ps1
~~~

The APK is generated at
`android-native/gradle/build/outputs/apk/debug/EZShareNative-debug.apk`.

## Windows tray app

Build the native Rust app from the repo root on Windows.

~~~powershell
cargo build --release --locked --manifest-path windows-tray/Cargo.toml
.\windows-tray\target\release\ezshare-tray.exe
~~~

Open EZShare on both devices on the same local network. From Windows, select a
device in **Nearby devices** and click **Pair device**. From Android, tap
**Pair** next to the PC in **Nearby**. On the receiving device, choose
**Accept** within one minute. Keep EZShare open when approving on Android.
The Windows prompt can appear while EZShare is in the tray. Click **Refresh**
in the Windows window to scan immediately.

To send from Windows, select a paired nearby Android device or Windows PC,
click **Send files**, and select one or more files. Android can send from
**Nearby** or by sharing files to **EZShare Rust** from Android's share sheet
and then choosing a paired device.

Use **Send folder** on Windows or next to a paired device in Android
**Nearby**. EZShare streams the folder's files and recreates its subfolders,
including empty ones. Both devices need a version with folder transfer support.

The Windows app adds each paired device to Explorer's **Send to** menu.
Select files or folders in Explorer and choose **Show more options →
Send to → [device name]**. EZShare starts if it is closed and shows transfer
progress. It returns to the tray when the send finishes if the window was
hidden or the app was closed before the transfer.

Set your **Device name** at the top of the Windows app and click **Save name**.
The Windows window shows progress while sending and receiving, with the
sender's name on incoming files and receipt notifications.
Nearby transfers are saved in a folder named for the sender inside the
receive folder.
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

## Updates and release versions

Both apps check GitHub Releases on startup. To check manually, use
**Settings → About → Check for updates** on Android or **Check for updates**
in the Windows tray menu. The update prompt opens the release page in your
browser.

To publish an update, increment `version` in the corresponding Cargo
manifest, build the app, and attach its installer to a published stable
GitHub release. Use one of these tag formats.

| App | Tag example | Release asset |
| --- | --- | --- |
| Android | `android-v0.1.1` | Signed `.apk` |
| Windows | `windows-v0.1.1` | `.exe` or `.zip` containing the Windows app |

Android derives its APK version name and version code from
`android-native/Cargo.toml`. Run the Android build script with `-Release`
to generate the unsigned release APK, then sign it with the same key as
the previous release so Android can install it in place.

## Development

Run the shared Nearby protocol and Windows tray tests from the repo root.

~~~powershell
cargo test --locked --manifest-path nearby-core/Cargo.toml
cargo test --locked --manifest-path release-check/Cargo.toml
cargo test --locked --manifest-path windows-tray/Cargo.toml
~~~
