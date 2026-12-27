import 'package:flutter/material.dart';

import '../messages.dart';
import '../pc_connection.dart';
import '../phone.dart';
import '../photos.dart';

typedef Scanner = Widget Function(void Function(String text) onScan);

class PairScreen extends StatefulWidget {
  const PairScreen({
    super.key,
    required this.connection,
    required this.scanner,
    required this.onPaired,
  });

  final PcConnection connection;
  final Scanner scanner;
  final VoidCallback onPaired;

  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> {
  bool _pairing = false;
  Message? _error;

  Future<void> _pair(String text) async {
    if (_pairing || _error != null) return;
    setState(() => _pairing = true);
    Message? error;
    try {
      await widget.connection.pair(text);
    } catch (e) {
      error = errorMessage(e);
    }
    if (!mounted) return;
    setState(() {
      _pairing = false;
      _error = error;
    });
    if (error == null) widget.onPaired();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_pairing,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('Connect a PC'),
        leading: Navigator.canPop(context)
            ? IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back),
                onPressed: () => Navigator.maybePop(context),
              )
            : null,
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 16,
            children: [
              const Text('Open optimg on the PC and scan its QR code.'),
              if (_error case final error?) ...[
                MessageView(error),
                FilledButton(
                  onPressed: () => setState(() => _error = null),
                  child: const Text('Scan again'),
                ),
              ] else if (_pairing) ...[
                const Center(child: CircularProgressIndicator()),
                Text(
                  isAndroid
                      ? 'Connecting…'
                      : 'Connecting… If iPhone asks about local networks, tap '
                            'Allow.',
                ),
              ] else
                AspectRatio(aspectRatio: 1, child: widget.scanner(_pair)),
              if (isAndroid)
                const TextButton(
                  onPressed: ChannelPhotos.openPrivacyPolicy,
                  child: Text('Privacy policy'),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
