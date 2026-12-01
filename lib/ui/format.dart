import 'package:intl/intl.dart';

String formatDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// Always hh:mm:ss, like the Plaud recorder screen: "00:00:30".
String formatClock(Duration d) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.inHours)}:${two(d.inMinutes.remainder(60))}:${two(d.inSeconds.remainder(60))}';
}

String formatSeconds(double seconds) =>
    formatDuration(Duration(milliseconds: (seconds * 1000).round()));

String formatDate(DateTime t) => DateFormat('d MMM y, HH:mm').format(t);

/// "Today at 08:36", "Yesterday at 08:36", "30 Oct at 20:28", "30 Oct 2025".
String formatRelativeDate(DateTime t, {DateTime? now}) {
  now ??= DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(t.year, t.month, t.day);
  final time = DateFormat('HH:mm').format(t);
  final days = today.difference(day).inDays;
  if (days == 0) return 'Today at $time';
  if (days == 1) return 'Yesterday at $time';
  if (t.year == now.year) return '${DateFormat('d MMM').format(t)} at $time';
  return DateFormat('d MMM y').format(t);
}

/// Day header in the library: "Today", "Yesterday", then "Thu, Nov 26" (with
/// the year when it is not the current one), in the device locale. Compares
/// calendar days, so a recording at 23:59 is still "Yesterday" at 00:01.
String formatDayHeader(DateTime t, {DateTime? now}) {
  now ??= DateTime.now();
  // UTC midnights, so a daylight-saving day (23 or 25 hours) still counts as 1.
  final days = DateTime.utc(now.year, now.month, now.day)
      .difference(DateTime.utc(t.year, t.month, t.day))
      .inDays;
  if (days == 0) return 'Today';
  if (days == 1) return 'Yesterday';
  if (t.year == now.year) return DateFormat.MMMEd().format(t);
  return DateFormat.yMMMEd().format(t);
}

/// Compact length: "36s", "12m", "1h 5m".
String formatShortDuration(Duration d) {
  if (d.inMinutes == 0) return '${d.inSeconds}s';
  if (d.inHours == 0) return '${d.inMinutes}m';
  final m = d.inMinutes.remainder(60);
  return m == 0 ? '${d.inHours}h' : '${d.inHours}h ${m}m';
}

/// How long ago [t] was, compactly: "just now", "5 min ago", "2 h ago",
/// "3 d ago"; a plain date once it is over a month old.
String formatAgo(DateTime t, {DateTime? now}) {
  now ??= DateTime.now();
  final d = now.difference(t);
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  if (d.inDays < 30) return '${d.inDays} d ago';
  return DateFormat('d MMM y').format(t);
}
