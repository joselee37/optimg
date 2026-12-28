# optimg

optimg keeps the originals of your iPhone photos on your own PC and leaves smaller copies on the phone, so you don't have
to pay for cloud storage every month. The iPhone app sends the originals over Wi-Fi, and a Python program on the PC checks
and saves them.

There is also an app for Android 11 or later. It only saves the originals to the PC, and changes nothing on the phone.

The PC program is written in Python because many people know the language, and because it needs no program file of its own
that Windows could refuse to start.

See it work in a [video of 89 seconds](https://cdn.jsdelivr.net/gh/joselee37/optimg@main/docs/demo.mp4).

## Set up

Install the app on the phone. Both apps are open tests that anyone can join:

- **iPhone** with iOS 17 or later: install Apple's TestFlight app, then open the
  [optimg test on TestFlight](https://testflight.apple.com/join/WjxcbBBh) on the iPhone.
- **Android** 11 or later: open the [optimg test on Google Play](https://play.google.com/apps/testing/today.superb.optimg) on
  the phone, join it, and install the app from there.

An iPhone test version stops opening after 90 days at the latest. Update it in TestFlight, and **don't delete the app first**:
its record of your photos would be lost.

You can also install the app [from a Mac](#install-the-iphone-app-from-a-mac) or, on Android,
[from a computer](#install-the-android-app-from-a-computer).

Then connect the phone and the PC to the same router, and set up the PC:

1. Install Python 3.11 or later from [python.org](https://www.python.org/downloads/). For Windows, the main button there
   downloads the Python install manager. If you use the standalone installer instead, let it add Python to your PATH.
2. Download this whole repository to the PC. If you got a zip file, extract it.
3. Open a terminal **in the `pc` folder**. In File Explorer, open the `pc` folder, right-click an empty area and choose
   "Open in Terminal". The line where you type must end in `pc>`:

   ```text
   PS C:\optimg\pc>
   ```

4. Install the packages optimg needs. You do this once, and it needs the internet.

   ```sh
   python install.py
   ```

   - If `python` isn't found or opens the Microsoft Store, check that you installed Python. Then click Start, open "Manage
     app execution aliases" and turn on "Python (default)". If it's already on, turn it off and on again.
   - If you see `No such file` or `No module named optimg`, the terminal is in another folder. Go back to step 3.
5. Start optimg in the same terminal. Replace `D:\photos` with the folder where you want to keep your originals. If its
   name contains a space, put it in quotes: `"D:\my photos"`.

   ```sh
   python -m optimg D:\photos
   ```

   Don't use a folder in OneDrive or another cloud service, because it can remove files from the PC. On Windows, your
   Pictures folder may be in OneDrive.
6. When Windows asks about network access for Python, allow it on private networks. This needs an administrator;
   installing and starting optimg doesn't. Without it, the PC program looks fine but the phone can't connect.
   - If the wrong button was chosen, Windows doesn't ask again. Open Windows Security > Firewall & network protection >
     Allow an app through firewall > Change settings, and allow Python on private networks.
   - If Windows treats your home network as public, change it to private: Settings > Network & internet > Wi-Fi > your
     network.
7. Open optimg on the phone and scan the QR code on the PC. Allow the camera and, on an iPhone, the local network, which it
   needs to find the PC. If the QR code is cut off, make the window larger and press Enter for a new one.
8. Allow access to all photos. optimg can't start with only some of them. If Android doesn't ask again, tap [Open Settings]
   and allow all photos and videos under Permissions.

On macOS and Linux:

- Type `python3` instead of `python`.
- On Linux, use Python 3.11 or later from your distribution. On Debian and Ubuntu, run `sudo apt install python3-pip` before
  step 4.
- To open a terminal in the `pc` folder (step 3), open the Terminal app, type `cd ` with a space at the end, drag the `pc`
  folder into the window and press Return.
- Write the storage folder (step 5) like this: `python3 -m optimg ~/optimg-photos`. `~` is your home folder.
- If macOS asks whether Python or your terminal app may use the network, allow it.
- optimg doesn't keep these systems awake. Change their settings so that they don't sleep while you use it.

## Use

Open a terminal in the `pc` folder and start optimg. It remembers the storage folder and your phone.

```sh
python -m optimg
```

Open optimg on the phone too, and keep both open until it's done. If it stops, tap the same button again to continue. When
you've finished, press Ctrl+C on the PC.

On Android there is only [backup].

1. **[backup]** saves the originals of your photos and videos to the PC. Nothing changes on the phone.
2. **[optimg]** replaces the backed-up photos with smaller copies. Videos aren't made smaller. At the end, iPhone asks
   whether to delete the originals: tap Delete.
3. **[Delete originals]** appears in place of [optimg] while replaced originals are still on the phone, for example because
   you didn't allow the deletion. Tap it to finish.
4. **Empty Recently Deleted in the Photos app.** Only then does the phone have more free space. Look through it first:
   other photos you deleted are in there too.

Before you tap [optimg], choose what happens to **[Live Photo videos]**:

- [Make smaller] keeps the sound.
- [Remove] turns Live Photos into still photos.
- [Keep as is] leaves the video alone, but the photo itself still gets smaller.

## Don't lose your photos

- **After [optimg], the originals are only on your PC.** If its disk fails, they're gone. Before each [optimg], quit optimg
  on the PC with Ctrl+C and copy the storage folder to another disk.
- **Unplug the disk with the copy afterwards**, and start optimg with only the original disk connected. Otherwise new
  originals could be saved only in the copy.
- **Don't change or delete files in the storage folder.** Edit a copy somewhere else. If two files look the same, such as
  `IMG_1.HEIC` and `IMG_1 (2).HEIC`, keep both: one may be damaged, and you may not see it when you open it.
- **Smaller copies can't be reverted** to the photo before your edits, and the depth of portraits can't be changed.
- **If iCloud Photos is on**, the originals are also deleted from iCloud and your other Apple devices. optimg hasn't been
  tested with it, so only use [backup] unless you can accept that risk.
- **Photos in the Hidden album aren't backed up.** On Android, the same goes for the trash, folders that other apps hide,
  Samsung's Secure Folder, and photos that are only in the cloud.
- **Bursts are backed up but not changed.** They stay on the phone in full size.
- **Everything stops when the PC sleeps.** optimg keeps a Windows PC awake while it works and for an hour after, but not if
  you close the lid or choose Sleep. A laptop can also sleep on battery, so plug it in.

## Move the storage folder

1. Quit optimg on the PC with Ctrl+C.
2. Copy the whole storage folder to the new place.
3. Compare the number of files and the total size of both folders. If they differ, copy the folder again.
4. In the `pc` folder, start optimg with the copy. After that, you can leave out the folder again.

   ```sh
   python -m optimg E:\photos
   ```

   If optimg asks whether to change the storage folder, the path is wrong or the copy is incomplete. Press Enter to keep the
   old folder and check the path. If the path is right, copy the whole folder again: it contains a folder named `.optimg`,
   which macOS and Linux hide.

Once you've started copying, don't start optimg without the new folder: it would save new originals only in the old one.
Don't delete the old folder. If it's on another disk, it can serve as your second copy.

## Install the iPhone app from a Mac

You need a Mac, an Apple account and an iPhone with iOS 17 or later.

1. Install Xcode 27 or later and set it up as described in
   [Flutter's guide](https://docs.flutter.dev/platform-integration/ios/setup). You don't need CocoaPods.
2. Install [mise](https://mise.jdx.dev/getting-started.html), which gets the other tools.
3. Download this whole repository to the Mac too. If you got a zip file, extract it. Open the Terminal app, type `cd ` with a
   space at the end, drag the repository's folder into the window and press Return. Then run:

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
**Don't delete the app first**, and don't use `flutter install`, which deletes it: the app's record of your photos would be
lost.

## Install the Android app from a computer

You need a Mac or a Linux computer and a phone with Android 11 or later.

1. Set up the Android tools as described in
   [Flutter's guide](https://docs.flutter.dev/platform-integration/android/setup).
2. Install [mise](https://mise.jdx.dev/getting-started.html), which gets the other tools.
3. Download this whole repository to the computer. Open a terminal in its folder and run `mise run bootstrap`.
4. On the phone, turn on USB debugging in the developer options. Connect the phone to the computer and allow it.
5. In the same terminal, install the app:

   ```sh
   cd apps/mobile
   mise exec -- flutter run --release
   ```

   Once the app has opened, press q to end the command.

Install later versions from the same computer. From another one, `flutter run` deletes the app first. Then you have to connect
the phone again, and the PC takes it for a new one and saves everything again.

## What was tested

optimg was tested with an iPhone 13 mini (iOS 18.7) and a Windows PC: about 1,900 photos and videos, saved as 2,493 files.
Most of them were sent to an earlier version of the PC program; the present one took over the same storage folder.

The Android app was tested on an emulator with Android 15 and with a Galaxy S26 (Android 17) and a Windows PC: 1,901 photos and
videos, 15.9 GB. The files on both sides were the same.

Not tested on real devices: losing Wi-Fi during a transfer, unplugging an external disk, sleep, macOS and Linux with a real
iPhone, iCloud Photos turned on, and a Windows PC with Smart App Control turned on. If your PC has it on, run
`python tests/check_blocked.py` in the `pc` folder after installing the packages, and open an issue with the result.

## Develop

The tools work on macOS and Linux, and the iPhone app needs a Mac. Install [mise](https://mise.jdx.dev/getting-started.html),
run `mise run bootstrap` once, and see the other commands with `mise tasks`.

`mise run test-android` runs the Kotlin tests on an emulator. Give it the serial of one that you keep for tests.

To keep your team out of your commits, don't choose it in Xcode. Write `DEVELOPMENT_TEAM = <your team ID>` in
`apps/mobile/ios/Flutter/Signing.xcconfig`, which git ignores. Don't commit your own bundle identifier either: Xcode writes it
to the project file, and `mise run test-ios` expects the original one.

- [CONTRIBUTING.md](CONTRIBUTING.md): before you open a pull request
- [SECURITY.md](SECURITY.md): how to report a security problem privately
- [docs/protocol.md](docs/protocol.md): how the phone and the PC talk to each other
- [docs/design.md](docs/design.md): decisions that protect the photos

## License

[MIT](LICENSE). The launch images come from Flutter's project template: Copyright The Flutter Authors,
[BSD 3-Clause](apps/mobile/ios/LICENSE-flutter-template.txt).
