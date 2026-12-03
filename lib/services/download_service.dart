import 'dart:async';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';
import '../models/download_item.dart';
import '../models/media_info.dart';
import 'history_service.dart';
import 'notification_service.dart';

/// Holds the metadata needed to resume a paused Dio download.
class _PausedDownload {
  final String url;
  final String filePath;
  final DownloadItem item;
  final ValueNotifier<double> progressNotifier;
  final Function(DownloadItem item) onProgress;
  final Function(DownloadItem item) onComplete;
  final Function(String error) onError;
  final String platform;
  final int receivedBytes;

  _PausedDownload({
    required this.url,
    required this.filePath,
    required this.item,
    required this.progressNotifier,
    required this.onProgress,
    required this.onComplete,
    required this.onError,
    required this.platform,
    required this.receivedBytes,
  });
}

class DownloadService {
  static final Dio _dio = Dio();
  static final YoutubeExplode _yt = YoutubeExplode();

  // Active downloads tracked by their item ID
  static final Map<String, CancelToken> _cancelTokens = {};
  static final Map<String, ValueNotifier<double>> _progressNotifiers = {};

  // Pause / resume state
  static final Map<String, _PausedDownload> _pausedDownloads = {};
  static final Set<String> _pauseRequested = {};

  /// Throttle notification updates so we don't flood the system.
  static final Map<String, DateTime> _lastNotificationUpdate = {};
  static const _notificationThrottle = Duration(milliseconds: 500);

  static ValueNotifier<double>? getProgressNotifier(String id) =>
      _progressNotifiers[id];

  /// Must be called once at app start so the notification action buttons work.
  static void registerNotificationActions() {
    NotificationService.onActionReceived = _handleNotificationAction;
  }

  // ─── Notification action handler ───────────────────────────────────

  static void _handleNotificationAction(String action, String downloadId) {
    debugPrint('DownloadService: received action=$action for downloadId=$downloadId');
    switch (action) {
      case NotificationService.actionPause:
        debugPrint('DownloadService: pausing download $downloadId');
        pauseDownload(downloadId);
        break;
      case NotificationService.actionResume:
        debugPrint('DownloadService: resuming download $downloadId');
        resumeDownload(downloadId);
        break;
      case NotificationService.actionCancel:
        debugPrint('DownloadService: canceling download $downloadId');
        cancelDownload(downloadId);
        break;
    }
  }

  // ─── Permissions ───────────────────────────────────────────────────

  static Future<bool> _requestPermissions() async {
    // Request local notification permissions
    await NotificationService.requestPermission();

    if (Platform.isAndroid) {
      final storageStatus = await Permission.storage.request();
      if (storageStatus.isGranted) return true;

      // For Android 13+
      final videosStatus = await Permission.videos.request();
      if (videosStatus.isGranted) return true;

      // If both denied, try manage external storage
      final manageStatus = await Permission.manageExternalStorage.request();
      if (manageStatus.isGranted) return true;

      return false;
    }
    return true;
  }

  static Future<String> _getDownloadDirectory() async {
    Directory? directory;
    if (Platform.isAndroid) {
      directory = Directory('/storage/emulated/0/Download');
      if (!await directory.exists()) {
        directory = await getExternalStorageDirectory();
      }
    } else {
      directory = await getApplicationDocumentsDirectory();
    }

    final targetDir = Directory('${directory!.path}/justDownload');
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    return targetDir.path;
  }

  // ─── Start download ────────────────────────────────────────────────

  static Future<DownloadItem> startDownload({
    required MediaInfo info,
    required MediaFormat format,
    required String type,
    required Function(DownloadItem item) onProgress,
    required Function(DownloadItem item) onComplete,
    required Function(String error) onError,
  }) async {
    final hasPermission = await _requestPermissions();
    if (!hasPermission) {
      throw Exception('Storage permission denied.');
    }

    final dirPath = await _getDownloadDirectory();

    // Clean title for filename
    final RegExp regex = RegExp(r'[^\w\s]+');
    final cleanTitle = info.title.replaceAll(regex, '').replaceAll(' ', '_');
    final fileName =
        '${cleanTitle}_${DateTime.now().millisecondsSinceEpoch}.${format.ext}';
    final filePath = '$dirPath/$fileName';

    final id = const Uuid().v4();
    final cancelToken = CancelToken();
    final progressNotifier = ValueNotifier<double>(0.0);

    _cancelTokens[id] = cancelToken;
    _progressNotifiers[id] = progressNotifier;

    final item = DownloadItem(
      id: id,
      title: info.title,
      url: format.url,
      savedDir: dirPath,
      fileName: fileName,
      format: format.formatName,
      type: type,
      date: DateTime.now(),
      status: DownloadStatus.running,
      sizeBytes: format.sizeBytes,
      durationSeconds: info.duration?.inSeconds,
      thumbnailUrl: info.thumbnailUrl,
    );

    await HistoryService.saveItem(item);

    // Use youtube_explode stream client for YouTube URLs, dio for others
    if (format.streamInfo != null) {
      _downloadYouTubeStream(
        streamInfo: format.streamInfo,
        filePath: filePath,
        totalBytes: format.sizeBytes ?? 0,
        item: item,
        progressNotifier: progressNotifier,
        onProgress: onProgress,
        onComplete: onComplete,
        onError: onError,
        platform: info.source,
      );
    } else {
      _downloadWithDio(
        url: format.url,
        filePath: filePath,
        cancelToken: cancelToken,
        progressNotifier: progressNotifier,
        item: item,
        onProgress: onProgress,
        onComplete: onComplete,
        onError: onError,
        platform: info.source,
        startByte: 0,
      );
    }

    return item;
  }

