import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:open_filex/open_filex.dart';

/// Top-level background handler required by flutter_local_notifications.
/// Must be a top-level function (not a class method) for isolate compatibility.
/// Actions handled here won't have access to main isolate state, so we mainly
/// use showsUserInterface: true to route through the foreground handler instead.
@pragma('vm:entry-point')
void _backgroundNotificationHandler(NotificationResponse response) {
  // Background isolate can't access main isolate state.
  // Actions are routed through foreground handler via showsUserInterface: true.
  debugPrint('Background notification action: ${response.actionId}');
}

/// Service to handle local notifications for downloads.
class NotificationService {
  static final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();

  static const String _channelId = 'downloads';
  static const String _channelName = 'Downloads';
  static const String _channelDescription =
      'Notifications for active and completed downloads';

  // Action IDs for notification buttons
  static const String actionPause = 'pause_download';
  static const String actionResume = 'resume_download';
  static const String actionCancel = 'cancel_download';

  /// Callback that DownloadService registers so the notification can
  /// tell the download layer to pause / resume / cancel.
  static void Function(String action, String downloadId)? onActionReceived;

  /// Initialize the notifications plugin
  static Future<void> initialize() async {
    const AndroidInitializationSettings initializationSettingsAndroid =
        AndroidInitializationSettings('@mipmap/ic_launcher');

    const InitializationSettings initializationSettings =
        InitializationSettings(android: initializationSettingsAndroid);

    await _notificationsPlugin.initialize(
      initializationSettings,
      onDidReceiveNotificationResponse: _onNotificationResponse,
      onDidReceiveBackgroundNotificationResponse:
          _backgroundNotificationHandler,
    );

    // Create the downloads channel
    await _createNotificationChannel();
  }

  /// Creates the silent notification channel for downloads
  static Future<void> _createNotificationChannel() async {
    if (Platform.isAndroid) {
      const AndroidNotificationChannel channel = AndroidNotificationChannel(
        _channelId,
        _channelName,
        description: _channelDescription,
        importance: Importance.high,
        playSound: false,
        enableVibration: false,
        showBadge: true,
      );

      await _notificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.createNotificationChannel(channel);
    }
  }

  /// Request runtime permissions for Android 13+ (API 33+)
  static Future<bool> requestPermission() async {
    if (Platform.isAndroid) {
      final androidPlugin = _notificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      if (androidPlugin != null) {
        final granted = await androidPlugin.requestNotificationsPermission();
        return granted ?? false;
      }
    }
    return true;
  }

  /// Unified handler for notification taps AND action button presses.
  /// Because all actions use showsUserInterface: true, they come through
  /// this foreground callback where we have access to all static state.
  static void _onNotificationResponse(NotificationResponse response) async {
    final String? payload = response.payload;

    debugPrint(
        'Notification response: type=${response.notificationResponseType}, '
        'actionId=${response.actionId}, payload=$payload');

    // ── Action button pressed (Pause / Resume / Cancel) ──
    if (response.notificationResponseType ==
        NotificationResponseType.selectedNotificationAction) {
      final actionId = response.actionId;
      if (actionId != null &&
          actionId.isNotEmpty &&
          payload != null &&
          payload.isNotEmpty &&
          onActionReceived != null) {
        debugPrint('Dispatching action: $actionId for download: $payload');
        onActionReceived!(actionId, payload);
      }
      return;
    }

    // ── Normal notification body tap ──
    // For completed downloads the payload is a file path; open it.
    if (payload != null && payload.isNotEmpty) {
      // Download IDs are UUIDs (contain hyphens, 36 chars).
      // File paths start with '/' on Android. Only open file paths.
      if (payload.startsWith('/')) {
        try {
          await OpenFilex.open(payload);
        } catch (e) {
          debugPrint('Error opening file from notification tap: $e');
        }
      }
    }
  }

  /// Check if the app was launched via notification tap (cold start)
  static Future<void> checkNotificationLaunch() async {
    try {
      final NotificationAppLaunchDetails? launchDetails =
          await _notificationsPlugin.getNotificationAppLaunchDetails();

      if (launchDetails != null && launchDetails.didNotificationLaunchApp) {
        final payload = launchDetails.notificationResponse?.payload;
        if (payload != null && payload.isNotEmpty && payload.startsWith('/')) {
          Future.delayed(const Duration(milliseconds: 800), () async {
            await OpenFilex.open(payload);
          });
        }
      }
    } catch (e) {
      debugPrint('Error checking notification launch details: $e');
    }
  }

