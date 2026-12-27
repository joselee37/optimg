import 'dart:async';

import 'package:flutter/material.dart';
import 'package:optimg_core/optimg_core.dart';

import '../backup.dart';
import '../messages.dart';
import '../optimize.dart';
import '../pc_connection.dart';
import '../phone.dart';
import '../phone_record.dart';
import '../photos.dart';
import 'pair_screen.dart';

const _liveVideoKey = 'liveVideo';

const _checkingPhotos = 'Checking photos…';

class _Run {
  String step = 'Looking for the PC…';
  int? done, total;
  String? file;

  PcClient? pc;
  bool stopping = false;

  bool leftApp = false;

  final stopped = Completer<Never>()..future.ignore();

  void stop() {
    if (stopping) return;
    stopping = true;
    pc?.close();
    stopped.completeError(PcUnreachable());
  }

  void show(String step, [int? done, int? total]) {
    this.step = step;
    this.done = done;
    this.total = total;
    file = null;
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.photos,
    required this.record,
    required this.connection,
    required this.pc,
    required this.scanner,
    required this.keepScreenOn,
    required this.openSettings,
  });

  final Photos photos;
  final PhoneRecord record;
  final PcConnection connection;

  final PairedPc pc;
  final Scanner scanner;
  final Future<void> Function(bool on) keepScreenOn;
  final Future<void> Function() openSettings;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late final AppLifecycleListener _lifecycle;
  final _scroll = ScrollController();
  late String _pcName = widget.pc.pcName;
  late bool _pendingDeletion = (_countPending() ?? 0) > 0;
  LiveVideo _liveVideo = LiveVideo.shrink;
  bool _settling = false, _hasAccess = true;
  _Run? _run;
  Message? _message;

  bool get _canStart => !_settling && _hasAccess && _run == null;

  int? _countPending() {
    try {
      return widget.record.copied().length;
    } catch (_) {
      return null;
    }
  }

  void _updatePending() {
    if (_countPending() case final count?) _pendingDeletion = count > 0;
  }

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onPause: () => _run?.leftApp = true,
      onResume: () {
        if (!_hasAccess && !_settling) _settle();
      },
    );
    _readLiveVideo();
    _settle();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _readLiveVideo() async {
    final saved = await keychain.read(key: _liveVideoKey);
    if (!mounted) return;
    setState(
      () => _liveVideo = LiveVideo.values.asNameMap()[saved] ?? _liveVideo,
    );
  }

  void _chooseLiveVideo(LiveVideo? choice) {
    setState(() => _liveVideo = choice!);
    keychain.write(key: _liveVideoKey, value: choice!.name);
  }

  Future<void> _settle() async {
    setState(() => _settling = true);
    var access = true;
    Message? message;
    try {
      access = await settle(widget.photos, widget.record);
    } catch (e) {
      message = errorMessage(e);
    }
    if (!mounted) return;
    setState(() {
      _settling = false;
      _hasAccess = access;
      _message = message;
      _updatePending();
    });
  }

  Future<void> _start(Future<Message?> Function(_Run run) action) async {
    if (!_canStart) return;
    final run = _Run();
    setState(() {
      _run = run;
      _message = null;
    });
    _scroll.jumpTo(0);
    widget.keepScreenOn(true).ignore();
    Message? message;
    try {
      final connecting = widget.connection.connect();
      try {
        run.pc = await Future.any([connecting, run.stopped.future]);
      } on PcUnreachable {
        connecting.then((pc) => pc.close()).ignore();
        rethrow;
      }
      message = await action(run);
    } on PcUnreachable catch (e) {
      message = _withPending(
        run.stopping
            ? const Message(['Stopped.'])
            : run.leftApp
            ? leftAppMessage
            : errorMessage(e),
      );
    } on PhotoAccessMissing {
      _hasAccess = false;
    } catch (e) {
      message = _withPending(errorMessage(e));
    } finally {
      run.pc?.close();
      widget.keepScreenOn(false).ignore();
    }
    if (!mounted) return;
    setState(() {
      _run = null;
      _message = message;
      _updatePending();
    });
    _scroll.jumpTo(0);
  }

  Message _withPending(Message message) => switch (_countPending()) {
    null || 0 => message,
    final count => message.followedBy(pendingLine(count)),
  };

  void _show(_Run run, String step, [int? done, int? total]) {
    if (mounted) setState(() => run.show(step, done, total));
  }

  Future<Message?> _backUp(_Run run) async {
    _show(run, _checkingPhotos);
    final result = await Backup(widget.photos, run.pc!, widget.record).run(
      onProgress: (done, total) => _show(run, 'Backing up…', done, total),
      onSending: (sent, size) {
        final file = fileProgress(sent, size);
        if (mounted && file != run.file) setState(() => run.file = file);
      },
    );
    return backupMessage(result);
  }

  Future<Message?> _optimize(_Run run) async {
    final optimize = Optimize(widget.photos, run.pc!, widget.record);
    _show(
      run,
      _pendingDeletion ? 'Checking the originals on the PC…' : _checkingPhotos,
    );

    Future<bool> ask(Widget question) async {
      if (run.stopping) throw PcUnreachable();
      if (!mounted) return false;
      return await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (_) => question,
          ) ??
          false;
    }

    final result = await optimize.run(
      liveVideo: _liveVideo,
      confirmStart: (count) => ask(_StartQuestion(count, _liveVideo)),
      confirmPartial: (ready, total) => ask(
        _Question(
          text:
              'This iPhone only has space for ${number(ready)} of '
              '${counted(total, 'photo')}. Optimize now?',
          yes: 'Optimize',
        ),
      ),
      confirmWithoutVideos: (_) => ask(
        const _Question(
          text:
              "Optimize only the photos? There's no space to add the videos again, "
              "so they'll move ahead of the photos in Recents.",
          yes: 'Optimize photos',
        ),
      ),
      onProgress: (step, done, total) => switch (step) {
        OptimizeStep.making when done < total => _show(
          run,
          'Making smaller copies…',
          done,
          total,
        ),
        OptimizeStep.making => _show(run, 'Adding the copies…'),
        OptimizeStep.adding when done < total => _show(
          run,
          'Adding the copies…',
          done,
          total,
        ),
        OptimizeStep.checking when done < total => _show(
          run,
          'Checking the originals on the PC…',
          done,
          total,
        ),
        OptimizeStep.adding ||
        OptimizeStep.checking => _show(run, 'Deleting the originals…'),
      },
    );
    switch (result) {
      case final Replaced result:
        var left = 0;
        try {
          final (:photos, :videos, bursts: _) = await optimize.count();
          left = photos + videos;
        } catch (_) {}
        return replacedMessage(result, left: left);
      case final DeletionPending result:
        return pendingMessage(result);
      case LowSpace():
        return lowSpaceMessage;
      case NoAccess():
        throw PhotoAccessMissing();
      case Cancelled():
        return null;
    }
  }

  void _pairAgain() {
    if (_run != null) return;
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (context) => PairScreen(
          connection: widget.connection,
          scanner: widget.scanner,
          onPaired: () async {
            Navigator.pop(context);
            final pc = await widget.connection.saved();
            if (!mounted) return;
            setState(() {
              _pcName = pc!.pcName;
              _message = null;
            });
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final run = _run;
    return Scaffold(
      appBar: AppBar(
        title: const Text('optimg'),
        actions: [
          PopupMenuButton<void>(
            tooltip: 'Menu',
            enabled: run == null,
            itemBuilder: (_) => [
              PopupMenuItem(
                onTap: _pairAgain,
                child: const Text('Connect another PC'),
              ),
              if (isAndroid)
                const PopupMenuItem(
                  onTap: ChannelPhotos.openPrivacyPolicy,
                  child: Text('Privacy policy'),
                ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          controller: _scroll,
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 24,
            children: [
              Text('PC: $_pcName'),
              if (run != null) _Progress(run, onStop: () => setState(run.stop)),
              if (_settling) const Text('Checking the last run…'),
              if (!_hasAccess) ...[
                Text(
                  isAndroid
                      ? 'optimg needs access to all your photos and videos.'
                      : 'optimg needs access to all your photos.',
                ),
                FilledButton.tonal(
                  onPressed: widget.openSettings,
                  child: const Text('Open Settings'),
                ),
              ],
              if (_message case final message?) ...[
                MessageView(message),
                if (message.pairAgain)
                  FilledButton.tonal(
                    onPressed: _pairAgain,
                    child: const Text('Scan QR code'),
                  ),
              ],
              _Action(
                name: 'backup',
                effect: 'Saves the originals to the PC.',
                onPressed: _canStart ? () => _start(_backUp) : null,
              ),
              if (!isAndroid) ...[
                _Action(
                  name: _pendingDeletion ? 'Delete originals' : 'optimg',
                  effect: _pendingDeletion
                      ? 'Deletes the replaced originals from this iPhone.'
                      : 'Replaces backed-up photos on this iPhone with smaller '
                            'copies.',
                  onPressed: _canStart ? () => _start(_optimize) : null,
                ),
                _LiveVideoChoice(
                  _liveVideo,
                  onChanged: run == null ? _chooseLiveVideo : null,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({
    required this.name,
    required this.effect,
    required this.onPressed,
  });

  final String name, effect;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 8,
    children: [
      FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          padding: const EdgeInsets.all(16),
          textStyle: Theme.of(context).textTheme.titleLarge,
        ),
        child: Text(name),
      ),
      Text(effect),
    ],
  );
}

class _Progress extends StatelessWidget {
  const _Progress(this.run, {required this.onStop});

  final _Run run;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final _Run(:step, :done, :total, :file, :stopping) = run;
    final hasNumbers = !stopping && total != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Semantics(
          liveRegion: true,
          child: Text(
            stopping ? 'Stopping…' : step,
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        LinearProgressIndicator(
          value: hasNumbers && total > 0 ? done! / total : null,
        ),
        if (hasNumbers) Text('${number(done!)} / ${number(total)}'),
        if (hasNumbers && file != null) Text(file),
        const Text("Keep optimg open until it's done."),
        if (!stopping)
          OutlinedButton(onPressed: onStop, child: const Text('Stop')),
      ],
    );
  }
}

String _liveVideoName(LiveVideo choice) => switch (choice) {
  LiveVideo.shrink => 'Make smaller',
  LiveVideo.drop => 'Remove',
  LiveVideo.keep => 'Keep as is',
};

class _LiveVideoChoice extends StatelessWidget {
  const _LiveVideoChoice(this.choice, {required this.onChanged});

  final LiveVideo choice;
  final void Function(LiveVideo?)? onChanged;

  @override
  Widget build(BuildContext context) => RadioGroup<LiveVideo>(
    groupValue: choice,
    onChanged: onChanged ?? (_) {},
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Live Photo videos',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        for (final value in LiveVideo.values)
          RadioListTile(
            value: value,
            enabled: onChanged != null,
            contentPadding: EdgeInsets.zero,
            title: Text(_liveVideoName(value)),
            subtitle: value == LiveVideo.drop
                ? const Text('Live Photos become still photos.')
                : null,
          ),
      ],
    ),
  );
}

class _StartQuestion extends StatelessWidget {
  const _StartQuestion(this.count, this.liveVideo);

  final OptimizeCount count;
  final LiveVideo liveVideo;

  @override
  Widget build(BuildContext context) {
    final (:photos, :videos, :bursts) = count;
    final items = [
      if (photos > 0) counted(photos, 'photo'),
      if (videos > 0) counted(videos, 'video'),
    ].join(' and ');
    return _Question(
      title: photos > 0 ? 'Optimize $items?' : 'Add $items again?',
      paragraphs: [
        [
          if (videos > 0)
            "Videos aren't made smaller, only added again to keep the order "
                'in Recents.',
          if (photos > 0) 'Live Photo videos: ${_liveVideoName(liveVideo)}',
          if (bursts > 0) "${counted(bursts, 'burst photo')} won't change.",
        ],
        const [
          'The originals will be deleted from this iPhone. The only copy will '
              'be on the PC, so make another copy.',
          "If iCloud Photos is on, they'll also be deleted from iCloud and "
              "your other Apple devices. optimg hasn't been tested with it.",
        ],
      ],
      yes: photos > 0 ? 'Optimize' : 'Add again',
    );
  }
}

class _Question extends StatelessWidget {
  const _Question({
    this.title,
    this.text,
    this.paragraphs = const [],
    required this.yes,
  });

  final String? title, text;
  final List<List<String>> paragraphs;
  final String yes;

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: title == null ? null : Text(title!),
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 16,
      children: [
        if (text case final text?) Text(text),
        for (final lines in paragraphs)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 4,
            children: [for (final line in lines) Text(line)],
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('Cancel'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context, true),
        child: Text(yes),
      ),
    ],
  );
}
