/// Shown after a transfer when the recorder could not be reached to switch its
/// WiFi off. Measured: the recorder switches the access point off by itself
/// about two minutes after the transfer.
const plaudWifiStillOnNotice =
    "Recordings transferred. The recorder's blue light switches off by itself "
    'within about 2 minutes. If it keeps flashing, tap Turn off on the '
    'recorder card.';

/// How [retryWifiClose] paces its attempts.
class PlaudWifiClosePlan {
  /// The pause before each attempt; one attempt per entry.
  final List<Duration> waits;

  /// The longest an attempt may scan for the recorder.
  final Duration scanTimeout;

  /// Soft limit on the whole effort: no attempt starts once it is used up, and
  /// a scan never runs past it. (A connection already under way is allowed to
  /// finish, so the total can overshoot by a few seconds.)
  final Duration cap;

  /// An attempt with less scan time than this left is not worth starting.
  final Duration minScan;

  const PlaudWifiClosePlan({
    this.waits = const [
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
    ],
    this.scanTimeout = const Duration(seconds: 12),
    this.cap = const Duration(seconds: 60),
    this.minScan = const Duration(seconds: 4),
  });
}

enum PlaudWifiCloseResult {
  /// The recorder acknowledged the close command.
  closed,

  /// Every attempt failed, or the time ran out.
  failed,

  /// The user cancelled while it was trying.
  cancelled,
}

/// Tries to switch the recorder's WiFi access point off after a transfer.
///
/// The recorder drops Bluetooth while its access point is up, so there is
/// usually no session to send the close command (BLE op 0x0d) on and the app
/// has to reconnect once the recorder advertises again, which can take a while
/// after the WiFi link is closed. Each attempt waits a little longer than the
/// last ([PlaudWifiClosePlan.waits]); [attempt] scans for the recorder for at
/// most the `scanTimeout` it is given, reconnects and sends the command, and
/// returns whether the recorder acknowledged it.
///
/// Stops at the first acknowledgement, when [cancelled] turns true (checked
/// before and after every wait and attempt), or when the plan's time is used
/// up. [delay] should end early on a cancel; [elapsed] is the time since the
/// effort began. Both are injected so the pacing can be tested without BLE or
/// real time.
Future<PlaudWifiCloseResult> retryWifiClose({
  required Future<bool> Function(int attempt, Duration scanTimeout) attempt,
  required Future<void> Function(Duration) delay,
  required bool Function() cancelled,
  required Duration Function() elapsed,
  PlaudWifiClosePlan plan = const PlaudWifiClosePlan(),
  void Function(String)? log,
}) async {
  for (var i = 0; i < plan.waits.length; i++) {
    if (cancelled()) return PlaudWifiCloseResult.cancelled;
    await delay(plan.waits[i]);
    if (cancelled()) return PlaudWifiCloseResult.cancelled;
    final left = plan.cap - elapsed();
    if (left < plan.minScan) {
      log?.call('close wifi: out of time after $i attempt(s)');
      return PlaudWifiCloseResult.failed;
    }
    final scan = left < plan.scanTimeout ? left : plan.scanTimeout;
    var ok = false;
    try {
      ok = await attempt(i + 1, scan);
    } catch (e) {
      log?.call('close wifi attempt ${i + 1} failed: $e');
    }
    if (ok) return PlaudWifiCloseResult.closed;
    if (cancelled()) return PlaudWifiCloseResult.cancelled;
  }
  return PlaudWifiCloseResult.failed;
}
