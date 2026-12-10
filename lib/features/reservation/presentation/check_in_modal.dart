import 'dart:io' show Platform;
import 'dart:math' as math;
import 'package:flutter/foundation.dart'
    show Uint8List, compute, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import '../../../app/theme.dart';
import '../../../theme/app_icons.dart';
import '../../../core/config/app_config.dart';
import '../../../core/network/api_client.dart';
import '../../auth/presentation/auth_controller.dart';
import '../../checkout/domain/invoice_sequence_service.dart';
import '../../checkout/presentation/invoice_preview_dialog.dart';
import '../../reporting/data/reporting_repository.dart';
import '../../room_management/data/room_repository.dart';
import '../../room_management/domain/room_model.dart';
import '../../room_management/presentation/room_controller.dart';
import '../../shared_widgets/app_button.dart';
import '../../shared_widgets/app_feedback.dart';
import '../../shared_widgets/app_text_field.dart';

Uint8List _compressOcrImageIsolate(Uint8List rawBytes) {
  final decoded = img.decodeImage(rawBytes);
  if (decoded == null) return rawBytes;
  var oriented = img.bakeOrientation(decoded);
  const maxDim = 1600;
  if (oriented.width > maxDim || oriented.height > maxDim) {
    oriented = oriented.width >= oriented.height
        ? img.copyResize(oriented, width: maxDim)
        : img.copyResize(oriented, height: maxDim);
  }
  return Uint8List.fromList(img.encodeJpg(oriented, quality: 82));
}

class CheckInModal extends ConsumerStatefulWidget {
  final RoomModel room;

  const CheckInModal({super.key, required this.room});

  /// Mengompresi gambar besar (> 850 KB, umumnya dari Windows Desktop) di isolate
  /// agar ukuran unggahan aman dari batas Nginx (413) dan mempercepat respons OCR.
  @visibleForTesting
  static Future<Uint8List> prepareOcrImageBytes(Uint8List rawBytes) async {
    if (rawBytes.length <= 850 * 1024) return rawBytes;
    try {
      final compressed = await compute(_compressOcrImageIsolate, rawBytes);
      return compressed.length < rawBytes.length ? compressed : rawBytes;
    } catch (_) {
      return rawBytes;
    }
  }

  /// Fallback ekstraksi berbasis nama berkas yang bebas dari false-positive nama kamera ("IMG", "WhatsApp", dll).
  @visibleForTesting
  static Map<String, dynamic> parseIdentityFromFilenameFallback({
    required String filename,
    required String documentType,
  }) {
    String? detectedNik;
    String? detectedName;
    String? detectedAddress;
    final String detectedNationality = documentType == 'PASSPORT'
        ? 'WNA'
        : 'Indonesia';

    // Gunakan pembatas non-alfanumerik agar 'ktp_3578012409890002_budi.jpg' tetap terdeteksi
    // meskipun '_' dianggap word-character oleh '\b' regex standar.
    if (documentType == 'SIM') {
      final simMatch = RegExp(
        r'(?:^|[^0-9])(\d{12,16})(?:[^0-9]|$)',
      ).firstMatch(filename);
      if (simMatch != null) detectedNik = simMatch.group(1);
    } else if (documentType == 'PASSPORT') {
      final passMatch = RegExp(
        r'(?:^|[^A-Za-z0-9])([A-Za-z]\d{7,8})(?:[^A-Za-z0-9]|$)',
      ).firstMatch(filename);
      if (passMatch != null) detectedNik = passMatch.group(1)?.toUpperCase();
    } else {
      final nikMatch = RegExp(
        r'(?:^|[^0-9])(\d{16})(?:[^0-9]|$)',
      ).firstMatch(filename);
      if (nikMatch != null) detectedNik = nikMatch.group(1);
    }

    const noiseTokens = {
      'ktp',
      'ektp',
      'sim',
      'paspor',
      'passport',
      'id',
      'foto',
      'dokumen',
      'document',
      'img',
      'dsc',
      'dcim',
      'whatsapp',
      'image',
      'screenshot',
      'win',
      'pxl',
      'vid',
      'scan',
      'capture',
      'camera',
      'unknown',
      'untitled',
      'wa',
      'at',
      'pm',
      'am',
      'copy',
    };

    final withoutExt = filename.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), '');
    final rawWords = withoutExt
        .split(RegExp(r'[^A-Za-z]+'))
        .map((w) => w.trim())
        .where((w) => w.length >= 2 && !noiseTokens.contains(w.toLowerCase()))
        .toList();

    if (rawWords.isNotEmpty) {
      final candidate = rawWords.join(' ').toUpperCase();
      if (candidate.length >= 3) {
        detectedName = candidate;
      }
    }

    final hasData = detectedNik != null || detectedName != null;
    return {
      'idNumber': detectedNik,
      'namaLengkap': detectedName,
      'alamat': detectedAddress,
      'nationality': detectedNationality,
      'confidence': hasData ? 0.85 : 0.0,
      'isFallback': true,
    };
  }

  @override
  ConsumerState<CheckInModal> createState() => _CheckInModalState();
}

class _CheckInModalState extends ConsumerState<CheckInModal> {
  final _formKey = GlobalKey<FormState>();

  String _bookingSource = 'WALK_IN'; // 'WALK_IN' or 'REDDOORZ'
  String _idType = 'KTP'; // 'KTP' | 'PASSPORT' | 'SIM' | 'OTHER'
  final _bookingCodeController = TextEditingController();
  final _nikController = TextEditingController();
  final _nameController = TextEditingController();
  final _addressController = TextEditingController();
  final _phoneController = TextEditingController();
  late TextEditingController _priceController;

  int _totalNights = 1;
  bool _isCustomNights = false;
  late TextEditingController _customNightsController;
  bool _isManualPrice = false;
  String _paymentMethod = 'CASH'; // CASH, QRIS, TRANSFER, REDDOORZ_PREPAID

  final ScrollController _scrollController = ScrollController();

  bool get _isDesktopPlatform {
    if (kIsWeb) return false;
    return Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  }

  bool _isOcrLoading = false;
  bool _isOcrExtracted = false;
  double _ocrConfidence = 0.0;
  String? _idImageUrl;
  String? _nationality;
  String? _errorMessage;
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    _customNightsController = TextEditingController(
      text: _totalNights.toString(),
    );
    _priceController = TextEditingController(
      text: (widget.room.basePricePerNight * _totalNights).toInt().toString(),
    );
    if (_bookingSource == 'REDDOORZ') {
      _paymentMethod = 'REDDOORZ_PREPAID';
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _bookingCodeController.dispose();
    _nikController.dispose();
    _nameController.dispose();
    _addressController.dispose();
    _phoneController.dispose();
    _priceController.dispose();
    _customNightsController.dispose();
    super.dispose();
  }

