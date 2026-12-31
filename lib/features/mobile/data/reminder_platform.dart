import 'dart:async';

import 'package:flutter/services.dart';

import '../../../core/reminders/reminder_planner.dart';
import '../../../core/providers/item_navigation_provider.dart';

/// What the phone currently allows reminders to do.
class ReminderCapabilities {
  const ReminderCapabilities({
    required this.supported,
    this.notificationsAllowed = true,
    this.exactAlarmsAllowed = true,
    this.exactAlarmsEnabled = true,
    this.needsRefresh = false,
  });

  /// False when there is no Android reminder support behind the channel (other
  /// platforms, tests).
  final bool supported;

  /// False while the user has notifications for Locus turned off.
  final bool notificationsAllowed;

  /// False when Android only lets the app set approximate alarms, so a
  /// reminder can arrive a few minutes late.
  final bool exactAlarmsAllowed;

  /// The user's in-app preference. Exact timing also requires
  /// [exactAlarmsAllowed]; this lets the user choose approximate reminders
  /// even when the OS permits exact ones.
  final bool exactAlarmsEnabled;
  final bool needsRefresh;

  bool get exactTimingActive => exactAlarmsAllowed && exactAlarmsEnabled;

  static const unsupported = ReminderCapabilities(supported: false);
}

/// The Android side of event reminders: alarms and notifications.
abstract interface class ReminderPlatform {
  /// Replaces every pending reminder with [reminders].
  Future<void> replaceAll(
    List<PlannedReminder> reminders, {
    DateTime? refreshBy,
    bool eventsEnabled = true,
    bool tasksEnabled = true,
  });

  Future<void> cancelAll();

  Future<ReminderCapabilities> capabilities();

  /// Content-free native reminder delivery statistics for diagnostics.
  Future<List<Map<String, Object?>>> stats();

  /// Asks for the notification permission (Android 13 and newer). Returns
  /// whether notifications are allowed afterwards.
  Future<bool> requestNotificationPermission();

  Future<void> openExactAlarmSettings();

  Future<void> setExactAlarmsEnabled(bool enabled);

  Future<void> openNotificationSettings();

  /// The tab requested by a tapped reminder notification, if any.
  Future<String?> launchTab();

  /// Tabs requested while the app is already running.
  Stream<String> get requestedTabs;

  /// The item requested by a notification tap that carried an entity ID.
  Future<ItemTarget?> launchTarget();

  /// Item targets requested while the app is already running.
  Stream<ItemTarget> get requestedTargets;
}

/// Talks to `MainActivity.kt` over a method channel.
class MethodChannelReminderPlatform implements ReminderPlatform {
  MethodChannelReminderPlatform([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel(channelName) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'openTab' && call.arguments is String) {
        _tabs.add(call.arguments as String);
      } else if (call.method == 'openTarget') {
        final target = _targetFrom(call.arguments);
        if (target != null) _targets.add(target);
      }
    });
  }

  static const channelName = 'locus_planner/reminders';

  final MethodChannel _channel;
  final StreamController<String> _tabs = StreamController<String>.broadcast();
  final StreamController<ItemTarget> _targets =
      StreamController<ItemTarget>.broadcast();

  @override
  Stream<String> get requestedTabs => _tabs.stream;

  @override
  Stream<ItemTarget> get requestedTargets => _targets.stream;

  static ItemTarget? _targetFrom(Object? raw) {
    if (raw is! Map) return null;
    final kind = raw['kind'];
    final id = raw['id'];
    if (kind is! String || id is! String || id.isEmpty) return null;
    return switch (kind) {
      'task' => ItemTarget(kind: ItemKind.task, id: id),
      'event' => ItemTarget(kind: ItemKind.event, id: id),
      _ => null,
    };
  }

  @override
  Future<void> replaceAll(
    List<PlannedReminder> reminders, {
    DateTime? refreshBy,
    bool eventsEnabled = true,
    bool tasksEnabled = true,
  }) => _channel.invokeMethod<void>('replaceAll', {
    'eventsEnabled': eventsEnabled,
    'tasksEnabled': tasksEnabled,
    'reminders': [for (final reminder in reminders) reminder.toMap()],
    if (refreshBy != null) 'refreshBy': refreshBy.millisecondsSinceEpoch,
  });

  @override
  Future<void> cancelAll() => _channel.invokeMethod<void>('cancelAll');

  @override
  Future<List<Map<String, Object?>>> stats() async {
    try {
      final result = await _channel.invokeListMethod<dynamic>('stats');
      return [
        for (final item in result ?? const [])
          if (item is Map) Map<String, Object?>.from(item),
      ];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  @override
  Future<ReminderCapabilities> capabilities() async {
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'capabilities',
      );
      if (result == null) return ReminderCapabilities.unsupported;
      return ReminderCapabilities(
        supported: true,
        notificationsAllowed: result['notificationsAllowed'] != false,
        exactAlarmsAllowed: result['exactAlarmsAllowed'] != false,
        exactAlarmsEnabled: result['exactAlarmsEnabled'] != false,
        needsRefresh: result['needsRefresh'] == true,
      );
    } on MissingPluginException {
      return ReminderCapabilities.unsupported;
    } on PlatformException {
      return ReminderCapabilities.unsupported;
    }
  }

  @override
  Future<bool> requestNotificationPermission() async {
    try {
      return await _channel.invokeMethod<bool>(
            'requestNotificationPermission',
          ) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> openExactAlarmSettings() async {
    try {
      await _channel.invokeMethod<void>('openExactAlarmSettings');
    } on MissingPluginException {
      // Not on Android.
    } on PlatformException {
      // The settings screen is not available on this device.
    }
  }

  @override
  Future<void> setExactAlarmsEnabled(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setExactAlarmsEnabled', {
        'enabled': enabled,
      });
    } on MissingPluginException {
      // Not on Android.
    } on PlatformException {
      // The platform could not persist the preference; the next capabilities
      // read will show the previous value.
    }
  }

  @override
  Future<void> openNotificationSettings() async {
    try {
      await _channel.invokeMethod<void>('openNotificationSettings');
    } on MissingPluginException {
      // Not on Android.
    } on PlatformException {
      // The settings screen is not available on this device.
    }
  }

  @override
  Future<String?> launchTab() async {
    try {
      return await _channel.invokeMethod<String>('launchTab');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<ItemTarget?> launchTarget() async {
    try {
      final raw = await _channel.invokeMethod<Object?>('launchTarget');
      return _targetFrom(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
