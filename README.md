# optimg

optimg saves the originals of your iPhone photos to your own PC over Wi-Fi and leaves smaller copies on the phone. The Android
app only saves the originals.

[Video](https://cdn.jsdelivr.net/gh/joselee37/optimg@main/docs/demo.mp4) (89 seconds)

## Set up

1. Install the app:
   - iPhone (iOS 17 or later): [TestFlight](https://testflight.apple.com/join/WjxcbBBh)
   - Android (11 or later): [Google Play test](https://play.google.com/apps/testing/today.superb.optimg)
2. Install [Python](https://www.python.org/downloads/) 3.11 or later on the PC.
3. Clone or [download](https://github.com/joselee37/optimg/archive/refs/heads/main.zip) this repository.
4. In the `pc` folder, install the packages and start optimg with a storage folder for your originals. On macOS and Linux,
   type `python3`.

   ```sh
   python install.py
   python -m optimg D:\photos
   ```

   **Don't use a folder in OneDrive or another cloud service**: it can remove files from the PC.
5. If Windows asks, allow Python on private networks.
6. Connect the phone to the same router as the PC, scan the QR code with the app and allow access to all photos.

## Use

Start `python -m optimg` in the `pc` folder and open the app. Keep both open and the PC awake until it's done.

1. **[backup]** saves the originals to the PC.
2. **[optimg]** (iPhone) replaces the backed-up photos with smaller copies. Videos and bursts stay as they are. When iPhone
   asks, tap Delete. If you didn't, tap **[Delete originals]** later.
3. Empty Recently Deleted in the Photos app to free the space.

## Don't lose your photos

- **After [optimg], the originals are only on your PC.** Before each [optimg], quit optimg on the PC, copy the storage folder
  to another disk and unplug that disk.
- **Don't change or delete files in the storage folder.**
- **Don't delete the iPhone app**: its record of your photos would be lost. A test version stops opening after 90 days at the
  latest. Update it in TestFlight.
- **Smaller copies can't be reverted** to the photo before your edits, and the depth of portraits can't be changed.
- **With iCloud Photos on, [optimg] also deletes the originals from iCloud** and your other Apple devices. This hasn't been
  tested.
- **Not backed up:** the Hidden album. On Android, also the trash, hidden folders, Secure Folder, and photos that are only in
  the cloud.

## Move the storage folder

1. Quit optimg and copy the whole storage folder, including the hidden folder `.optimg`.
2. Check that both folders have the same number of files and the same size.
3. Start optimg with the new folder: `python -m optimg E:\photos`. If it asks whether to change the storage folder, press
   Enter and check the path and the copy.

Don't use the old folder with optimg again, and don't delete it.

## What was tested

An iPhone 13 mini (iOS 18.7) and a Galaxy S26 (Android 17), each with a Windows PC and about 1,900 photos and videos. macOS and
Linux haven't been tested with a real iPhone.

## Develop

Install [mise](https://mise.jdx.dev/getting-started.html) on macOS or Linux and run `mise run bootstrap`. `mise tasks` lists
the other commands.

To install the app from source, set up Flutter for [iOS](https://docs.flutter.dev/platform-integration/ios/setup) or
[Android](https://docs.flutter.dev/platform-integration/android/setup) and run `mise exec -- flutter run --release` in
`apps/mobile`. For an iPhone, first choose your team and a bundle identifier of your own in Xcode.

- [CONTRIBUTING.md](CONTRIBUTING.md): before you open a pull request
- [SECURITY.md](SECURITY.md): how to report a security problem
- [docs/protocol.md](docs/protocol.md): how the phone and the PC talk to each other
- [docs/design.md](docs/design.md): decisions that protect the photos

## License

[MIT](LICENSE). The launch images come from Flutter's project template: Copyright The Flutter Authors,
[BSD 3-Clause](apps/mobile/ios/LICENSE-flutter-template.txt).