  // ─── YouTube stream download ───────────────────────────────────────

  /// Downloads YouTube streams using youtube_explode's stream client
  /// which handles the authentication/signature properly.
  /// Note: YouTube streams don't support HTTP range-based pause/resume,
  /// so only a Cancel button is shown (no Pause).
  static Future<void> _downloadYouTubeStream({
    required dynamic streamInfo,
    required String filePath,
    required int totalBytes,
    required DownloadItem item,
    required ValueNotifier<double> progressNotifier,
    required Function(DownloadItem item) onProgress,
    required Function(DownloadItem item) onComplete,
    required Function(String error) onError,
    required String platform,
  }) async {
    final notificationId = item.id.hashCode;

    // Show download started notification with progress
    await NotificationService.showDownloadStarted(
      id: notificationId,
      filename: item.fileName,
      platform: platform,
      downloadId: item.id,
    );

    try {
      final stream = _yt.videos.streamsClient.get(streamInfo);

      final file = File(filePath);
      final fileStream = file.openWrite();

      int received = 0;

      await for (final chunk in stream) {
        fileStream.add(chunk);
        received += chunk.length;
        if (totalBytes > 0) {
          final progress = (received / totalBytes * 100).roundToDouble();
          progressNotifier.value = progress;
          onProgress(item.copyWith(
              progress: progress.toInt(), status: DownloadStatus.running));

          // Throttled notification update
          _throttledNotificationUpdate(
            notificationId: notificationId,
            filename: item.fileName,
            progress: progress.toInt(),
            downloadId: item.id,
            receivedBytes: received,
            totalBytes: totalBytes,
          );
        }
      }

      await fileStream.flush();
      await fileStream.close();

      final completedItem =
          item.copyWith(progress: 100, status: DownloadStatus.completed);
      await HistoryService.saveItem(completedItem);

      // Show download complete notification
      await NotificationService.showDownloadComplete(
        id: notificationId,
        filename: item.fileName,
        filePath: filePath,
      );

      onComplete(completedItem);
    } catch (e) {
      final failedItem = item.copyWith(status: DownloadStatus.failed);
      await HistoryService.saveItem(failedItem);

      // Show download failed notification
      await NotificationService.showDownloadFailed(id: notificationId);

      onError('Download failed: $e');
    } finally {
      _cancelTokens.remove(item.id);
      _progressNotifiers.remove(item.id);
      _lastNotificationUpdate.remove(item.id);
    }
  }

  // ─── Dio download (with pause/resume support) ─────────────────────

