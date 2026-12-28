# optimg

optimg saves the originals of your iPhone photos to your own PC over Wi-Fi and leaves smaller copies on the phone, so you
don't have to pay for cloud storage. The Android app only saves the originals and changes nothing on the phone.

[Watch it work](https://cdn.jsdelivr.net/gh/joselee37/optimg@main/docs/demo.mp4) (89 seconds)

## Set up

Install the app on the phone. Both apps are open tests that anyone can join:

- **iPhone** with iOS 17 or later: install Apple's TestFlight app, then open the
  [optimg test on TestFlight](https://testflight.apple.com/join/WjxcbBBh).
- **Android** 11 or later: join the [optimg test on Google Play](https://play.google.com/apps/testing/today.superb.optimg),
  then install the app from there.

An iPhone test version stops opening after 90 days at the latest. Update it in TestFlight, and **don't delete the app first**:
its record of your photos would be lost.

You can also install the app from a computer: [iPhone](#install-the-iphone-app-from-a-mac),
[Android](#install-the-android-app-from-a-computer).

Then connect the phone and the PC to the same router, and set up the PC:

1. Install Python 3.11 or later from [python.org](https://www.python.org/downloads/). If the installer offers to add Python
   to your PATH, turn that on.
2. [Download optimg](https://github.com/joselee37/optimg/archive/refs/heads/main.zip) and extract the zip file.
3. In File Explorer, open the `pc` folder, right-click an empty area and choose "Open in Terminal".
4. Install the packages. You need the internet, and do this once.

   ```sh
   python install.py
   ```

   - If `python` isn't found or opens the Microsoft Store, click Start, open "Manage app execution aliases" and turn on
     "Python (default)". If it's already on, turn it off and on again.
   - If you see `No such file`, the terminal is in another folder. Go back to step 3.
5. Start optimg with the folder where you want to keep your originals. If its name contains a space, put it in quotes:
   `"D:\my photos"`.

   ```sh
   python -m optimg D:\photos
   ```

   **Don't use a folder in OneDrive or another cloud service**: it can remove files from the PC. On Windows, your Pictures
   folder may be in OneDrive.
6. When Windows asks, allow Python on private networks. This needs an administrator. Without it, the phone can't connect.
   - If you chose the wrong button, open Windows Security > Firewall & network protection > Allow an app through firewall >
     Change settings, and allow Python on private networks.
   - If your home network is set to public, change it to private in Settings > Network & internet > Wi-Fi > your network.
7. Open optimg on the phone and scan the QR code on the PC. Allow the camera and, on an iPhone, the local network. If the QR
   code is cut off, make the window larger and press Enter for a new one.
8. Allow access to all photos. If Android doesn't ask again, tap [Open Settings] and allow all photos and videos under
   Permissions.

On macOS and Linux:

- Type `python3` instead of `python`, and write the folder in step 5 like this: `python3 -m optimg ~/optimg-photos`.
- For step 3, open the Terminal app, type `cd ` with a space at the end, drag the `pc` folder into the window and press
  Return.
- On Linux, use Python 3.11 or later from your distribution. On Debian and Ubuntu, run `sudo apt install python3-pip` before
  step 4.
- If macOS asks about network access, allow it.
- Set the computer not to sleep while you use optimg.

## Use

Open a terminal in the `pc` folder and start optimg:

```sh
python -m optimg
```

Open optimg on the phone too, and keep both open until it's done. If it stops, tap the same button again to continue. To quit
on the PC, press Ctrl+C.

1. **[backup]** saves the originals of your photos and videos to the PC. Nothing changes on the phone. Android has only this
   button.
2. **[optimg]** replaces the backed-up photos with smaller copies, but not the videos. At the end, iPhone asks whether to
   delete the originals: tap Delete.
3. **[Delete originals]** appears instead of [optimg] while replaced originals are still on the phone. Tap it to delete them.
4. **Empty Recently Deleted in the Photos app** to free the space. Look through it first: other photos you deleted are in
   there too.

Before you tap [optimg], choose what happens to **[Live Photo videos]**:

- [Make smaller] keeps the sound.
- [Remove] turns Live Photos into still photos.
- [Keep as is] makes only the photo smaller.

## Don't lose your photos

- **After [optimg], the originals are only on your PC.** If its disk fails, they're gone. Before each [optimg], quit optimg
  on the PC and copy the storage folder to another disk.
- **Unplug the disk with the copy** before you start optimg again. Otherwise new originals could be saved only in the copy.
- **Don't change or delete files in the storage folder.** Edit a copy somewhere else. If two files look the same, such as
  `IMG_1.HEIC` and `IMG_1 (2).HEIC`, keep both: one may be damaged.
- **Smaller copies can't be reverted** to the photo before your edits, and the depth of portraits can't be changed.
- **If iCloud Photos is on**, the originals are also deleted from iCloud and your other Apple devices. optimg hasn't been
  tested with it, so only use [backup] unless you can accept that risk.
- **Photos in the Hidden album aren't backed up.** On Android, the same goes for the trash, folders that other apps hide,
  Samsung's Secure Folder, and photos that are only in the cloud.
- **Bursts are backed up but not made smaller.**
- **Everything stops when the PC sleeps.** Don't close the lid of a laptop, and plug it in.

## Move the storage folder

1. Quit optimg on the PC.
2. Copy the whole storage folder to the new place. It contains a folder named `.optimg`, which macOS and Linux hide.
3. Compare the number of files and the total size of both folders. If they differ, copy the folder again.
4. In the `pc` folder, start optimg with the copy:

   ```sh
   python -m optimg E:\photos
   ```

   If optimg asks whether to change the storage folder, the path is wrong or the copy is incomplete. Press Enter to keep the
   old folder, check the path, and copy the whole folder again if the path is right.

Once you've started copying, **don't start optimg without the new folder**: it would save new originals only in the old one.
Don't delete the old folder. If it's on another disk, it can serve as your second copy.

## Install the iPhone app from a Mac

You need a Mac, an Apple account and an iPhone with iOS 17 or later.

1. Install Xcode 27 or later and set it up as described in
   [Flutter's guide](https://docs.flutter.dev/platform-integration/ios/setup). You don't need CocoaPods.
2. Install [mise](https://mise.jdx.dev/getting-started.html).
3. [Download optimg](https://github.com/joselee37/optimg/archive/refs/heads/main.zip) to the Mac and extract it. Open the
   Terminal app, type `cd ` with a space at the end, drag the extracted folder into the window and press Return. Then run:

   ```sh
   mise run bootstrap
   open apps/mobile/ios/Runner.xcworkspace
   ```

4. Sign in with your Apple account in Xcode > Settings > Apple Accounts.
5. In Xcode, select the project Runner on the left, then the target Runner, and open Signing & Capabilities. Choose your
   team and enter a bundle identifier of your own, such as `com.example.yourname.optimg`. Keep it for later updates: with
   another one, iPhone installs a second app.
6. Connect the iPhone to the Mac, unlock it and tap Trust. Then turn on Settings > Privacy & Security > Developer Mode. The
   iPhone restarts and asks you to confirm.
7. In the same terminal, install the app:

   ```sh
   cd apps/mobile
   mise exec -- flutter run --release
   ```

   If iPhone doesn't trust the developer, open Settings > VPN & Device Management, tap your certificate and trust it. Then
   run the command again. Once the app has opened, press q to end the command.

With a free Apple account, the app stops opening after 7 days. Run the last command again to install it over the old one.
**Don't delete the app first**, and don't use `flutter install`, which deletes it: its record of your photos would be lost.

## Install the Android app from a computer

You need a Mac or a Linux computer and a phone with Android 11 or later.

1. Set up the Android tools as described in
   [Flutter's guide](https://docs.flutter.dev/platform-integration/android/setup).
2. Install [mise](https://mise.jdx.dev/getting-started.html).
3. [Download optimg](https://github.com/joselee37/optimg/archive/refs/heads/main.zip) and extract it. Open a terminal in the
   extracted folder and run `mise run bootstrap`.
4. On the phone, turn on USB debugging in the developer options. Connect the phone to the computer and allow it.
5. In the same terminal, install the app:

   ```sh
   cd apps/mobile
   mise exec -- flutter run --release
   ```

   Once the app has opened, press q to end the command.

Install later versions from the same computer. From another one, `flutter run` deletes the app first. Then you have to connect
the phone again, and everything is saved again.

## What was tested

- iPhone 13 mini (iOS 18.7) with a Windows PC: about 1,900 photos and videos, most of them with an earlier version of the PC
  program.
- Galaxy S26 (Android 17) with a Windows PC: 1,901 photos and videos, 15.9 GB.

Not tested on real devices: losing Wi-Fi during a transfer, unplugging an external disk, sleep, macOS and Linux with a real
iPhone, iCloud Photos turned on, and a Windows PC with Smart App Control turned on.

## Develop

The tools work on macOS and Linux, and the iPhone app needs a Mac. Install [mise](https://mise.jdx.dev/getting-started.html),
run `mise run bootstrap` once, and see the other commands with `mise tasks`.

- [CONTRIBUTING.md](CONTRIBUTING.md): before you open a pull request
- [SECURITY.md](SECURITY.md): how to report a security problem privately
- [docs/protocol.md](docs/protocol.md): how the phone and the PC talk to each other
- [docs/design.md](docs/design.md): decisions that protect the photos

## License

[MIT](LICENSE). The launch images come from Flutter's project template: Copyright The Flutter Authors,
[BSD 3-Clause](apps/mobile/ios/LICENSE-flutter-template.txt).