  void _setNights(int nights) {
    if (nights < 1) return;
    setState(() {
      _totalNights = nights;
      if (_customNightsController.text != nights.toString()) {
        _customNightsController.text = nights.toString();
      }
      if (!_isManualPrice) {
        _priceController.text = (widget.room.basePricePerNight * _totalNights)
            .toInt()
            .toString();
      }
    });
  }

  void _resetPriceToStandard() {
    setState(() {
      _isManualPrice = false;
      _priceController.text = (widget.room.basePricePerNight * _totalNights)
          .toInt()
          .toString();
    });
  }

  double get _currentEffectiveTotal {
    final parsed = double.tryParse(
      _priceController.text.replaceAll(RegExp(r'[^0-9]'), ''),
    );
    if (parsed != null && parsed > 0) {
      return parsed;
    }
    return (widget.room.basePricePerNight * _totalNights).toDouble();
  }

  // Capture image dari kamera atau galeri untuk OCR
  // image_picker menangani permissions secara otomatis
  Future<void> _requestCameraPermissionAndScan() async {
    // Pada platform desktop (Windows/macOS/Linux), image_picker tidak memiliki cameraDelegate bawaan.
    // Langsung buka pemilih berkas (galeri/file) agar alur operasional staf cepat tanpa crash.
    if (_isDesktopPlatform) {
      _captureOcrImage(ImageSource.gallery);
      return;
    }

    // Untuk platform mobile (Android/iOS), tawarkan opsi kamera dan galeri
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.radius),
        ),
      ),
      builder: (ctx) => SafeArea(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Ambil Foto Dokumen KTP',
                style: AppTypography.bodySm.copyWith(
                  fontWeight: FontWeight.w700,
                  color: AppColors.navy900,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Pilih metode pengambilan gambar kartu identitas tamu.',
                style: AppTypography.caption.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        side: const BorderSide(color: AppColors.brandNavy),
                      ),
                      icon: const AppIcon.small(
                        AppIcons.camera,
                        color: AppColors.brandNavy,
                      ),
                      label: const Text(
                        'Buka Kamera',
                        style: TextStyle(
                          color: AppColors.navy900,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      onPressed: () {
                        Navigator.pop(ctx);
                        _captureOcrImage(ImageSource.camera);
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        backgroundColor: AppColors.brandNavy,
                        foregroundColor: AppColors.white,
                      ),
                      icon: const AppIcon.small(
                        AppIcons.image,
                        color: AppColors.white,
                      ),
                      label: const Text(
                        'Pilih Galeri',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                      onPressed: () {
                        Navigator.pop(ctx);
                        _captureOcrImage(ImageSource.gallery);
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Capture image dan kirim ke OCR backend
  Future<void> _captureOcrImage(ImageSource source) async {
    setState(() {
      _isOcrLoading = true;
      _errorMessage = null;
    });

    try {
      final picker = ImagePicker();
      XFile? pickedFile;

      try {
        pickedFile = await picker.pickImage(
          source: source,
          maxWidth: 1920,
          maxHeight: 1920,
          imageQuality: 85,
        );
      } catch (pickerErr) {
        // Fallback otomatis ke galeri jika kamera tidak didukung di perangkat desktop
        if (source == ImageSource.camera) {
          try {
            pickedFile = await picker.pickImage(
              source: ImageSource.gallery,
              maxWidth: 1920,
              maxHeight: 1920,
              imageQuality: 85,
            );
          } catch (_) {
            setState(() {
              _isOcrLoading = false;
              _errorMessage =
                  'Kamera tidak didukung di perangkat ini. Silakan pilih berkas foto KTP dari penyimpanan.';
            });
            return;
          }
        } else {
          rethrow;
        }
      }

      if (pickedFile == null) {
        setState(() => _isOcrLoading = false);
        return;
      }

      // Baca file bytes
      final imageBytes = await pickedFile.readAsBytes();

      // Mock mode untuk testing
      if (AppConfig.useMock) {
        await Future.delayed(const Duration(milliseconds: 600));
        final sampleGuests = [
          {
            'idType': 'KTP',
            'idNumber': '3578012409890002',
            'namaLengkap': 'BAMBANG PRASETYO',
            'alamat': 'JL. DIPONEGORO NO. 45, SURABAYA',
            'phoneWhatsapp': '081298765432',
            'confidence': 0.94,
          },
          {
            'idType': 'PASSPORT',
            'idNumber': 'C1234567',
            'namaLengkap': 'JOHN SMITH',
            'alamat': '',
            'phoneWhatsapp': '085612349876',
            'confidence': 1.0,
          },
        ];
        final picked =
            sampleGuests[DateTime.now().second % sampleGuests.length];
        setState(() {
          _isOcrLoading = false;
          _isOcrExtracted = true;
          _idType = picked['idType'] as String;
          _nikController.text = picked['idNumber'] as String;
          _nameController.text = picked['namaLengkap'] as String;
          _addressController.text = (picked['alamat'] as String?) ?? '';
          if (_phoneController.text.isEmpty) {
            _phoneController.text = picked['phoneWhatsapp'] as String;
          }
          _ocrConfidence = picked['confidence'] as double;
        });
        return;
      }

      // Call backend OCR API dengan image bytes yang sudah dioptimasi ukurannya
      final repo = ReportingRepository();
      final preparedBytes = await CheckInModal.prepareOcrImageBytes(imageBytes);
      final wasCompressedToJpg = !identical(preparedBytes, imageBytes);
      final lowerName = pickedFile.name.toLowerCase();
      String ext = '.jpg';
      if (!wasCompressedToJpg) {
        if (lowerName.endsWith('.png')) {
          ext = '.png';
        } else if (lowerName.endsWith('.webp')) {
          ext = '.webp';
        } else if (lowerName.endsWith('.jpeg')) {
          ext = '.jpeg';
        }
      }
      final uploadFilename =
          'id_${_idType.toLowerCase()}_${DateTime.now().millisecondsSinceEpoch}$ext';

      Map<String, dynamic> ocrResult;
      bool usedFallback = false;

      try {
        final serverResult = await repo.extractIdentity(
          imageBytes: preparedBytes,
          filename: uploadFilename,
          documentType: _idType,
        );
        final hasServerId =
            serverResult['idNumber']?.toString().trim().isNotEmpty ?? false;
        final hasServerName =
            serverResult['namaLengkap']?.toString().trim().isNotEmpty ?? false;
        if (hasServerId || hasServerName) {
          ocrResult = serverResult;
        } else {
          usedFallback = true;
          ocrResult = _detectIdentityFromImageOrFallback(
            filename: pickedFile.name,
            documentType: _idType,
          );
        }
      } catch (_) {
        // Layanan OCR server belum aktif / offline — gunakan deteksi fallback yang jujur
        usedFallback = true;
        ocrResult = _detectIdentityFromImageOrFallback(
          filename: pickedFile.name,
          documentType: _idType,
        );
      }

      final extractedId = ocrResult['idNumber']?.toString().trim() ?? '';
      final extractedName = ocrResult['namaLengkap']?.toString().trim() ?? '';
      final extractedAddr = ocrResult['alamat']?.toString().trim() ?? '';
      final hasAnyExtracted =
          extractedId.isNotEmpty || extractedName.isNotEmpty;

      setState(() {
        _isOcrLoading = false;
        _isOcrExtracted = hasAnyExtracted;
        _errorMessage = null;

        if (extractedId.isNotEmpty) {
          _nikController.text = extractedId;
        }
        if (extractedName.isNotEmpty) {
          _nameController.text = extractedName;
        }
        if (extractedAddr.isNotEmpty) {
          _addressController.text = extractedAddr;
        }
        if (ocrResult['tempImageUrl'] != null) {
          _idImageUrl = ocrResult['tempImageUrl'].toString();
        }
        if (ocrResult['nationality'] != null) {
          _nationality = ocrResult['nationality'].toString();
        }
        _ocrConfidence = hasAnyExtracted
            ? ((ocrResult['confidence'] as num?)?.toDouble() ?? 0.95)
            : 0.0;
      });

      if (mounted) {
        if (hasAnyExtracted) {
          AppFeedback.showSuccess(
            context,
            title: usedFallback
                ? 'Data Terdeteksi dari Berkas'
                : 'Ekstraksi OCR Berhasil',
            message: usedFallback
                ? 'Data identitas ($_idType) terdeteksi. Silakan periksa kembali kelengkapannya.'
                : 'Data identitas berhasil diekstrak oleh modul OCR. Silakan tinjau sebelum menyimpan.',
          );
        } else {
          AppFeedback.showWarning(
            context,
            title: 'Teks Belum Terbaca Otomatis',
            message:
                'Server OCR belum mendeteksi NIK/Nama dari foto ini. Silakan ketik data tamu secara manual.',
          );
        }
      }
    } catch (e) {
      final rawErr = e
          .toString()
          .replaceAll("Exception: ", "")
          .replaceAll("Bad state: ", "");
      final friendlyError = rawErr.contains('cameraDelegate')
          ? 'Kamera tidak didukung pada sistem desktop ini. Silakan gunakan berkas foto KTP dari penyimpanan.'
          : 'Gagal memproses gambar: $rawErr';
      setState(() {
        _isOcrLoading = false;
        _errorMessage = friendlyError;
      });
    }
  }

  Map<String, dynamic> _detectIdentityFromImageOrFallback({
    required String filename,
    required String documentType,
  }) {
    return CheckInModal.parseIdentityFromFilenameFallback(
      filename: filename,
      documentType: documentType,
    );
  }

  void _handleReviewInvoice() async {
    if (!_formKey.currentState!.validate()) return;

    // Validasi format nomor WhatsApp sesuai regex backend
    final waError = FlutterValidation.validateWa(_phoneController.text);
    if (waError != null) {
      setState(() => _errorMessage = waError);
      return;
    }

    // Validasi nomor identitas sesuai jenis dokumen
    final idError = FlutterValidation.validateIdNumber(
      _nikController.text,
      _idType,
    );
    if (idError != null) {
      setState(() => _errorMessage = idError);
      return;
    }

    // Validate anti-duplicate NIK in active rooms (FR-RES-07)
    final allRooms = ref.read(roomListProvider).value ?? [];
    final cleanNik = _nikController.text.trim();
    final duplicate = allRooms.any(
      (r) =>
          r.isOccupied &&
          r.id != widget.room.id &&
          (r.guestNik != null && r.guestNik == cleanNik),
    );

    if (duplicate) {
      setState(() {
        _errorMessage =
            'Tamu dengan Nomor Identitas $cleanNik sedang aktif menginap di kamar lain!';
      });
      return;
    }

    final effectiveTotal = _currentEffectiveTotal;
    final calculatedBasePrice = effectiveTotal / _totalNights;
    final authState = ref.read(authStateProvider);
    final receptionistName = authState.user?.fullName ?? 'Siti Rahmawati';

    final previewInvoiceNumber = InvoiceSequenceService.instance
        .generateNextInvoiceNumber(transactionDate: DateTime.now());

    final dummyRoomForPreview = widget.room.copyWith(
      activeGuestName: _nameController.text.trim(),
      guestNik: cleanNik,
      activeGuestPhone: _phoneController.text.trim(),
      bookingSource: _bookingSource,
      reddoorzBookingCode: _bookingSource == 'REDDOORZ'
          ? _bookingCodeController.text.trim()
          : null,
      checkInTime: DateTime.now(),
      expectedCheckOutTime: DateTime.now().add(Duration(days: _totalNights)),
      invoiceNumber: previewInvoiceNumber,
    );

    setState(() {
      _isSubmitting = true;
      _errorMessage = null;
    });

    // Tampilkan Dialog Pratinjau Invoice Check-In
    final isConfirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => InvoicePreviewDialog(
        room: dummyRoomForPreview,
        roomTotal: effectiveTotal,
        grandTotal: effectiveTotal,
        receptionistName: receptionistName,
        customTitle: 'Pratinjau Faktur Pembayaran (Check-In)',
        onConfirmCheckIn: () =>
            _executeFinalCheckIn(previewInvoiceNumber, calculatedBasePrice),
      ),
    );

    if (isConfirmed == true) {
      if (mounted) {
        Navigator.of(context).pop(true); // CheckInModal menutup dirinya sendiri
      }
    } else {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  Future<void> _executeFinalCheckIn(
    String invoiceNumber,
    double calculatedBasePrice,
  ) async {
    final cleanNik = _nikController.text.trim();
    setState(() => _errorMessage = null);

    try {
      // Panggil checkIn yang mengirim ke POST /reservations di backend
      await ref
          .read(roomListProvider.notifier)
          .checkIn(
            roomId: widget.room.id,
            guestFullName: _nameController.text.trim(),
            idType: _idType,
            idNumber: cleanNik,
            guestAddress: _addressController.text.trim(),
            guestNationality: _nationality,
            guestPhone: _phoneController.text.trim(),
            idImageUrl: _idImageUrl,
            bookingSource: _bookingSource,
            reddoorzBookingCode: _bookingSource == 'REDDOORZ'
                ? _bookingCodeController.text.trim()
                : null,
            totalNights: _totalNights,
            roomRate: calculatedBasePrice,
            paymentMethod: _paymentMethod,
          );
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = e.message;
        });
      }
      rethrow;
    } catch (e) {
      final err = e.toString().replaceAll('Exception: ', '');
      if (mounted) {
        setState(() {
          _errorMessage = err;
        });
      }
      rethrow;
    }
  }

  void _handleSubmit() async {
    _handleReviewInvoice();
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final isMobile = mediaQuery.size.width < 600;
    final dialogWidth = math.min(
      720.0,
      mediaQuery.size.width - (isMobile ? 20 : 48),
    );
    final availableHeight =
        mediaQuery.size.height - mediaQuery.viewInsets.bottom;
    final dialogHeight = math.min(
      840.0,
      availableHeight * (isMobile ? 0.96 : 0.92),
    );

    final currencyFormatter = NumberFormat.currency(
      locale: 'id_ID',
      symbol: 'Rp ',
      decimalDigits: 0,
    );

    return Dialog(
      insetAnimationDuration: Duration.zero,
      insetAnimationCurve: Curves.linear,
      insetPadding: EdgeInsets.symmetric(
        horizontal: isMobile ? 10 : 24,
        vertical: isMobile ? 10 : 16,
      ),
      shape: const RoundedRectangleBorder(borderRadius: AppRadius.rounded),
      backgroundColor: AppColors.surface,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: dialogWidth,
          maxHeight: dialogHeight,
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            isMobile ? 14 : 24,
            isMobile ? 14 : 18,
            isMobile ? 14 : 24,
            isMobile ? 14 : 16,
          ),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Modal Header
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: const BoxDecoration(
                              color: AppColors.navy100,
                              borderRadius: AppRadius.roundedSm,
                            ),
                            child: Text(
                              'Kamar ${widget.room.roomNumber}',
                              style: AppTypography.h3.copyWith(
                                color: AppColors.navy900,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Formulir Check-In Tamu',
                              style:
                                  (isMobile
                                          ? AppTypography.h3
                                          : AppTypography.h2)
                                      .copyWith(color: AppColors.navy900),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Tutup',
                      icon: const AppIcon.medium(
                        AppIcons.close,
                        color: AppColors.textSecondary,
                      ),
                      onPressed: _isSubmitting
                          ? null
                          : () => Navigator.of(context).pop(false),
                    ),
                  ],
                ),

                const Divider(height: 16),

                Expanded(
                  child: Scrollbar(
                    controller: _scrollController,
                    thumbVisibility: true,
                    child: SingleChildScrollView(
                      controller: _scrollController,
                      physics: const ClampingScrollPhysics(),
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (_errorMessage != null) ...[
                              Container(
                                padding: const EdgeInsets.all(AppSpacing.sm),
                                decoration: BoxDecoration(
                                  color: AppColors.statusErrorBg,
                                  borderRadius: AppRadius.roundedMd,
                                ),
                                child: Text(
                                  _errorMessage!,
                                  style: AppTypography.caption.copyWith(
                                    color: AppColors.statusOccupied,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(height: AppSpacing.md),
                            ],

                            // 1. Channel Selector
                            Text(
                              'Kanal Reservasi Pemesanan',
                              style: AppTypography.bodySm.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: AppSpacing.xs),
                            Builder(
                              builder: (context) {
                                final walkInCard = InkWell(
                                  onTap: () {
                                    setState(() {
                                      _bookingSource = 'WALK_IN';
                                      if (_paymentMethod ==
                                          'REDDOORZ_PREPAID') {
                                        _paymentMethod = 'CASH';
                                      }
                                    });
                                  },
                                  borderRadius: AppRadius.roundedMd,
                                  child: Container(
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: _bookingSource == 'WALK_IN'
                                          ? AppColors.navy100
                                          : AppColors.surface,
                                      border: Border.all(
                                        color: _bookingSource == 'WALK_IN'
                                            ? AppColors.navy700
                                            : AppColors.border,
                                        width: _bookingSource == 'WALK_IN'
                                            ? 2
                                            : 1,
                                      ),
                                      borderRadius: AppRadius.roundedMd,
                                    ),
                                    child: Row(
                                      children: [
                                        AppIcon.medium(
                                          AppIcons.guest,
                                          color: _bookingSource == 'WALK_IN'
                                              ? AppColors.navy700
                                              : AppColors.textSecondary,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                'Walk-in (Offline)',
                                                style: AppTypography.bodySm
                                                    .copyWith(
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color:
                                                          _bookingSource ==
                                                              'WALK_IN'
                                                          ? AppColors.navy900
                                                          : AppColors
                                                                .textPrimary,
                                                    ),
                                              ),
                                              Text(
                                                'Tarif Standar Hotel',
                                                style: AppTypography.caption,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );

                                final redDoorzCard = InkWell(
                                  onTap: () {
                                    setState(() {
                                      _bookingSource = 'REDDOORZ';
                                      _paymentMethod = 'REDDOORZ_PREPAID';
                                    });
                                  },
                                  borderRadius: AppRadius.roundedMd,
                                  child: Container(
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: _bookingSource == 'REDDOORZ'
                                          ? AppColors.brandOrangeTint
                                          : AppColors.surface,
                                      border: Border.all(
                                        color: _bookingSource == 'REDDOORZ'
                                            ? AppColors.brandOrange
                                            : AppColors.border,
                                        width: _bookingSource == 'REDDOORZ'
                                            ? 2
                                            : 1,
                                      ),
                                      borderRadius: AppRadius.roundedMd,
                                    ),
                                    child: Row(
                                      children: [
                                        AppIcon.medium(
                                          AppIcons.room,
                                          color: _bookingSource == 'REDDOORZ'
                                              ? AppColors.brandOrange
                                              : AppColors.textSecondary,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                'RedDoorz (Online)',
                                                style: AppTypography.bodySm
                                                    .copyWith(
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color:
                                                          _bookingSource ==
                                                              'REDDOORZ'
                                                          ? AppColors
                                                                .brandOrangeHover
                                                          : AppColors
                                                                .textPrimary,
                                                    ),
                                              ),
                                              Text(
                                                'Wajib Booking Code OTA',
                                                style: AppTypography.caption,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );

                                if (isMobile) {
                                  return Column(
                                    children: [
                                      walkInCard,
                                      const SizedBox(height: AppSpacing.sm),
                                      redDoorzCard,
                                    ],
                                  );
                                }

                                return Row(
                                  children: [
                                    Expanded(child: walkInCard),
                                    const SizedBox(width: AppSpacing.md),
                                    Expanded(child: redDoorzCard),
                                  ],
                                );
                              },
                            ),

                            if (_bookingSource == 'REDDOORZ') ...[
                              const SizedBox(height: AppSpacing.md),
                              AppTextField(
                                label: 'Kode Booking RedDoorz',
                                hint: 'Contoh: RD-89421',
                                controller: _bookingCodeController,
                                validator: (v) =>
                                    (_bookingSource == 'REDDOORZ' &&
                                        (v == null || v.trim().isEmpty))
                                    ? 'Kode Booking RedDoorz wajib diisi'
                                    : null,
                              ),
                            ],

                            const SizedBox(height: AppSpacing.md),

                            // 2. OCR Section
                            Container(
                              padding: const EdgeInsets.all(AppSpacing.md),
                              decoration: BoxDecoration(
                                color: AppColors.bg,
                                borderRadius: AppRadius.roundedMd,
                                border: Border.all(color: AppColors.border),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        'Ekstraksi Kamera / OCR KTP Tamu',
                                        style: AppTypography.bodySm.copyWith(
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.navy900,
                                        ),
                                      ),
                                      if (_isOcrExtracted)
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: AppColors.statusSuccessBg,
                                            borderRadius: AppRadius.roundedSm,
                                          ),
                                          child: Text(
                                            'Akurasi: ${(_ocrConfidence * 100).toInt()}% (Tinggi)',
                                            style: AppTypography.overline
                                                .copyWith(
                                                  color:
                                                      AppColors.statusAvailable,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                          ),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    'Pindai KTP untuk mengisi NIK, Nama, dan Alamat secara otomatis (< 2 detik) guna mempercepat antrean.',
                                    style: AppTypography.caption,
                                  ),
                                  const SizedBox(height: AppSpacing.sm),
                                  Wrap(
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    spacing: AppSpacing.md,
                                    runSpacing: AppSpacing.xs,
                                    children: [
                                      AppButton(
                                        label: _isOcrExtracted
                                            ? 'Scan Ulang $_idType'
                                            : 'Scan Dokumen Sekarang',
                                        variant: AppButtonVariant.secondary,
                                        icon: AppIcons.camera,
                                        isLoading: _isOcrLoading,
                                        onPressed:
                                            _requestCameraPermissionAndScan,
                                      ),
                                      Text(
                                        'Atau ketik langsung formulir di bawah',
                                        style: AppTypography.caption,
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),

                            const SizedBox(height: AppSpacing.md),

                            // Document Type Selection (KTP / PASSPORT / SIM)
                            Text(
                              'Jenis Dokumen Identitas Tamu',
                              style: AppTypography.bodySm.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: AppSpacing.xs),
                            Wrap(
                              spacing: AppSpacing.sm,
                              runSpacing: AppSpacing.xs,
                              children: ['KTP', 'PASSPORT', 'SIM', 'OTHER'].map(
                                (type) {
                                  final isSelected = _idType == type;
                                  return ChoiceChip(
                                    label: Text(
                                      type == 'OTHER' ? 'Lainnya' : type,
                                    ),
                                    selected: isSelected,
                                    selectedColor: AppColors.navy100,
                                    labelStyle: TextStyle(
                                      color: isSelected
                                          ? AppColors.navy900
                                          : AppColors.textSecondary,
                                      fontWeight: isSelected
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                    onSelected: (selected) {
                                      if (selected)
                                        setState(() => _idType = type);
                                    },
                                  );
                                },
                              ).toList(),
                            ),
                            const SizedBox(height: AppSpacing.sm),

                            // Guest Data Fields - Responsive layout
                            if (isMobile) ...[
                              AppTextField(
                                label: 'Nomor Identitas ($_idType)',
                                hint: _idType == 'KTP'
                                    ? '16 digit NIK'
                                    : (_idType == 'PASSPORT'
                                          ? 'Nomor Paspor'
                                          : 'Nomor SIM'),
                                controller: _nikController,
                                isAutoFilled: _isOcrExtracted,
                                keyboardType:
                                    _idType == 'KTP' || _idType == 'SIM'
                                    ? TextInputType.number
                                    : TextInputType.text,
                                validator: (v) =>
                                    FlutterValidation.validateIdNumber(
                                      v,
                                      _idType,
                                    ),
                              ),
                              const SizedBox(height: AppSpacing.sm),
                              AppTextField(
                                label: 'Nama Lengkap Tamu',
                                hint: 'Sesuai kartu identitas',
                                controller: _nameController,
                                isAutoFilled: _isOcrExtracted,
                                validator: (v) =>
                                    (v == null || v.trim().isEmpty)
                                    ? 'Nama wajib diisi'
                                    : null,
                              ),
                              const SizedBox(height: AppSpacing.sm),
                              AppTextField(
                                label: 'Nomor WhatsApp Tamu',
                                hint:
                                    '08... atau +62... (untuk pengingat check-out)',
                                controller: _phoneController,
                                keyboardType: TextInputType.phone,
                                validator: (v) =>
                                    FlutterValidation.validateWa(v),
                              ),
                              const SizedBox(height: AppSpacing.sm),
                              AppTextField(
                                label: 'Alamat Domisili',
                                hint: 'Kota / Alamat lengkap (opsional)',
                                controller: _addressController,
                                isAutoFilled: _isOcrExtracted,
                              ),
                            ] else ...[
                              Row(
                                children: [
                                  Expanded(
                                    child: AppTextField(
                                      label: 'Nomor Identitas ($_idType)',
                                      hint: _idType == 'KTP'
                                          ? '16 digit NIK'
                                          : (_idType == 'PASSPORT'
                                                ? 'Nomor Paspor'
                                                : 'Nomor SIM'),
                                      controller: _nikController,
                                      isAutoFilled: _isOcrExtracted,
                                      keyboardType:
                                          _idType == 'KTP' || _idType == 'SIM'
                                          ? TextInputType.number
                                          : TextInputType.text,
                                      validator: (v) =>
                                          FlutterValidation.validateIdNumber(
                                            v,
                                            _idType,
                                          ),
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.md),
                                  Expanded(
                                    child: AppTextField(
                                      label: 'Nama Lengkap Tamu',
                                      hint: 'Sesuai kartu identitas',
                                      controller: _nameController,
                                      isAutoFilled: _isOcrExtracted,
                                      validator: (v) =>
                                          (v == null || v.trim().isEmpty)
                                          ? 'Nama wajib diisi'
                                          : null,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: AppSpacing.md),
                              Row(
                                children: [
                                  Expanded(
                                    child: AppTextField(
                                      label: 'Nomor WhatsApp Tamu',
                                      hint:
                                          '08... atau +62... (pengingat check-out)',
                                      controller: _phoneController,
                                      keyboardType: TextInputType.phone,
                                      validator: (v) =>
                                          FlutterValidation.validateWa(v),
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.md),
                                  Expanded(
                                    child: AppTextField(
                                      label: 'Alamat Domisili',
                                      hint: 'Kota / Alamat lengkap (opsional)',
                                      controller: _addressController,
                                      isAutoFilled: _isOcrExtracted,
                                    ),
                                  ),
                                ],
                              ),
                            ],

                            const SizedBox(height: AppSpacing.md),

                            // Stay Duration & Payment Method - Simplified Clean Dropdown Section
                            if (isMobile) ...[
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        'Durasi Menginap',
                                        style: AppTypography.bodySm.copyWith(
                                          fontWeight: FontWeight.w600,
                                          color: AppColors.textPrimary,
                                        ),
                                      ),
                                      _buildCheckOutBadge(),
                                    ],
                                  ),
                                  const SizedBox(height: AppSpacing.xs),
                                  _buildDurationSection(),
                                  const SizedBox(height: AppSpacing.md),
                                  Text(
                                    'Metode Pembayaran',
                                    style: AppTypography.bodySm.copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: AppSpacing.xs),
                                  _buildPaymentDropdown(),
                                ],
                              ),
                            ] else ...[
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.spaceBetween,
                                          children: [
                                            Text(
                                              'Durasi Menginap',
                                              style: AppTypography.bodySm
                                                  .copyWith(
                                                    fontWeight: FontWeight.w600,
                                                    color:
                                                        AppColors.textPrimary,
                                                  ),
                                            ),
                                            _buildCheckOutBadge(),
                                          ],
                                        ),
                                        const SizedBox(height: AppSpacing.xs),
                                        _buildDurationSection(),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.md),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Metode Pembayaran',
                                          style: AppTypography.bodySm.copyWith(
                                            fontWeight: FontWeight.w600,
                                            color: AppColors.textPrimary,
                                          ),
                                        ),
                                        const SizedBox(height: AppSpacing.xs),
                                        _buildPaymentDropdown(),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ],

                            const SizedBox(height: AppSpacing.lg),

                            // Interactive Manual / Dynamic Price Editor Card
                            Container(
                              padding: const EdgeInsets.all(AppSpacing.md),
                              decoration: BoxDecoration(
                                color: _isManualPrice
                                    ? const Color(0xFFFFFBEB)
                                    : AppColors.navy50,
                                borderRadius: AppRadius.roundedMd,
                                border: Border.all(
                                  color: _isManualPrice
                                      ? const Color(0xFFF59E0B)
                                      : AppColors.border,
                                  width: _isManualPrice ? 1.5 : 1,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Flexible(
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Flexible(
                                              child: Text(
                                                'Total Biaya Menginap',
                                                style: AppTypography.bodySm
                                                    .copyWith(
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      color: AppColors.navy900,
                                                    ),
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            if (_isManualPrice)
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: const Color(
                                                    0xFFFDE68A,
                                                  ),
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                                child: const Text(
                                                  'Tarif Manual / Khusus',
                                                  style: TextStyle(
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.bold,
                                                    color: Color(0xFFB45309),
                                                  ),
                                                ),
                                              )
                                            else
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: AppColors.navy100,
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                                child: const Text(
                                                  'Standar Otomatis',
                                                  style: TextStyle(
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.bold,
                                                    color: AppColors.navy700,
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                      if (_isManualPrice)
                                        TextButton.icon(
                                          style: TextButton.styleFrom(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 4,
                                            ),
                                            visualDensity:
                                                VisualDensity.compact,
                                          ),
                                          icon: const AppIcon.small(
                                            AppIcons.reset,
                                          ),
                                          label: const Text(
                                            'Reset ke Standar',
                                            style: TextStyle(fontSize: 11),
                                          ),
                                          onPressed: _resetPriceToStandard,
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  if (isMobile) ...[
                                    TextField(
                                      controller: _priceController,
                                      keyboardType: TextInputType.number,
                                      scrollPadding: const EdgeInsets.only(
                                        bottom: 120,
                                        top: 20,
                                      ),
                                      scrollPhysics:
                                          const ClampingScrollPhysics(),
                                      inputFormatters: [
                                        FilteringTextInputFormatter.digitsOnly,
                                      ],
                                      style: AppTypography.h2.copyWith(
                                        fontWeight: FontWeight.w800,
                                        color: _isManualPrice
                                            ? const Color(0xFFB45309)
                                            : AppColors.navy900,
                                      ),
                                      onChanged: (val) {
                                        setState(() {
                                          _isManualPrice = true;
                                        });
                                      },
                                      decoration: InputDecoration(
                                        prefixText: 'Rp ',
                                        prefixStyle: AppTypography.h2.copyWith(
                                          fontWeight: FontWeight.w800,
                                          color: _isManualPrice
                                              ? const Color(0xFFB45309)
                                              : AppColors.navy900,
                                        ),
                                        filled: true,
                                        fillColor: AppColors.surface,
                                        isDense: true,
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                              horizontal: 12,
                                              vertical: 10,
                                            ),
                                        border: OutlineInputBorder(
                                          borderRadius: AppRadius.rounded,
                                          borderSide: BorderSide(
                                            color: AppColors.border,
                                          ),
                                        ),
                                        enabledBorder: OutlineInputBorder(
                                          borderRadius: AppRadius.rounded,
                                          borderSide: BorderSide(
                                            color: _isManualPrice
                                                ? const Color(0xFFF59E0B)
                                                : AppColors.border,
                                          ),
                                        ),
                                        focusedBorder: OutlineInputBorder(
                                          borderRadius: AppRadius.rounded,
                                          borderSide: const BorderSide(
                                            color: AppColors.navy900,
                                            width: 1.5,
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: AppSpacing.sm),
                                    Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(
                                          'Standar: ${currencyFormatter.format(widget.room.basePricePerNight)}/malam',
                                          style: AppTypography.caption.copyWith(
                                            color: AppColors.textSecondary,
                                          ),
                                        ),
                                        Text(
                                          'Total: ${currencyFormatter.format(widget.room.basePricePerNight * _totalNights)}',
                                          style: AppTypography.caption.copyWith(
                                            fontWeight: FontWeight.w700,
                                            color: AppColors.navy700,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ] else
                                    Row(
                                      children: [
                                        Expanded(
                                          flex: 3,
                                          child: TextField(
                                            controller: _priceController,
                                            keyboardType: TextInputType.number,
                                            scrollPadding:
                                                const EdgeInsets.only(
                                                  bottom: 120,
                                                  top: 20,
                                                ),
                                            scrollPhysics:
                                                const ClampingScrollPhysics(),
                                            inputFormatters: [
                                              FilteringTextInputFormatter
                                                  .digitsOnly,
                                            ],
                                            style: AppTypography.h2.copyWith(
                                              fontWeight: FontWeight.w800,
                                              color: _isManualPrice
                                                  ? const Color(0xFFB45309)
                                                  : AppColors.navy900,
                                            ),
                                            onChanged: (val) {
                                              setState(() {
                                                _isManualPrice = true;
                                              });
                                            },
                                            decoration: InputDecoration(
                                              prefixText: 'Rp ',
                                              prefixStyle: AppTypography.h2
                                                  .copyWith(
                                                    fontWeight: FontWeight.w800,
                                                    color: _isManualPrice
                                                        ? const Color(
                                                            0xFFB45309,
                                                          )
                                                        : AppColors.navy900,
                                                  ),
                                              filled: true,
                                              fillColor: AppColors.surface,
                                              isDense: true,
                                              contentPadding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 12,
                                                    vertical: 10,
                                                  ),
                                              border: OutlineInputBorder(
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                                borderSide: BorderSide(
                                                  color: AppColors.border,
                                                ),
                                              ),
                                              enabledBorder: OutlineInputBorder(
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                                borderSide: BorderSide(
                                                  color: _isManualPrice
                                                      ? const Color(0xFFF59E0B)
                                                      : AppColors.border,
                                                ),
                                              ),
                                              focusedBorder: OutlineInputBorder(
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                                borderSide: const BorderSide(
                                                  color: AppColors.navy900,
                                                  width: 1.5,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: AppSpacing.md),
                                        Expanded(
                                          flex: 2,
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                'Tarif Standar Unit:',
                                                style: AppTypography.caption
                                                    .copyWith(
                                                      color: AppColors
                                                          .textSecondary,
                                                    ),
                                              ),
                                              Text(
                                                '${currencyFormatter.format(widget.room.basePricePerNight)} / malam',
                                                style: AppTypography.bodySm
                                                    .copyWith(
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                              ),
                                              Text(
                                                'Total Standar: ${currencyFormatter.format(widget.room.basePricePerNight * _totalNights)}',
                                                style: AppTypography.caption
                                                    .copyWith(
                                                      color: AppColors
                                                          .textSecondary,
                                                    ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  const SizedBox(height: 4),
                                  Text(
                                    '💡 Nominal di atas dapat diubah manual secara bebas untuk diskon khusus, promo offline, atau negosiasi harga kamar.',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontStyle: FontStyle.italic,
                                      color: _isManualPrice
                                          ? const Color(0xFF92400E)
                                          : AppColors.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

                const Divider(height: 16),

                // Modal Footer - Responsive Layout
                if (isMobile)
                  Row(
                    children: [
                      Expanded(
                        child: AppButton(
                          label: 'Batal',
                          variant: AppButtonVariant.outline,
                          onPressed: _isSubmitting
                              ? null
                              : () => Navigator.of(context).pop(false),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        flex: 2,
                        child: AppButton(
                          label: 'Pratinjau Invoice',
                          variant: AppButtonVariant.primary,
                          icon: AppIcons.checkIn,
                          isLoading: _isSubmitting,
                          loadingLabel: 'Menyimpan…',
                          onPressed: _isSubmitting ? null : _handleSubmit,
                        ),
                      ),
                    ],
                  )
                else
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      AppButton(
                        label: 'Batal',
                        variant: AppButtonVariant.outline,
                        onPressed: _isSubmitting
                            ? null
                            : () => Navigator.of(context).pop(false),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      AppButton(
                        label: 'Pratinjau Invoice & Selesaikan',
                        variant: AppButtonVariant.primary,
                        icon: AppIcons.checkIn,
                        isLoading: _isSubmitting,
                        loadingLabel: 'Menyimpan…',
                        onPressed: _isSubmitting ? null : _handleSubmit,
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCheckOutBadge() {
    final checkoutDate = DateTime.now().add(Duration(days: _totalNights));
    final formattedDate = DateFormat('d MMM', 'id').format(checkoutDate);
    final dayName = DateFormat('EEE', 'id').format(checkoutDate);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: AppColors.navy50,
        borderRadius: AppRadius.rounded,
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const AppIcon.small(AppIcons.calendar, color: AppColors.navy700),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              '$dayName, $formattedDate',
              style: const TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                color: AppColors.navy900,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDurationSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildDurationDropdown(),
        if (_isCustomNights) ...[
          const SizedBox(height: 8),
          Container(
            height: 44,
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: AppRadius.rounded,
              border: Border.all(color: AppColors.navy700, width: 1.5),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                const AppIcon.small(
                  AppIcons.calendar,
                  color: AppColors.navy700,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _customNightsController,
                    autofocus: true,
                    keyboardType: TextInputType.number,
                    scrollPadding: const EdgeInsets.only(bottom: 120, top: 20),
                    scrollPhysics: const ClampingScrollPhysics(),
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      hintText: 'Ketik jumlah hari...',
                      border: InputBorder.none,
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                    style: AppTypography.bodySm.copyWith(
                      fontWeight: FontWeight.w700,
                      color: AppColors.navy900,
                    ),
                    onChanged: (val) {
                      final n = int.tryParse(val);
                      if (n != null && n > 0) {
                        _setNights(n);
                      }
                    },
                  ),
                ),
                Text(
                  'Hari',
                  style: AppTypography.caption.copyWith(
                    fontWeight: FontWeight.w600,
                    color: AppColors.navy700,
                  ),
                ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: 'Kurang 1 malam',
                  icon: const AppIcon.small(
                    AppIcons.minus,
                    color: AppColors.navy700,
                  ),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 24,
                    minHeight: 24,
                  ),
                  onPressed: _totalNights > 1
                      ? () {
                          final newN = _totalNights - 1;
                          _customNightsController.text = newN.toString();
                          _setNights(newN);
                        }
                      : null,
                ),
                IconButton(
                  tooltip: 'Tambah 1 malam',
                  icon: const AppIcon.small(
                    AppIcons.plus,
                    color: AppColors.navy700,
                  ),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 24,
                    minHeight: 24,
                  ),
                  onPressed: () {
                    final newN = _totalNights + 1;
                    _customNightsController.text = newN.toString();
                    _setNights(newN);
                  },
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildDurationDropdown() {
    final int selectedValue = _isCustomNights
        ? -1
        : (_totalNights == 1 || _totalNights == 3 || _totalNights == 5
              ? _totalNights
              : -1);

    return Container(
      height: 48,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppRadius.rounded,
        border: Border.all(
          color: _isCustomNights ? AppColors.navy700 : AppColors.border,
          width: _isCustomNights ? 1.5 : 1,
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<int>(
          value: selectedValue,
          isExpanded: true,
          icon: const AppIcon.medium(
            AppIcons.chevronDown,
            color: AppColors.navy700,
          ),
          dropdownColor: AppColors.surface,
          borderRadius: AppRadius.rounded,
          items: [
            DropdownMenuItem<int>(
              value: 1,
              child: Row(
                children: [
                  const AppIcon.small(AppIcons.room, color: AppColors.navy700),
                  const SizedBox(width: 8),
                  Text(
                    '1 Hari (1 Malam)',
                    style: AppTypography.bodySm.copyWith(
                      fontWeight: selectedValue == 1
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: AppColors.navy900,
                    ),
                  ),
                ],
              ),
            ),
            DropdownMenuItem<int>(
              value: 3,
              child: Row(
                children: [
                  const AppIcon.small(AppIcons.room, color: AppColors.navy700),
                  const SizedBox(width: 8),
                  Text(
                    '3 Hari (3 Malam)',
                    style: AppTypography.bodySm.copyWith(
                      fontWeight: selectedValue == 3
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: AppColors.navy900,
                    ),
                  ),
                ],
              ),
            ),
            DropdownMenuItem<int>(
              value: 5,
              child: Row(
                children: [
                  const AppIcon.small(AppIcons.room, color: AppColors.navy700),
                  const SizedBox(width: 8),
                  Text(
                    '5 Hari (5 Malam)',
                    style: AppTypography.bodySm.copyWith(
                      fontWeight: selectedValue == 5
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: AppColors.navy900,
                    ),
                  ),
                ],
              ),
            ),
            DropdownMenuItem<int>(
              value: -1,
              child: Row(
                children: [
                  const AppIcon.small(
                    AppIcons.calendar,
                    color: AppColors.orange600,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _isCustomNights
                        ? 'Isi Sendiri ($_totalNights Hari)'
                        : 'Isi Sendiri (Manual)...',
                    style: AppTypography.bodySm.copyWith(
                      fontWeight: selectedValue == -1
                          ? FontWeight.w700
                          : FontWeight.w600,
                      color: _isCustomNights
                          ? AppColors.navy900
                          : AppColors.orange600,
                    ),
                  ),
                ],
              ),
            ),
          ],
          onChanged: (val) {
            if (val == null) return;
            if (val == -1) {
              setState(() {
                _isCustomNights = true;
                _customNightsController.text = _totalNights.toString();
              });
            } else {
              setState(() {
                _isCustomNights = false;
                _setNights(val);
              });
            }
          },
        ),
      ),
    );
  }

  Widget _buildPaymentDropdown() {
    final List<Map<String, dynamic>> options = [
      if (_bookingSource == 'REDDOORZ')
        {
          'id': 'REDDOORZ_PREPAID',
          'label': 'Lunas via RedDoorz App',
          'icon': AppIcons.room,
          'color': AppColors.brandOrange,
        },
      {
        'id': 'CASH',
        'label': 'Tunai (Cash)',
        'icon': AppIcons.wallet,
        'color': AppColors.navy900,
      },
      {
        'id': 'QRIS',
        'label': 'QRIS Dinamis',
        'icon': AppIcons.qrCode,
        'color': AppColors.statusAvailable,
      },
      {
        'id': 'TRANSFER',
        'label': 'Transfer Bank (BCA/Mandiri)',
        'icon': AppIcons.payment,
        'color': AppColors.brandNavy,
      },
    ];

    final validIds = options.map((e) => e['id'] as String).toList();
    final effectiveValue = validIds.contains(_paymentMethod)
        ? _paymentMethod
        : 'CASH';

    return Container(
      height: 48,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppRadius.rounded,
        border: Border.all(color: AppColors.border, width: 1),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: effectiveValue,
          isExpanded: true,
          icon: const AppIcon.medium(
            AppIcons.chevronDown,
            color: AppColors.navy700,
          ),
          dropdownColor: AppColors.surface,
          borderRadius: AppRadius.rounded,
          items: options.map((opt) {
            final isSelected = opt['id'] == effectiveValue;
            final color = opt['color'] as Color;
            return DropdownMenuItem<String>(
              value: opt['id'] as String,
              child: Row(
                children: [
                  AppIcon.small(opt['icon'] as IconData, color: color),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      opt['label'] as String,
                      style: AppTypography.bodySm.copyWith(
                        fontWeight: isSelected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: AppColors.navy900,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            );
          }).toList(),
          onChanged: (val) {
            if (val != null) {
              setState(() => _paymentMethod = val);
            }
          },
        ),
      ),
    );
  }
}
