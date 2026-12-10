import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:sinarharapan_app/features/reservation/presentation/check_in_modal.dart';
import 'package:sinarharapan_app/features/room_management/data/room_repository.dart';

void main() {
  group('Smart OCR & Identity Detection Tests', () {
    test('FlutterValidation verifies NIK and Phone formatting accurately', () {
      expect(FlutterValidation.validateIdNumber('3578012409890002', 'KTP'), isNull);
      expect(FlutterValidation.validateIdNumber('12345', 'KTP'), isNotNull);
      expect(FlutterValidation.validateIdNumber('C1234567', 'PASSPORT'), isNull);
      expect(FlutterValidation.validateIdNumber('901234567890', 'SIM'), isNull);

      expect(FlutterValidation.validateWa('081234567890'), isNull);
      expect(FlutterValidation.validateWa('+6281234567890'), isNull);
      expect(FlutterValidation.validateWa('12345'), isNotNull);
    });

    test('Detected NIK matches valid regex pattern for KTP', () {
      final nikRegex = RegExp(r'^\d{16}$');
      const testNik = '3578012409890002';
      expect(nikRegex.hasMatch(testNik), isTrue);
    });

    test('Filename fallback ignores generic camera names (IMG / WhatsApp) without fake name', () {
      final camRes = CheckInModal.parseIdentityFromFilenameFallback(
        filename: 'IMG_20261210_142233.jpg',
        documentType: 'KTP',
      );
      expect(camRes['idNumber'], isNull);
      expect(camRes['namaLengkap'], isNull);
      expect(camRes['confidence'], 0.0);

      final waRes = CheckInModal.parseIdentityFromFilenameFallback(
        filename: 'WhatsApp Image 2026-12-10 at 17.50.18.jpeg',
        documentType: 'KTP',
      );
      expect(waRes['idNumber'], isNull);
      expect(waRes['namaLengkap'], isNull);
    });

    test('Filename fallback still extracts valid NIK and guest name when present', () {
      final res = CheckInModal.parseIdentityFromFilenameFallback(
        filename: 'ktp_3578012409890002_Budi_Santoso.jpg',
        documentType: 'KTP',
      );
      expect(res['idNumber'], '3578012409890002');
      expect(res['namaLengkap'], 'BUDI SANTOSO');
    });

    test('prepareOcrImageBytes compresses oversized desktop images (>850KB) safely', () async {
      // Buat gambar BMP besar (> 1.5 MB) berukuran 2000x1200
      final bigCanvas = img.Image(width: 2000, height: 1200);
      img.fill(bigCanvas, color: img.ColorRgb8(240, 245, 250));
      final rawBmp = Uint8List.fromList(img.encodeBmp(bigCanvas));
      expect(rawBmp.length, greaterThan(850 * 1024));

      final prepared = await CheckInModal.prepareOcrImageBytes(rawBmp);
      expect(prepared.length, lessThan(rawBmp.length));
      expect(prepared.length, lessThan(500 * 1024));
    });
  });
}
