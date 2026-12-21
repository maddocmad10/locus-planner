import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/services/network_guard.dart';

void main() {
  test(
    'the per-code failure ceiling stays in force until expiry or regeneration',
    () {
      final budget = PairingAttemptBudget();
      final now = DateTime.utc(2027);
      final expiry = now.add(const Duration(minutes: 5));
      for (var i = 0; i < 99; i++) {
        budget.recordFailure('fixture', now);
      }
      expect(budget.retryAfter('independent', now, expiry), isNull);
      budget.recordFailure('fixture', now);
      expect(budget.retryAfter('independent', now, expiry), 300);
      expect(budget.retryAfter('independent', expiry, expiry), isNull);
      budget.reset();
      expect(budget.retryAfter('fixture', now, expiry), isNull);
    },
  );

  test(
    'unauthenticated slots enforce both ceilings and release independently',
    () {
      final limit = UnauthenticatedRequestLimit(total: 16, perAddress: 4);
      final firstAddress = List.generate(4, (_) => limit.acquire('first')!);
      expect(limit.acquire('first'), isNull);

      final otherAddresses = [
        for (var address = 2; address <= 4; address++)
          for (var slot = 0; slot < 4; slot++)
            limit.acquire('address-$address')!,
      ];
      expect(limit.acquire('fifth'), isNull);
      firstAddress.removeLast()();
      final independent = limit.acquire('fifth');
      expect(independent, isNotNull);
      independent!();
      for (final release in [...firstAddress, ...otherAddresses]) {
        release();
      }
      expect(limit.acquire('first'), isNotNull);
    },
  );

  test('allows private, loopback and link-local addresses', () {
    for (final address in [
      '127.0.0.1',
      '10.0.0.5',
      '172.16.4.2',
      '172.31.255.1',
      '192.168.1.20',
      '169.254.10.1',
      '::1',
      'fe80::1',
      'fd00::1',
    ]) {
      expect(
        NetworkGuard.isAllowed(InternetAddress(address)),
        isTrue,
        reason: address,
      );
    }
  });

  test('blocks public addresses and CGNAT unless opted in', () {
    expect(NetworkGuard.isAllowed(InternetAddress('8.8.8.8')), isFalse);
    expect(NetworkGuard.isAllowed(InternetAddress('172.32.0.1')), isFalse);
    expect(NetworkGuard.isAllowed(InternetAddress('100.64.0.1')), isFalse);
    expect(
      NetworkGuard.isAllowed(InternetAddress('100.64.0.1'), allowCgnat: true),
      isTrue,
    );
  });
}
