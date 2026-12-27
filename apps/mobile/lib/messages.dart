import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:sqlite3/sqlite3.dart';

import 'backup.dart';
import 'optimize.dart';
import 'pc_connection.dart';
import 'phone.dart';

class Message {
  const Message(this.lines, {this.code, this.pairAgain = false});

  final List<String> lines;

  final String? code;

  final bool pairAgain;

  Message followedBy(String line) =>
      Message([...lines, line], code: code, pairAgain: pairAgain);
}

class MessageView extends StatelessWidget {
  const MessageView(this.message, {super.key});

  final Message message;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Card.filled(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            for (final line in message.lines) Text(line),
            if (message.code case final code?)
              Text(code, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    ),
  );
}

String get _phone => isAndroid ? 'phone' : 'iPhone';

String number(int n) =>
    '$n'.replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');

String counted(int n, String noun) => '${number(n)} $noun${n == 1 ? '' : 's'}';

const _largeFile = 100000000;

String? fileProgress(int sent, int size) =>
    size < _largeFile ? null : 'This file: ${_bytes(sent)} of ${_bytes(size)}';

String _bytes(int n) =>
    n < 1000000000 ? '${n ~/ 1000000} MB' : '${(n ~/ 100000000) / 10} GB';

Message errorMessage(Object error) => switch (error) {
  PcUnreachable() when isAndroid => const Message([
    "Can't find the PC. Open optimg there and use the same Wi-Fi.",
  ]),
  PcUnreachable() => const Message([
    "Can't find the PC. Open optimg there, use the same Wi-Fi, and allow "
        'Local Network for optimg in Settings.',
  ]),
  PcNotTrusted() => Message([
    "This $_phone and the PC don't recognize each other. Scan the QR code on "
        'the PC.',
  ], pairAgain: true),
  PairingRefused() => const Message([
    'This QR code was already used. Scan the new one on the PC.',
  ]),
  NotOurQrCode() => const Message(["This isn't a QR code from optimg."]),
  PcStoreMissing() => const Message([
    "The PC can't find the storage folder. If it's on an external disk, "
        'connect the disk.',
  ]),
  DiskFull() => const Message(['The disk with the storage folder is full.']),
  UnexpectedStatus() => const Message([
    'An error occurred on the PC. Restart optimg there.',
  ]),
  _ when _isPhoneFull(error) && isAndroid => const Message([
    'This phone is out of space. Free up some space.',
  ]),
  _ when _isPhoneFull(error) => const Message([
    'This iPhone is out of space. Empty Recently Deleted in Photos.',
  ]),
  _ => Message(const ['An unexpected error occurred.'], code: _codeOf(error)),
};

bool _isPhoneFull(Object error) => const {
  'PHPhotosErrorDomain 3305',
  'NSCocoaErrorDomain 640',
  'NSPOSIXErrorDomain 28',
  'ENOSPC',
  'SQLite 13',
}.contains(_codeOf(error));

const leftAppMessage = Message([
  'The connection was lost when you left the app. Start again to continue.',
]);

String _codeOf(Object error) => switch (error) {
  PlatformException(:final code) => code,
  SqliteException(:final extendedResultCode) => 'SQLite $extendedResultCode',
  _ => '${error.runtimeType}',
};

Message backupMessage(BackupResult result) {
  final reasons = <SkipReason, int>{};
  for (final photo in result.skipped) {
    reasons.update(photo.reason, (n) => n + 1, ifAbsent: () => 1);
  }
  return Message([
    if (result.saved > 0)
      'Saved ${counted(result.saved, 'item')} to the PC.'
    else if (result.skipped.isEmpty)
      'Nothing new to back up.',
    if (result.skipped.isNotEmpty) ...[
      "${counted(result.skipped.length, 'item')} couldn't be backed up.",
      for (final reason in SkipReason.values)
        if (reasons[reason] case final count?)
          '${_reason(reason)}: ${number(count)}',
    ],
  ]);
}

String _reason(SkipReason reason) => switch (reason) {
  SkipReason.unavailable when isAndroid => 'Changed or deleted',
  SkipReason.unavailable => 'Changed or not downloaded from iCloud',
  SkipReason.phoneFull => 'Not enough space on this $_phone',
  SkipReason.unreadable => 'Not readable on this $_phone',
  SkipReason.contentMismatch => 'Changed while being sent',
  SkipReason.pcError => 'Error on the PC',
};

const lowSpaceMessage = Message([
  'This iPhone has less than 1 GB free. Empty Recently Deleted in Photos.',
]);

Message replacedMessage(Replaced result, {required int left}) {
  final lines = [
    if (result.count > 0)
      'Optimized ${counted(result.count, 'item')}. Empty Recently Deleted in '
          'Photos to free up the space. Check it first: other photos you '
          'deleted are in there too.',
    ..._restLines(result.keptAsIs, result.notVerified, result.failed),
    if (left > 0 && result.failed == 0)
      'There are more photos to optimize. Tap optimg again.',
  ];
  return Message(
    lines.isEmpty
        ? const ['Nothing to optimize. For new photos, tap backup first.']
        : lines,
  );
}

String pendingLine(int originals) =>
    'The copies were added, but this iPhone still has '
    '${counted(originals, 'original')}. Tap Delete originals.';

Message pendingMessage(DeletionPending result) => Message([
  pendingLine(result.count),
  ..._restLines(result.keptAsIs, result.notVerified, result.failed),
]);

List<String> _restLines(int keptAsIs, int notVerified, int failed) => [
  if (keptAsIs > 0) '${counted(keptAsIs, 'item')} stayed the same size.',
  if (notVerified > 0)
    "The PC doesn't have a good copy of ${counted(notVerified, 'item')}, so "
        "${notVerified == 1 ? "it wasn't" : "they weren't"} replaced. "
        'Tap backup to save ${notVerified == 1 ? 'it' : 'them'} again.',
  if (failed > 0) "${counted(failed, 'item')} couldn't be optimized.",
];
