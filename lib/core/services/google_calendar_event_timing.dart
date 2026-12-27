import '../config/app_timezone.dart';
import 'google_calendar_service.dart';

class GoogleCalendarEventTiming {
  static const defaultFocusMinutes = 30;

  final DateTime startUtc;

  /// Exclusive, as Google defines it.
  final DateTime endUtc;
  final int durationMinutes;

  const GoogleCalendarEventTiming({
    required this.startUtc,
    required this.endUtc,
    required this.durationMinutes,
  });

  /// Timed events keep their exact instants. An all-day event has no focus
  /// window, so keep its civil date and assign a short, editable focus slot.
  static GoogleCalendarEventTiming? fromGoogle({
    required DateTime? timedStart,
    required DateTime? timedEnd,
    required Object? allDayStart,
    Object? allDayEnd,
  }) {
    if (timedStart != null) {
      final startUtc = timedStart.toUtc();
      final minutes = timedEnd?.toUtc().difference(startUtc).inMinutes ?? 0;
      final duration = minutes > 0 ? minutes : defaultFocusMinutes;
      return GoogleCalendarEventTiming(
        startUtc: startUtc,
        endUtc: startUtc.add(Duration(minutes: duration)),
        durationMinutes: duration,
      );
    }

    final civilDate = GoogleCalendarService.parseGoogleDate(allDayStart);
    if (civilDate == null) return null;
    final startUtc = AppTimeZone.at(civilDate, 9, 0).toUtc();
    final lastDate = GoogleCalendarService.parseGoogleDate(allDayEnd);
    final endUtc = lastDate == null ? null : AppTimeZone.dayStartUtc(lastDate);
    return GoogleCalendarEventTiming(
      startUtc: startUtc,
      endUtc: endUtc != null && endUtc.isAfter(startUtc)
          ? endUtc
          : startUtc.add(const Duration(minutes: defaultFocusMinutes)),
      durationMinutes: defaultFocusMinutes,
    );
  }
}
