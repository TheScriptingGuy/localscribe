import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/ai_config.dart';

/// The low-battery warning choices (percent; 0 = off) and the default.
const plaudLowBatteryChoices = [0, 10, 20, 30];
const defaultPlaudLowBatteryPercent = 20;

/// App-wide settings, persisted to shared_preferences. Notifies listeners so
/// the Options screen and services stay in sync.
class Settings extends ChangeNotifier {
  static const _key = 'settings_v1';

  TranscriptionConfig transcription;
  NoteAiConfig noteAi;
  SpeakerConfig speakers;

  /// Default output language for notes ('auto' = follow transcript).
  String noteLanguage;

  /// Light, dark or follow the system.
  ThemeMode themeMode;

  /// Show rolling captions while recording (on-device transcription only).
  bool liveCaptions;

  /// Plaud: fast transfer over the recorder's WiFi is the default way to sync.
  bool plaudFastTransfer;

  /// Plaud: sync a nearby paired recorder when the app opens.
  bool plaudAutoSync;

  /// Plaud: warn after a sync when the recorder's battery is at or below this
  /// percentage. 0 = off.
  int plaudLowBatteryPercent;

  Settings({
    TranscriptionConfig? transcription,
    NoteAiConfig? noteAi,
    SpeakerConfig? speakers,
    this.noteLanguage = 'auto',
    this.themeMode = ThemeMode.system,
    this.liveCaptions = true,
    this.plaudFastTransfer = true,
    this.plaudAutoSync = false,
    this.plaudLowBatteryPercent = defaultPlaudLowBatteryPercent,
  })  : transcription = transcription ?? TranscriptionConfig(),
        noteAi = noteAi ?? NoteAiConfig(),
        speakers = speakers ?? SpeakerConfig();

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['transcription'] != null) {
        transcription = TranscriptionConfig.fromJson(
            Map<String, dynamic>.from(j['transcription']));
      }
      if (j['noteAi'] != null) {
        noteAi = NoteAiConfig.fromJson(Map<String, dynamic>.from(j['noteAi']));
      }
      if (j['speakers'] != null) {
        speakers =
            SpeakerConfig.fromJson(Map<String, dynamic>.from(j['speakers']));
      }
      noteLanguage = j['noteLanguage'] ?? 'auto';
      liveCaptions = j['liveCaptions'] ?? true;
      plaudFastTransfer = j['plaudFastTransfer'] ?? true;
      plaudAutoSync = j['plaudAutoSync'] ?? false;
      final low = j['plaudLowBatteryPercent'];
      plaudLowBatteryPercent = plaudLowBatteryChoices.contains(low)
          ? low as int
          : defaultPlaudLowBatteryPercent;
      themeMode = ThemeMode.values.firstWhere(
          (m) => m.name == j['themeMode'],
          orElse: () => ThemeMode.system);
    } catch (_) {
      // Ignore corrupt settings.
    }
    notifyListeners();
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode({
        'transcription': transcription.toJson(),
        'noteAi': noteAi.toJson(),
        'speakers': speakers.toJson(),
        'noteLanguage': noteLanguage,
        'themeMode': themeMode.name,
        'liveCaptions': liveCaptions,
        'plaudFastTransfer': plaudFastTransfer,
        'plaudAutoSync': plaudAutoSync,
        'plaudLowBatteryPercent': plaudLowBatteryPercent,
      }),
    );
    notifyListeners();
  }
}