  /// Downloads non-YouTube files using dio. Supports HTTP range-based
  /// pause and resume.
  static Future<void> _downloadWithDio({
    required String url,
    required String filePath,
    required CancelToken cancelToken,
    required ValueNotifier<double> progressNotifier,
    required DownloadItem item,
    required Function(DownloadItem item) onProgress,
    required Function(DownloadItem item) onComplete,
    required Function(String error) onError,
    required String platform,
    required int startByte,
  }) async {
    final notificationId = item.id.hashCode;

    // Show download started notification with progress
    await NotificationService.showDownloadStarted(
      id: notificationId,
      filename: item.fileName,
      platform: platform,
      downloadId: item.id,
    );

    // Clear any previous pause request flag
    _pauseRequested.remove(item.id);

    try {
      await _dio.download(
        url,
        filePath,
        cancelToken: cancelToken,
        deleteOnError: false, // keep partial file for resume
        options: startByte > 0
            ? Options(headers: {'Range': 'bytes=$startByte-'})
            : null,
        onReceiveProgress: (received, total) {
          // `received` is relative to THIS request. Add startByte for absolute.
          final absoluteReceived = startByte + received;
          final absoluteTotal = total != -1 ? startByte + total : -1;

          if (absoluteTotal != -1) {
            final progress =
                (absoluteReceived / absoluteTotal * 100).roundToDouble();
            progressNotifier.value = progress;
            onProgress(item.copyWith(
                progress: progress.toInt(), status: DownloadStatus.running));

            // Throttled notification update
            _throttledNotificationUpdate(
              notificationId: notificationId,
              filename: item.fileName,
              progress: progress.toInt(),
              downloadId: item.id,
              receivedBytes: absoluteReceived,
              totalBytes: absoluteTotal,
            );
          }

          // Check if pause was requested
          if (_pauseRequested.contains(item.id)) {
            _pauseRequested.remove(item.id);

            // Save state for resuming later
            _pausedDownloads[item.id] = _PausedDownload(
              url: url,
              filePath: filePath,
              item: item,
              progressNotifier: progressNotifier,
              onProgress: onProgress,
              onComplete: onComplete,
              onError: onError,
              platform: platform,
              receivedBytes: absoluteReceived,
            );

            final currentProgress = absoluteTotal != -1
                ? (absoluteReceived / absoluteTotal * 100).round()
                : 0;

            // Show paused notification
            NotificationService.showDownloadPaused(
              id: notificationId,
              filename: item.fileName,
              progress: currentProgress,
              downloadId: item.id,
            );

            // Notify the UI
            onProgress(item.copyWith(
                progress: currentProgress, status: DownloadStatus.paused));

            // Cancel the underlying HTTP request (the file stays)
            cancelToken.cancel('paused');
          }
        },
      );

      // If we get here, download completed normally
      final completedItem =
          item.copyWith(progress: 100, status: DownloadStatus.completed);
      await HistoryService.saveItem(completedItem);

      // Show download complete notification
      await NotificationService.showDownloadComplete(
        id: notificationId,
        filename: item.fileName,
        filePath: filePath,
      );

      onComplete(completedItem);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        // Distinguish between pause-cancel and real cancel
        if (e.message == 'paused') {
          // Already handled inside onReceiveProgress – nothing else to do.
          return;
        }

        final canceledItem = item.copyWith(status: DownloadStatus.canceled);
        await HistoryService.saveItem(canceledItem);

        // Cancel notification on user cancellation
        await NotificationService.cancel(notificationId);

        onError('Download canceled');
      } else {
        final failedItem = item.copyWith(status: DownloadStatus.failed);
        await HistoryService.saveItem(failedItem);

        // Show download failed notification
        await NotificationService.showDownloadFailed(id: notificationId);

        onError('Download failed: ${e.message}');
      }
    } catch (e) {
      final failedItem = item.copyWith(status: DownloadStatus.failed);
      await HistoryService.saveItem(failedItem);

      // Show download failed notification
      await NotificationService.showDownloadFailed(id: notificationId);

      onError('Download failed: $e');
    } finally {
      _cancelTokens.remove(item.id);
      _progressNotifiers.remove(item.id);
      _lastNotificationUpdate.remove(item.id);
    }
  }

  // ─── Pause / Resume / Cancel ──────────────────────────────────────

  /// Request a running Dio download to pause.
  static void pauseDownload(String id) {
    if (_cancelTokens.containsKey(id)) {
      _pauseRequested.add(id);
    }
  }

  /// Resume a previously paused download from where it left off.
  static void resumeDownload(String id) {
    final paused = _pausedDownloads.remove(id);
    if (paused == null) return;

    // Create a fresh cancel token for the resumed request
    final newCancelToken = CancelToken();
    _cancelTokens[id] = newCancelToken;

    _downloadWithDio(
      url: paused.url,
      filePath: paused.filePath,
      cancelToken: newCancelToken,
      progressNotifier: paused.progressNotifier,
      item: paused.item,
      onProgress: paused.onProgress,
      onComplete: paused.onComplete,
      onError: paused.onError,
      platform: paused.platform,
      startByte: paused.receivedBytes,
    );
  }

  static void cancelDownload(String id) {
    // If paused, just clean up
    if (_pausedDownloads.containsKey(id)) {
      _pausedDownloads.remove(id);
      NotificationService.cancel(id.hashCode);
      _progressNotifiers.remove(id);
      _lastNotificationUpdate.remove(id);
      return;
    }

    _cancelTokens[id]?.cancel();
  }

  // ─── Throttled notification progress helper ────────────────────────

  static void _throttledNotificationUpdate({
    required int notificationId,
    required String filename,
    required int progress,
    required String downloadId,
    int? receivedBytes,
    int? totalBytes,
  }) {
    final now = DateTime.now();
    final last = _lastNotificationUpdate[downloadId];
    if (last != null && now.difference(last) < _notificationThrottle) {
      return; // skip this update – too soon
    }
    _lastNotificationUpdate[downloadId] = now;

    NotificationService.showDownloadProgress(
      id: notificationId,
      filename: filename,
      progress: progress,
      downloadId: downloadId,
      receivedBytes: receivedBytes,
      totalBytes: totalBytes,
    );
  }
}
