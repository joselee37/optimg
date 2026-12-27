# Decisions that protect the photos

This page keeps the decisions whose loss in a later change could destroy photos, let another device in, or stop the program.

## Deleting originals from the phone

- An original is deleted only if it hasn't changed since the backup, the PC confirms all its files, and its copy is in the
  photo library. If any of this is uncertain, the original stays. An item without files or hashes is never confirmed.
- Originals left from an earlier run are read again on the PC (`verify`) and asked about once more (`check`) right before
  the deletion. `check` can't see damage that keeps the size, and files can disappear while `verify` reads for minutes.
- The time recorded for a photo is the one read before the export, in microseconds. With a later or rounded time, a photo
  that changed meanwhile would look backed up.
- `backup` sends changed originals that wait for deletion but doesn't touch their records. A new time would hide the change,
  and `optimg` would delete the original.
- Records of photos the PC lost are marked for another look, not deleted. Otherwise an edited copy could be linked to an
  original the user restored, and that original would be deleted.
- Deleting a burst's main photo deletes the whole burst, and iOS can choose another main photo while its dialog is open. So a
  burst is only backed up, and deleted only if every photo of it was given. Hidden photos of a burst don't
  show up unless they are asked for, so the check before the deletion asks for them. Copies lose the burst number, or they
  would be deleted with the original's burst.
- Only access to all photos is accepted. With selected photos, the missing ones would look deleted or already backed up.

## Adding copies on the phone

- Copies are registered on the PC before they are added. If the app closes in between, they would be backed up as originals.
  A hash that also belongs to an original is never registered, because the PC would no longer confirm that original.
- iOS can finish adding after the app was closed. So the new ids are written inside the change block, a failed write rejects
  the whole change, and every start matches the ids again with `lastAdded`.
- Prepared copies are moved in and out as whole folders, so that a Live Photo without its video is never used. iOS takes the
  files it is given even if adding fails, so it gets clones.
- Copies aren't added to shared albums, where other people would see them.
- Items are added 500 at a time, because 5,000 at once failed on an iPhone.

## Reading photos on Android

- Android removes the position from a photo it gives to an app, without an error. So originals are only read with
  `setRequireOriginal`, which fails instead, and no backup starts without the permission `ACCESS_MEDIA_LOCATION`.
- With "Select photos", Android gives a list that looks complete but isn't. It counts as no access.
- `modifiedAt` is `GENERATION_MODIFIED`, not a time: the modification time counts seconds, and an edit can keep it.
- MediaStore can start over and give the ids and generations of old photos to new ones. So an id contains the version of its
  volume. Otherwise a new photo could look backed up.
- MediaStore misses a change that keeps the size and the second. The app deletes nothing on Android. Before it may, the files
  have to be read and compared again.
- The record and the token are left out of Android's backup and of the transfer to another phone. The PC would take both phones
  for one, and the record would describe the photos of the other.
- The app targets API 36. From 37 on it can't find the PC without asking for `ACCESS_LOCAL_NETWORK`.

## Saving on the PC

- Finished files are never overwritten, moved or deleted: each may be the only original. A name is first reserved with an
  empty file, because another program can create the same name in between.
- The order is: flush the file, move it, flush the folder, write the record, answer. The phone may delete the original right
  after the answer. On macOS only `F_FULLFSYNC` and SQLite's `fullfsync` reach the disk; Windows can't flush a folder, so the
  move itself is written through.
- A missing storage folder is waited for, never created. Files written into the empty mount folder of an unplugged disk are
  hidden once the disk is back.
- `.optimg` is checked before and after every operation. When a disk disappears, its files look deleted one by one, and
  writing to the lost record file can succeed without an error.
- Before a new photo takes a name, the record of a deleted photo with that name is removed, or it would point to the new
  photo. The old file must be certainly gone: Python also reports an unreachable network disk as "file not found", so on
  Windows only error numbers 2 and 3 count.
- When verifying fails to read a file, its record stays. When the file is damaged or gone, the record is deleted, so that the
  phone sends the original again.
- Windows' rules for names apply on every system, and names that differ only in case or composed letters count as equal,
  because the storage folder may move to another system. A name that starts with `._` gets a `_` in front, because macOS
  overwrites `._x` on an exFAT disk when it saves `x`.
- The lock file is taken before anything else is read. A second program would delete files that are being received.
- Only one thread opens and closes the store and the server, or the server could use a store that is already closed.

## Keeping other devices out

- Only the certificate fingerprint from the QR code is trusted, without public authorities or a proxy. A certificate signed
  by an authority would skip the fingerprint check.
- The token stays in this phone's keychain. On a second phone, the PC would take both for one.
- The `optimg://` address isn't registered as a link, because a web page could connect the phone to a stranger's PC.
- Every address found is asked before it is used, because another device can have the PC's old address.
- Wrong pairing codes aren't counted. The code is too long to guess, and a limit would let any device on the Wi-Fi make the
  code on the screen invalid.
- A request whose body length is uncertain gets 400 and the connection is closed. Leftover bytes could be read as the next
  request, with the phone's rights.
- Connections, header size and waiting time are limited for devices without a token. Without a limit, one device could use up
  the files the program may have open.
- Answers with an error carry only a status code, and a damaged `server.json` is reported without the original error: they
  could contain paths or the private key. The damaged file is never replaced, or every phone would have to connect again.

## Running on every supported system

- Smart App Control on Windows blocks unsigned compiled files. So `install.py` builds zeroconf without Cython, ignores pip's
  cache, and puts all packages in `pc/packages`. When raising zeroconf, compare `requirements-build.txt` with what its
  `pyproject.toml` asks for; pip doesn't.
- After installing on Windows, the permissions of `packages/*` are reset, or a normal user can't read packages that an
  administrator installed.
- `install.py` and `optimg/__init__.py` can be read by old Python versions up to the version check. Otherwise the user sees a
  syntax error instead of the reason.
- Ctrl+C only sets a flag, because an exception could interrupt a save anywhere. A second one ends the program at once, in
  case a stuck network disk keeps it from ending. Waits are short: on Windows, Ctrl+C may not reach an endless one.
- Windows is kept awake until an hour after the last request: the phone sends nothing while it adds copies and deletes the
  originals afterwards. One lasting thread asks for it, because the state ends with the thread.
- The PC announces itself with a host name of its own. With the PC's name, the system could rename the PC.
