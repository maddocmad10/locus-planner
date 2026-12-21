import 'dart:io';
import 'dart:math';

/// Failed pairing attempts for the current one-time code.
final class PairingAttemptBudget {
  static const maxFailures = 100;
  final _failures = <String, ({int count, DateTime retryAt})>{};
  int _total = 0;

  void recordFailure(String address, DateTime now) {
    final count = (_failures[address]?.count ?? 0) + 1;
    final delay = count < 5 ? 0 : min(120, 30 << min(2, count - 5));
    _failures[address] = (
      count: count,
      retryAt: now.add(Duration(seconds: delay)),
    );
    _total++;
  }

  int? retryAfter(String address, DateTime now, DateTime? expiresAt) {
    if (expiresAt == null || !expiresAt.isAfter(now)) return null;
    final retryAt = _total >= maxFailures
        ? expiresAt
        : _failures[address]?.retryAt;
    if (retryAt == null || !retryAt.isAfter(now)) return null;
    return (retryAt.difference(now).inMilliseconds / 1000).ceil();
  }

  void reset() {
    _failures.clear();
    _total = 0;
  }
}

/// Private-network guard for the LAN sync listener.
///
/// The server still binds anyIPv4 so the Windows firewall prompt behaves as it
/// always has, but every request is checked before authentication. Loopback,
/// RFC1918, CGNAT (opt-in) and IPv6 link-local addresses are accepted.
abstract final class NetworkGuard {
  static bool isAllowed(InternetAddress address, {bool allowCgnat = false}) {
    if (address.isLoopback) return true;
    final bytes = address.rawAddress;
    if (address.type == InternetAddressType.IPv4 && bytes.length == 4) {
      final a = bytes[0];
      final b = bytes[1];
      if (a == 10) return true;
      if (a == 172 && b >= 16 && b <= 31) return true;
      if (a == 192 && b == 168) return true;
      if (a == 169 && b == 254) return true;
      if (allowCgnat && a == 100 && b >= 64 && b <= 127) return true;
      return false;
    }
    if (address.type == InternetAddressType.IPv6 && bytes.length == 16) {
      // fe80::/10 link-local
      if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) return true;
      // fc00::/7 unique-local, useful on some home networks.
      if ((bytes[0] & 0xfe) == 0xfc) return true;
    }
    return false;
  }
}

/// Bounds active unauthenticated work across the server and per address.
final class UnauthenticatedRequestLimit {
  UnauthenticatedRequestLimit({required this.total, required this.perAddress});

  final int total;
  final int perAddress;
  final _byAddress = <String, int>{};
  int _active = 0;

  /// Returns the matching release callback, or null when the request is busy.
  void Function()? acquire(String address) {
    final activeForAddress = _byAddress[address] ?? 0;
    if (_active >= total || activeForAddress >= perAddress) return null;
    _active++;
    _byAddress[address] = activeForAddress + 1;
    return () {
      _active--;
      final remaining = _byAddress[address]! - 1;
      if (remaining == 0) {
        _byAddress.remove(address);
      } else {
        _byAddress[address] = remaining;
      }
    };
  }
}
