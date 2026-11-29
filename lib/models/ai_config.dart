// Configuration for the two AI pipelines (transcription + note/chat).
// Each pipeline is either on-device or pointed at a custom API URL.

/// Which wire protocol a remote chat/note endpoint speaks.
enum ChatApiFlavor {
  /// OpenAI-compatible `/chat/completions` — also Ollama, LM Studio,
  /// llama.cpp server, vLLM, LocalAI, OpenRouter, Groq, …
  openai,

  /// Anthropic `/v1/messages`.
  anthropic,
}

extension ChatApiFlavorLabel on ChatApiFlavor {
  String get label => switch (this) {
        ChatApiFlavor.openai => 'OpenAI-compatible',
        ChatApiFlavor.anthropic => 'Anthropic (Claude)',
      };
}

/// Remote chat/note endpoint: base URL + key + model + flavor.
class RemoteChatConfig {
  String baseUrl;
  String apiKey;
  String model;
  ChatApiFlavor flavor;

  RemoteChatConfig({
    this.baseUrl = 'https://api.openai.com/v1',
    this.apiKey = '',
    this.model = 'gpt-4o-mini',
    this.flavor = ChatApiFlavor.openai,
  });

  RemoteChatConfig copy() => RemoteChatConfig(
        baseUrl: baseUrl,
        apiKey: apiKey,
        model: model,
        flavor: flavor,
      );

  Map<String, dynamic> toJson() => {
        'baseUrl': baseUrl,
        'apiKey': apiKey,
        'model': model,
        'flavor': flavor.name,
      };

  factory RemoteChatConfig.fromJson(Map<String, dynamic> j) => RemoteChatConfig(
        baseUrl: j['baseUrl'] ?? 'https://api.openai.com/v1',
        apiKey: j['apiKey'] ?? '',
        model: j['model'] ?? 'gpt-4o-mini',
        flavor: ChatApiFlavor.values.firstWhere(
          (f) => f.name == j['flavor'],
          orElse: () => ChatApiFlavor.openai,
        ),
      );
}

/// Remote Whisper-compatible transcription endpoint (OpenAI audio API shape).
class RemoteWhisperConfig {
  String baseUrl;
  String apiKey;
  String model;

  RemoteWhisperConfig({
    this.baseUrl = 'https://api.openai.com/v1',
    this.apiKey = '',
    this.model = 'whisper-1',
  });

  RemoteWhisperConfig copy() =>
      RemoteWhisperConfig(baseUrl: baseUrl, apiKey: apiKey, model: model);

  Map<String, dynamic> toJson() =>
      {'baseUrl': baseUrl, 'apiKey': apiKey, 'model': model};

  factory RemoteWhisperConfig.fromJson(Map<String, dynamic> j) =>
      RemoteWhisperConfig(
        baseUrl: j['baseUrl'] ?? 'https://api.openai.com/v1',
        apiKey: j['apiKey'] ?? '',
        model: j['model'] ?? 'whisper-1',
      );
}

/// [TranscriptionConfig.language] for conversations in several languages:
/// with speaker recognition on, each speaker turn detects its own language.
const mixedLanguages = 'mixed';

/// Transcription pipeline config: on-device whisper.cpp OR a remote URL.
class TranscriptionConfig {
  bool onDevice;
  String localModel; // whisper.cpp GGML model file, see whisper_models.dart
  String language; // ISO 639-1 code, 'auto' to detect, or [mixedLanguages]
  RemoteWhisperConfig remote;

  TranscriptionConfig({
    this.onDevice = false,
    this.localModel = 'ggml-base-q5_1.bin',
    this.language = 'auto',
    RemoteWhisperConfig? remote,
  }) : remote = remote ?? RemoteWhisperConfig();

  Map<String, dynamic> toJson() => {
        'onDevice': onDevice,
        'localModel': localModel,
        'language': language,
        'remote': remote.toJson(),
      };

