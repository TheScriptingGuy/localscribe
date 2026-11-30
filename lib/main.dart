import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'services/audio/recording_service.dart';
import 'services/ble/plaud_credentials.dart';
import 'services/ble/plaud_sync_controller.dart';
import 'services/library/recording_store.dart';
import 'services/models/llm_models.dart';
import 'services/models/speaker_models.dart';
import 'services/models/whisper_models.dart';
import 'services/notes/note_jobs.dart';
import 'services/templates/template_repository.dart';
import 'services/transcription/transcription_jobs.dart';
import 'settings/settings.dart';
import 'ui/device_record_screen.dart';
import 'ui/plaud_devices_screen.dart';
import 'ui/plaud_import_screen.dart';
import 'ui/record_screen.dart';
import 'ui/recordings_screen.dart';
import 'ui/templates_screen.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
        ['pyannote segmentation 3.0', 'WeSpeaker ResNet34-LM'],
        speakerModelAttribution);
  });

  // Release builds can't write Dart errors to logcat, so persist any unhandled
  // Flutter error to app-private external storage (readable via adb).
  FlutterError.onError = (details) {
    _persistError('${details.exceptionAsString()}\n${details.stack ?? ''}');
    FlutterError.presentError(details);
  };
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    _persistError('$error\n$stack');
    return false;
  };

  RecordingService.init();

  final settings = Settings();
  await settings.load();

  final templates = TemplateRepository();
  await templates.load();

  final recordings = RecordingStore();
  await recordings.load();

  final models = WhisperModelManager();
  await models.load();

  final speakerModels = SpeakerModelManager();
  await speakerModels.load();

  final llmModels = LlmModelManager();
  await llmModels.load();

  final plaudCredentials = PlaudCredentials();
  await plaudCredentials.load();

  final plaudSync = PlaudSyncController(
      credentials: plaudCredentials, store: recordings, settings: settings);

  runApp(LocalScribeApp(
    settings: settings,
    plaudSync: plaudSync,
    templates: templates,
    recordings: recordings,
    models: models,
    speakerModels: speakerModels,
    llmModels: llmModels,
    plaudCredentials: plaudCredentials,
    jobs: TranscriptionJobs(
      store: recordings,
      settings: settings,
      models: models,
      speakerModels: speakerModels,
    ),
    noteJobs: NoteJobs(
      store: recordings,
      settings: settings,
      templates: templates,
      llmModels: llmModels,
    ),
  ));
}

void _persistError(String s) {
  try {
    File('/sdcard/Android/data/ai.localscribe.localscribe/files/plaud_error.txt')
        .writeAsStringSync(s, flush: true);
  } catch (_) {/* best-effort only */}
}

class LocalScribeApp extends StatelessWidget {
  final Settings settings;
  final TemplateRepository templates;
  final RecordingStore recordings;
  final WhisperModelManager models;
  final SpeakerModelManager speakerModels;
  final LlmModelManager llmModels;
  final PlaudCredentials plaudCredentials;
  final PlaudSyncController plaudSync;
  final TranscriptionJobs jobs;
  final NoteJobs noteJobs;

  const LocalScribeApp({
    super.key,
    required this.settings,
    required this.templates,
    required this.recordings,
    required this.models,
    required this.speakerModels,
    required this.llmModels,
    required this.plaudCredentials,
    required this.plaudSync,
    required this.jobs,
    required this.noteJobs,
  });

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: settings),
        ChangeNotifierProvider.value(value: templates),
        ChangeNotifierProvider.value(value: recordings),
        ChangeNotifierProvider.value(value: models),
        ChangeNotifierProvider.value(value: speakerModels),
        ChangeNotifierProvider.value(value: llmModels),
        ChangeNotifierProvider.value(value: plaudCredentials),
        ChangeNotifierProvider.value(value: plaudSync),
        ChangeNotifierProvider.value(value: jobs),
        ChangeNotifierProvider.value(value: noteJobs),
      ],
      child: Consumer<Settings>(
        builder: (context, s, _) => MaterialApp(
          title: 'LocalScribe',
          debugShowCheckedModeBanner: false,
          theme: buildTheme(Brightness.light),
          darkTheme: buildTheme(Brightness.dark),
          themeMode: s.themeMode,
          home: const RootShell(),
        ),
      ),
    );
  }
}

