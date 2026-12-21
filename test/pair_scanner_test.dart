import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/services/sync_tls.dart';
import 'package:locus_planner/features/mobile/pair_scanner_page.dart';

class _UnreadableImagePicker extends FilePicker {
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async => throw PlatformException(code: 'unreadable');
}

void main() {
  testWidgets('an unreadable QR image leaves manual entry available', (
    tester,
  ) async {
    FilePicker.platform = _UnreadableImagePicker();
    const channel = MethodChannel(
      'dev.steenbakker.mobile_scanner/scanner/method',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'state') return 0;
      if (call.method == 'request') return false;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const MaterialApp(home: PairScannerPage()));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Scan QR code from image'));
    await tester.pumpAndSettle();
    expect(find.text('Could not read that image.'), findsOneWidget);
    expect(find.text('Enter details manually'), findsOneWidget);
  });

  testWidgets('the camera error view explains the problem', (tester) async {
    var manualEntries = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PairScannerErrorView(
            error: 'Camera permission denied',
            onManualEntry: () => manualEntries++,
          ),
        ),
      ),
    );

    expect(find.text('Camera unavailable'), findsOneWidget);
    expect(find.textContaining('Camera permission denied'), findsOneWidget);

    await tester.tap(find.text('Enter details manually'));
    expect(manualEntries, 1);
  });

  test('a scan result distinguishes a payload from manual entry', () {
    const payload = SyncPairingPayload(
      host: '192.168.1.20',
      port: 43821,
      code: 'A1B2C3D4',
      fingerprint:
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    );

    const success = PairScanSuccess(payload);
    expect(success, isA<PairScanResult>());
    expect(success.payload.host, '192.168.1.20');
    expect(success.payload.code, 'A1B2C3D4');
    expect(const PairScanManualEntry(), isA<PairScanResult>());
  });
}