  factory TranscriptionConfig.fromJson(Map<String, dynamic> j) =>
      TranscriptionConfig(
        onDevice: j['onDevice'] ?? false,
        localModel: j['localModel'] ?? 'ggml-base-q5_1.bin',
        language: j['language'] ?? 'auto',
        remote: j['remote'] != null
            ? RemoteWhisperConfig.fromJson(
                Map<String, dynamic>.from(j['remote']))
            : RemoteWhisperConfig(),
      );
}

/// Note/chat pipeline config: on-device llama.cpp OR a remote URL.
class NoteAiConfig {
  bool onDevice;
  String localModel; // llama.cpp GGUF model id/path (Phase 4)
  RemoteChatConfig remote;

  NoteAiConfig({
    this.onDevice = false,
    this.localModel = '',
    RemoteChatConfig? remote,
  }) : remote = remote ?? RemoteChatConfig();

  Map<String, dynamic> toJson() => {
        'onDevice': onDevice,
        'localModel': localModel,
        'remote': remote.toJson(),
      };

  factory NoteAiConfig.fromJson(Map<String, dynamic> j) => NoteAiConfig(
        onDevice: j['onDevice'] ?? false,
        localModel: j['localModel'] ?? '',
        remote: j['remote'] != null
            ? RemoteChatConfig.fromJson(Map<String, dynamic>.from(j['remote']))
            : RemoteChatConfig(),
      );
}

/// Self-hosted speaker-recognition endpoint (see server/diarization/):
/// `POST <baseUrl>/diarize` with the audio, returns who spoke when.
class RemoteDiarizationConfig {
  String baseUrl;
  String apiKey;

  RemoteDiarizationConfig({this.baseUrl = '', this.apiKey = ''});

  Map<String, dynamic> toJson() => {'baseUrl': baseUrl, 'apiKey': apiKey};

  factory RemoteDiarizationConfig.fromJson(Map<String, dynamic> j) =>
      RemoteDiarizationConfig(
        baseUrl: j['baseUrl'] ?? '',
        apiKey: j['apiKey'] ?? '',
      );
}

/// Speaker recognition ("Speaker 1 / Speaker 2"), run after transcription:
/// on-device with sherpa-onnx OR a self-hosted API URL.
/// Which on-device engine does speaker recognition.
enum SpeakerEngine {
  /// sherpa-onnx + onnxruntime (not part of the F-Droid build).
  sherpa('sherpa-onnx'),

  /// LocalScribe's own ggml engine in liblocalscribe_native.
  ggml('ggml');

  final String label;
  const SpeakerEngine(this.label);

  static SpeakerEngine? byName(Object? name) {
    for (final e in values) {
      if (e.name == name) return e;
    }
    return null;
  }
}

class SpeakerConfig {
  bool enabled;
  bool onDevice;

  /// Null = the build's default (sherpa-onnx, or ggml where sherpa is not
  /// part of the build).
  SpeakerEngine? engine;

  /// Expected number of speakers; 0 = detect automatically.
  int numSpeakers;
  RemoteDiarizationConfig remote;

  SpeakerConfig({
    this.enabled = false,
    this.onDevice = true,
    this.engine,
    this.numSpeakers = 0,
    RemoteDiarizationConfig? remote,
  }) : remote = remote ?? RemoteDiarizationConfig();

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'onDevice': onDevice,
        if (engine != null) 'engine': engine!.name,
        'numSpeakers': numSpeakers,
        'remote': remote.toJson(),
      };

  factory SpeakerConfig.fromJson(Map<String, dynamic> j) => SpeakerConfig(
        enabled: j['enabled'] ?? false,
        onDevice: j['onDevice'] ?? true,
        engine: SpeakerEngine.byName(j['engine']),
        numSpeakers: j['numSpeakers'] ?? 0,
        remote: j['remote'] != null
            ? RemoteDiarizationConfig.fromJson(
                Map<String, dynamic>.from(j['remote']))
            : RemoteDiarizationConfig(),
      );
}