class RootShell extends StatefulWidget {
  const RootShell({super.key});

  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell> with WidgetsBindingObserver {
  int _index = 0;
  StreamSubscription<String>? _notices;

  static const _pages = [RecordingsScreen(), TemplatesScreen()];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final sync = context.read<PlaudSyncController>();
    // Short messages from a sync (low battery, an auto-sync that failed): a
    // snackbar, never a dialog.
    _notices = sync.notices.listen((text) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));
    });
    // Cold start counts as coming to the foreground.
    WidgetsBinding.instance
        .addPostFrameCallback((_) => unawaited(sync.autoSyncOnOpen()));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _notices?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(context.read<PlaudSyncController>().autoSyncOnOpen());
    }
  }

  Future<void> _newRecording() async {
    final cred = context.read<PlaudCredentials>();
    // Recorders on every signed-in account that holds a key.
    final recorders = <PlaudDeviceCred>[
      for (final a in cred.accounts)
        if (a.isConfigured) ...a.devices,
    ];
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _SheetAction(
                icon: Icons.mic_none,
                title: 'Record',
                subtitle: 'Capture with the phone microphone',
                onTap: () => Navigator.pop(ctx, 'record'),
              ),
              if (recorders.isNotEmpty)
                _SheetAction(
                  icon: Icons.settings_remote_outlined,
                  title: recorders.length == 1
                      ? 'Record on ${recorders.first.name}'
                      : 'Record on Plaud',
                  subtitle: 'Start your Plaud recorder from here, with highlights',
                  onTap: () => Navigator.pop(ctx, 'device'),
                ),
              _SheetAction(
                icon: Icons.upload_file_outlined,
                title: 'Import audio',
                subtitle: 'MP3, M4A, WAV and other audio files',
                onTap: () => Navigator.pop(ctx, 'import'),
              ),
              _SheetAction(
                icon: Icons.bluetooth_outlined,
                title: 'Plaud devices',
                subtitle: 'Pair and sync recordings from your Plaud recorders',
                onTap: () => Navigator.pop(ctx, 'plaud'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (choice == 'device') {
      final dev = recorders.length == 1
          ? recorders.first
          : await _pickRecorder(recorders);
      if (dev != null && mounted) {
        Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => DeviceRecordScreen(device: dev)));
      }
      return;
    }
    switch (choice) {
      case 'record':
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const RecordScreen()));
      case 'import':
        await importAudio(context);
      case 'plaud':
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const PlaudDevicesScreen()));
    }
  }

  /// Which recorder to record on, when more than one is paired.
  Future<PlaudDeviceCred?> _pickRecorder(List<PlaudDeviceCred> recorders) {
    final cred = context.read<PlaudCredentials>();
    final multi = cred.accounts.length > 1;
    return showModalBottomSheet<PlaudDeviceCred>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text('Which recorder?',
                      style: Theme.of(ctx).textTheme.titleLarge),
                ),
                for (final d in recorders)
                  _SheetAction(
                    icon: Icons.settings_remote_outlined,
                    title: d.name,
                    subtitle: multi
                        ? 'Serial ${d.serial} · '
                            '${cred.accountFor(d.serial)?.fullLabel ?? ''}'
                        : 'Serial ${d.serial}',
                    onTap: () => Navigator.pop(ctx, d),
                  ),
              ],
            ),
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(children: [
        Expanded(child: IndexedStack(index: _index, children: _pages)),
        const _SyncChip(),
      ]),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerDocked,
      floatingActionButton: _NewButton(onPressed: _newRecording),
      bottomNavigationBar: BottomAppBar(
        color: context.colors.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        height: 64,
        padding: EdgeInsets.zero,
        child: Row(
          children: [
            Expanded(
              child: IconButton(
                tooltip: 'Library',
                iconSize: 30,
                icon: Icon(_index == 0 ? Icons.folder : Icons.folder_outlined),
                onPressed: () => setState(() => _index = 0),
              ),
            ),
            const SizedBox(width: 96),
            Expanded(
              child: IconButton(
                tooltip: 'Templates',
                iconSize: 30,
                icon: Icon(_index == 1 ? Icons.widgets : Icons.widgets_outlined),
                onPressed: () => setState(() => _index = 1),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Progress strip shown above the bottom bar while a recorder sync runs, so
/// an auto-sync (or one left running) is visible from any screen. Tap opens
/// the sync screen; the cross cancels.
class _SyncChip extends StatelessWidget {
  const _SyncChip();

  @override
  Widget build(BuildContext context) {
    final c = context.watch<PlaudSyncController>();
    if (!c.busy) return const SizedBox.shrink();
    final dev = c.device;
    return AnimatedBuilder(
      animation: c.session,
      builder: (context, _) {
        final text =
            plaudSyncChipText(c.session, checkingBattery: c.checkingBattery);
        return Material(
          color: context.colors.fill,
          child: InkWell(
            onTap: dev == null
                ? null
                : () => Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => PlaudImportScreen(serial: dev.serial))),
            child: Padding(
              // Bottom padding keeps the text clear of the "+" button, which
              // sticks up from the bar below.
              padding: const EdgeInsets.fromLTRB(16, 6, 4, 42),
              child: Row(children: [
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    '${dev?.name ?? 'Recorder'} · $text',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (c.syncing)
                  IconButton(
                    tooltip: 'Cancel sync',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: c.session.cancelRequested ? null : c.cancel,
                  ),
              ]),
            ),
          ),
        );
      },
    );
  }
}

/// The round black "+" that sits on the bottom bar's edge.
class _NewButton extends StatelessWidget {
  final VoidCallback onPressed;
  const _NewButton({required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'New recording',
      child: Material(
        color: context.colors.text,
        shape: CircleBorder(
            side: BorderSide(color: context.colors.surface, width: 5)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox(
            width: 72,
            height: 72,
            child: Icon(Icons.add, color: context.colors.inverse, size: 34),
          ),
        ),
      ),
    );
  }
}

class _SheetAction extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  const _SheetAction({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: CircleAvatar(
        radius: 24,
        backgroundColor: context.colors.fill,
        foregroundColor: context.colors.text,
        child: Icon(icon),
      ),
      title: Text(title,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle),
      onTap: onTap,
    );
  }
}
