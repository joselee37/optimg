import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'messages.dart';
import 'pc_connection.dart';
import 'phone_record.dart';
import 'photos.dart';
import 'screens/home_screen.dart';
import 'screens/pair_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final photos = ChannelPhotos();
  final testQr = kDebugMode ? await photos.testQr() : null;
  runApp(
    OptimgApp(
      photos: photos,
      openRecord: () async =>
          PhoneRecord.open('${await photos.appFolder()}/record.db'),
      connection: PcConnection(),
      scanner: (onScan) => switch (testQr) {
        null => _Camera(onScan, openSettings: photos.openSettings),
        final qr => TextButton(
          onPressed: () => onScan(qr),
          child: const Text('Test QR code'),
        ),
      },
      keepScreenOn: (on) => WakelockPlus.toggle(enable: on),
      openSettings: photos.openSettings,
    ),
  );
}

String? qrText(BarcodeCapture capture) => capture.barcodes
    .where((barcode) => barcode.format == BarcodeFormat.qrCode)
    .firstOrNull
    ?.rawValue;

class _Camera extends StatefulWidget {
  const _Camera(this.onScan, {required this.openSettings});

  final void Function(String text) onScan;
  final Future<void> Function() openSettings;

  @override
  State<_Camera> createState() => _CameraState();
}

class _CameraState extends State<_Camera> {
  late final AppLifecycleListener _lifecycle;
  bool _inSettings = false;
  int _starts = 0;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (!_inSettings) return;
        _inSettings = false;
        setState(() => _starts++);
      },
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _openSettings() {
    _inSettings = true;
    widget.openSettings();
  }

  @override
  Widget build(BuildContext context) => MobileScanner(
    key: ValueKey(_starts),
    onDetect: (capture) {
      if (qrText(capture) case final text?) widget.onScan(text);
    },
    errorBuilder: (_, _) => SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          const Text("optimg can't use the camera. Allow it in Settings."),
          FilledButton.tonal(
            onPressed: _openSettings,
            child: const Text('Open Settings'),
          ),
        ],
      ),
    ),
  );
}

class OptimgApp extends StatefulWidget {
  const OptimgApp({
    super.key,
    required this.photos,
    required this.openRecord,
    required this.connection,
    required this.scanner,
    required this.keepScreenOn,
    required this.openSettings,
  });

  final Photos photos;
  final Future<PhoneRecord> Function() openRecord;
  final PcConnection connection;
  final Scanner scanner;
  final Future<void> Function(bool on) keepScreenOn;
  final Future<void> Function() openSettings;

  @override
  State<OptimgApp> createState() => _OptimgAppState();
}

class _OptimgAppState extends State<OptimgApp> {
  PhoneRecord? _record;
  bool _ready = false;
  PairedPc? _pc;
  Message? _error;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    setState(() => _error = null);
    try {
      _record ??= await widget.openRecord();
      final pc = await widget.connection.saved();
      if (!mounted) return;
      setState(() {
        _ready = true;
        _pc = pc;
      });
    } catch (e) {
      if (mounted) setState(() => _error = errorMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'optimg',
    theme: ThemeData(),
    darkTheme: ThemeData.dark(),
    home: switch ((_error, _ready ? _record : null, _pc)) {
      (final error?, _, _) => Scaffold(
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 16,
              children: [
                MessageView(error),
                FilledButton(onPressed: _open, child: const Text('Try again')),
              ],
            ),
          ),
        ),
      ),
      (_, null, _) => const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      ),
      (_, _, null) => PairScreen(
        connection: widget.connection,
        scanner: widget.scanner,
        onPaired: _open,
      ),
      (_, final record?, final pc?) => HomeScreen(
        photos: widget.photos,
        record: record,
        connection: widget.connection,
        pc: pc,
        scanner: widget.scanner,
        keepScreenOn: widget.keepScreenOn,
        openSettings: widget.openSettings,
      ),
    },
  );
}