  // ─── Progress helpers ─────────────────────────────────────────────

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const suffixes = ['B', 'KB', 'MB', 'GB'];
    var i = 0;
    double size = bytes.toDouble();
    while (size >= 1024 && i < suffixes.length - 1) {
      size /= 1024;
      i++;
    }
    return '${size.toStringAsFixed(i == 0 ? 0 : 1)} ${suffixes[i]}';
  }

  // ─── Notification display methods ─────────────────────────────────

  /// Show initial "Download Started" notification with progress bar at 0%
  /// and Pause + Cancel buttons.
  static Future<void> showDownloadStarted({
    required int id,
    required String filename,
    required String platform,
    required String downloadId,
  }) async {
    final androidDetails = AndroidNotificationDetails(
      _channelId,
      _channelName,
      channelDescription: _channelDescription,
      importance: Importance.low,
      priority: Priority.low,
      playSound: false,
      enableVibration: false,
      onlyAlertOnce: true,
      ongoing: true,
      autoCancel: false,
      showProgress: true,
      maxProgress: 100,
      progress: 0,
      color: const Color(0xFF9C6AFF),
      actions: <AndroidNotificationAction>[
        const AndroidNotificationAction(
          actionPause,
          '⏸ Pause',
          showsUserInterface: true,
          cancelNotification: false,
        ),
        const AndroidNotificationAction(
          actionCancel,
          '✕ Cancel',
          showsUserInterface: true,
          cancelNotification: false,
        ),
      ],
    );

    final details = NotificationDetails(android: androidDetails);

    await _notificationsPlugin.show(
      id,
      'Downloading – $platform',
      '$filename  •  0%',
      details,
      payload: downloadId,
    );
  }

  /// Update the progress bar while downloading.
  static Future<void> showDownloadProgress({
    required int id,
    required String filename,
    required int progress,
    required String downloadId,
    int? receivedBytes,
    int? totalBytes,
  }) async {
    String body = '$filename  •  $progress%';
    if (receivedBytes != null && totalBytes != null && totalBytes > 0) {
      body =
          '$filename  •  ${_formatBytes(receivedBytes)} / ${_formatBytes(totalBytes)}';
    }

    final androidDetails = AndroidNotificationDetails(
      _channelId,
      _channelName,
      channelDescription: _channelDescription,
      importance: Importance.low,
      priority: Priority.low,
      playSound: false,
      enableVibration: false,
      onlyAlertOnce: true,
      ongoing: true,
      autoCancel: false,
      showProgress: true,
      maxProgress: 100,
      progress: progress.clamp(0, 100),
      color: const Color(0xFF9C6AFF),
      actions: <AndroidNotificationAction>[
        const AndroidNotificationAction(
          actionPause,
          '⏸ Pause',
          showsUserInterface: true,
          cancelNotification: false,
        ),
        const AndroidNotificationAction(
          actionCancel,
          '✕ Cancel',
          showsUserInterface: true,
          cancelNotification: false,
        ),
      ],
    );

    final details = NotificationDetails(android: androidDetails);

    await _notificationsPlugin.show(
      id,
      'Downloading  •  $progress%',
      body,
      details,
      payload: downloadId,
    );
  }

  /// Show a "Paused" notification with Resume + Cancel buttons.
  static Future<void> showDownloadPaused({
    required int id,
    required String filename,
    required int progress,
    required String downloadId,
  }) async {
    final androidDetails = AndroidNotificationDetails(
      _channelId,
      _channelName,
      channelDescription: _channelDescription,
      importance: Importance.low,
      priority: Priority.low,
      playSound: false,
      enableVibration: false,
      onlyAlertOnce: true,
      ongoing: true,
      autoCancel: false,
      showProgress: true,
      maxProgress: 100,
      progress: progress.clamp(0, 100),
      color: const Color(0xFF9C6AFF),
      actions: <AndroidNotificationAction>[
        const AndroidNotificationAction(
          actionResume,
          '▶ Resume',
          showsUserInterface: true,
          cancelNotification: false,
        ),
        const AndroidNotificationAction(
          actionCancel,
          '✕ Cancel',
          showsUserInterface: true,
          cancelNotification: false,
        ),
      ],
    );

    final details = NotificationDetails(android: androidDetails);

    await _notificationsPlugin.show(
      id,
      '⏸ Download Paused  •  $progress%',
      '$filename  •  Tap Resume to continue',
      details,
      payload: downloadId,
    );
  }

  /// Show "Download Complete" notification
  static Future<void> showDownloadComplete({
    required int id,
    required String filename,
    required String filePath,
  }) async {
    const AndroidNotificationDetails androidDetails =
        AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: _channelDescription,
          importance: Importance.high,
          priority: Priority.high,
          playSound: false,
          enableVibration: false,
          onlyAlertOnce: true,
          color: Color(0xFF9C6AFF),
        );

    const NotificationDetails details = NotificationDetails(
      android: androidDetails,
    );

    await _notificationsPlugin.show(
      id,
      '✅ Download Complete',
      '$filename saved to gallery',
      details,
      payload: filePath,
    );
  }

  /// Show "Download Failed" notification
  static Future<void> showDownloadFailed({required int id}) async {
    const AndroidNotificationDetails androidDetails =
        AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: _channelDescription,
          importance: Importance.high,
          priority: Priority.high,
          playSound: false,
          enableVibration: false,
          onlyAlertOnce: true,
          color: Color(0xFF9C6AFF),
        );

    const NotificationDetails details = NotificationDetails(
      android: androidDetails,
    );

    await _notificationsPlugin.show(
      id,
      '❌ Download Failed',
      'Could not download. Tap to retry',
      details,
    );
  }

  /// Cancel notification by ID
  static Future<void> cancel(int id) async {
    await _notificationsPlugin.cancel(id);
  }
}
