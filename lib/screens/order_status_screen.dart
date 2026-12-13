import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../controllers/auth_controller.dart';
import '../controllers/booking_controller.dart';
import '../controllers/vehicle_controller.dart';
import '../core/constants/api_constants.dart';
import '../core/network/api_client.dart';
import '../core/network/payment_api_service.dart';
import '../core/util/berkas_unduhan.dart';
import '../core/util/format_tanggal.dart';
import '../core/util/pesan_galat.dart';
import '../data/remote/document_api_service.dart';
import '../models/booking_document_model.dart';
import '../models/booking_model.dart';
import '../models/payment_model.dart';
import '../services/media_permission_service.dart';
import '../services/notification_service.dart';
import '../widgets/order_state_banner.dart';
import '../widgets/refund_account_form.dart';
import '../theme/app_colors.dart';
import '../theme/app_spacing.dart';
import '../widgets/custom_app_bar.dart';
import '../widgets/standard_bottom_sheet.dart';
import '../widgets/unified_document_uploader.dart';
import 'chat_support_screen.dart';
import 'date_time_screen.dart';
import 'main_navigation_screen.dart';
import '../theme/app_typography.dart';
import '../widgets/gambar_kendaraan.dart';
import '../widgets/payment_countdown_chip.dart';

Future<(String, bool)?> _cekIzinSumberGambar(ImageSource source) async {
  final isCamera = source == ImageSource.camera;
  final status = isCamera
      ? await MediaPermissionService.requestCameraPermission()
      : await MediaPermissionService.requestGalleryPermission();

  if (status == MediaPermissionStatus.granted) return null;
  if (status == MediaPermissionStatus.permanentlyDenied) {
    return (
      isCamera
          ? 'Izin kamera ditolak. Aktifkan di Pengaturan.'
          : 'Izin galeri ditolak. Aktifkan di Pengaturan.',
      true,
    );
  }
  return (isCamera ? 'Izin kamera diperlukan.' : 'Izin galeri diperlukan.', false);
}

(String, bool) _pesanErrorPilihGambar(Object error) {
  if (error is PlatformException) {
    switch (error.code) {
      case 'camera_access_denied':
        return ('Izin kamera ditolak. Aktifkan di Pengaturan.', true);
      case 'photo_access_denied':
        return ('Izin galeri ditolak. Aktifkan di Pengaturan.', true);
      case 'camera_unavailable':
        return ('Kamera tidak tersedia.', false);
    }
  }
  return (PesanGalat.ramah('Berkas tidak dapat dipilih', galat: error), false);
}

void _tampilkanSnackBarErrorMedia(
  BuildContext context,
  String pesan, {
  bool bukaPengaturan = false,
}) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(pesan),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      backgroundColor: const Color(0xFFDC2626),
      action: bukaPengaturan
          ? SnackBarAction(
              label: 'Pengaturan',
              textColor: Colors.white,
              onPressed: MediaPermissionService.openSettings,
            )
          : null,
    ),
  );
}

/// Layar pelacakan status pesanan (Frame 07)
/// Mengikuti alur stepper Figma dengan penambahan tahap Menunggu Pembayaran
/// Menjalankan verifikasi tarif final admin 10 detik di latar belakang dan memicu notifikasi native sistem
class OrderStatusScreen extends StatefulWidget {
  final BookingModel? booking;
  final bool fromOrderSubmission;
  final BookingDocumentModel? initialDocument;
  final PaymentModel? initialPayment;

  const OrderStatusScreen({
    super.key,
    this.booking,
    this.fromOrderSubmission = false,
    this.initialDocument,
    this.initialPayment,
  });

  @override
  State<OrderStatusScreen> createState() => _OrderStatusScreenState();
}

class _OrderStatusScreenState extends State<OrderStatusScreen> with WidgetsBindingObserver {
  /// Jeda antar pemeriksaan status pesanan.
  ///
  /// Lima detik terlalu rapat untuk sekadar menunggu admin; 30 detik sudah cukup
  /// responsif dan jauh lebih hemat baterai/kuota.
  static const Duration _statusPollingInterval = Duration(seconds: 30);

  /// Batas ukuran berkas yang diterima server (lihat `image-processing.ts`).
  static const int _maxDocumentBytes = 5 * 1024 * 1024;

  Timer? _pollingTimer;
  bool _pollingFinished = false;
  bool _isPollingInFlight = false;
  bool _notificationShown = false;
  bool _isTariffDetailsExpanded = false;
  bool _isRefreshing = false;
  String? _trackingBookingId;

  /// Penanda bahwa widget sudah dilepas.
  ///
  /// Dipakai pada penjaga setelah `await` bersama `mounted` supaya hasil
  /// jaringan yang datang terlambat tidak lagi menyentuh state.
  bool _disposed = false;

  /// Pengendali pesanan yang dipantau layar ini.
  BookingController? _bookingController;

  /// Pemilik sesi saat polling dimulai.
  ///
  /// Timer polling berjalan di latar dan sebelumnya tetap hidup setelah
  /// pengguna keluar akun. Permintaan status berikutnya memakai pemilik baru,
  /// sehingga layar akun lama bisa menampilkan pesanan akun lain.
  String? _pemilikSesiPolling;

  late final DocumentApiService _documentApiService = DocumentApiService(_sharedApiClient());
  Future<Map<String, dynamic>>? _statementTemplateFuture;
  BookingDocumentModel? _bookingDocument;
  bool _isUploadingDocument = false;
  /* Berkas yang dipilih tapi belum dikirim.
     Disimpan sebagai XFile (bukan base64) karena unggahan kini multipart, dan
     supaya pratinjau bisa langsung memakai berkas aslinya. Setelah berhasil
     dikirim, draft dikosongkan — status server yang menentukan tampilan. */
  XFile? _draftStatement;
  XFile? _draftKtp;
  XFile? _draftSim;
  Uint8List? _draftStatementBytes;
  Uint8List? _draftKtpBytes;
  Uint8List? _draftSimBytes;

  late final PaymentApiService _paymentApiService = PaymentApiService(_sharedApiClient());
  PaymentModel? _payment;
  bool _isLepasKunciDocsCollapsed = true;

  ApiClient? _sharedApiClient() {
    try {
      return Provider.of<ApiClient>(context, listen: false);
    } catch (_) {
      return null;
    }
  }

  bool get _isLayananDenganSupir =>
      (widget.booking ?? _bookingController?.activeBooking)?.withDriver == true;

  bool get isProofRejected => _payment?.isFailed == true;

  bool get isProofUploaded => _payment?.isPendingVerification == true;

  @override
  void initState() {
    super.initState();
    if (widget.initialDocument != null) {
      _bookingDocument = widget.initialDocument;
    }
    if (widget.initialPayment != null) {
      _payment = widget.initialPayment;
    }
    _trackingBookingId = widget.booking?.id ??
        context.read<BookingController>().activeBooking?.id;
    _bookingController = context.read<BookingController>();
    _pemilikSesiPolling = _bookingController?.sessionUserId;
    _bookingController?.addListener(_pantauPerubahanPemilikSesi);
    WidgetsBinding.instance.addObserver(this);
    _checkAndStartPolling();
    if (!_isLayananDenganSupir) {
      _loadBookingDocuments();
    }
    _loadPayment();
  }

  /// Menghentikan polling begitu pemilik sesi berganti atau keluar akun.
  ///
  /// Tanpa ini timer tetap hidup setelah logout dan pemeriksaan status
  /// berikutnya memakai pemilik yang baru.
  void _pantauPerubahanPemilikSesi() {
    if (_disposed) return;
    final pemilikSekarang = _bookingController?.sessionUserId;
    if (pemilikSekarang == _pemilikSesiPolling) return;
    _pemilikSesiPolling = pemilikSekarang;
    _pollingTimer?.cancel();
    _pollingFinished = true;
  }

  /* Polling dihentikan saat aplikasi tidak di depan. Sebelumnya timer tetap
     berjalan di latar belakang: boros kuota dan hasilnya tidak terlihat. */
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (!_pollingFinished) _startStatusPolling();
      _loadPayment();
      if (!_isLayananDenganSupir) {
        _loadBookingDocuments();
      }
    } else {
      _pollingTimer?.cancel();
    }
  }

  Future<void> _loadPayment() async {
    final targetId = _trackingBookingId ??
        widget.booking?.id ??
        context.read<BookingController>().activeBooking?.id;
    if (targetId == null) return;

    try {
      final payment = await _paymentApiService.getPaymentByBooking(targetId);
      if (mounted && !_disposed) {
        setState(() {
          _payment = payment;
        });
      }
    } catch (_) {
      // Abaikan jika offline atau pembayaran belum dibuat
    }
  }

  Future<void> _loadBookingDocuments() async {
    final targetId = _trackingBookingId ??
        widget.booking?.id ??
        context.read<BookingController>().activeBooking?.id;
    if (targetId == null) return;

    try {
      final doc = await _documentApiService.fetchBookingDocuments(targetId);
      if (mounted && !_disposed) {
        setState(() {
          _bookingDocument = doc;
          if (doc != null) {
          }
        });
      }
    } catch (_) {
      // Abaikan jika jaringan offline atau dokumen belum dibuat
    }
  }

  void _checkAndStartPolling() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _startStatusPolling();
    });
  }

  void _startStatusPolling() {
    _pollingTimer?.cancel();
    _pollingFinished = false;
    _pemilikSesiPolling = _bookingController?.sessionUserId ?? _pemilikSesiPolling;

    // Lakukan polling perdana secara asinkron
    _pollBookingStatus();

    _pollingTimer = Timer.periodic(_statusPollingInterval, (timer) {
      if (!mounted || _disposed) {
        timer.cancel();
        return;
      }
      _pollBookingStatus();
    });
  }

  Future<void> _pollBookingStatus() async {
    if (_isPollingInFlight) return;
    _isPollingInFlight = true;
    try {
      final controller = context.read<BookingController>();
      final targetId =
          _trackingBookingId ?? widget.booking?.id ?? controller.activeBooking?.id;
      if (targetId == null) return;

      BookingModel? currentBooking;
      try {
        currentBooking = controller.bookingHistory.firstWhere((b) => b.id == targetId);
      } catch (_) {
        currentBooking = widget.booking ?? controller.activeBooking;
      }

      if (currentBooking == null) return;

      // Polling tetap aktif selama pesanan belum mencapai status akhir (selesai atau dibatalkan)
      final isFinished = currentBooking.status == BookingStatus.selesai ||
          currentBooking.status == BookingStatus.dibatalkan;

      if (isFinished) {
        _pollingTimer?.cancel();
        _pollingFinished = true;
        return;
      }

      final bookingId = currentBooking.id;
      final hasUpdated = await controller.refreshActiveBookingStatus(bookingId);
      if (!mounted || _disposed) return;

      if (hasUpdated) {
        BookingModel? updatedBooking;
        try {
          updatedBooking = controller.bookingHistory.firstWhere((b) => b.id == bookingId);
        } catch (_) {
          updatedBooking = controller.activeBooking;
        }

        if (updatedBooking != null) {
          if (updatedBooking.status == BookingStatus.menungguPembayaran &&
              !_notificationShown) {
            _onStatusUpdatedToConfirmed(updatedBooking);
          } else if (updatedBooking.status == BookingStatus.mobilSiapDigunakan ||
              updatedBooking.status == BookingStatus.pembayaranSelesai ||
              updatedBooking.status == BookingStatus.verifikasiKantor) {
            _onStatusUpdatedToInProgress(updatedBooking);
            // Polling sengaja tetap berlanjut agar penyelesaian sewa oleh admin terdeteksi otomatis
          } else if (updatedBooking.status == BookingStatus.selesai) {
            _pollingTimer?.cancel();
            _pollingFinished = true;
            _onStatusUpdatedToCompleted(updatedBooking);
          } else if (updatedBooking.status == BookingStatus.dibatalkan) {
            _pollingTimer?.cancel();
            _pollingFinished = true;
            _onStatusUpdatedToRejected(updatedBooking);
          }
        }
      }

      if (hasUpdated || currentBooking.status == BookingStatus.menungguPembayaran) {
        await _loadPayment();
      }
    } finally {
      _isPollingInFlight = false;
    }
  }

  void _onStatusUpdatedToInProgress(BookingModel booking) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: const Color(0xFF16A34A),
        duration: const Duration(seconds: 4),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        content: Row(
          children: [
            const Icon(Icons.check_circle, color: Colors.white, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Armada ${booking.vehicle.name} telah diserahkan oleh staf admin! Masa sewa aktif berjalan.',
                style: const TextStyle(
                  fontFamily: 'Inter',
                  fontSize: AppTypography.sizeBody,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _onStatusUpdatedToCompleted(BookingModel booking) {
    if (!mounted) return;
    if (!_layakMemberiNotifikasi(booking)) return;

    NotificationService().showRentalCompletedNotification(
      bookingId: booking.id,
      vehicleName: booking.vehicle.name,
    );
  }

  /// Pesanan ditolak atau dibatalkan kantor: beri tahu lewat notifikasi sistem
  /// supaya pelanggan tidak perlu menebak dari layar yang sudah tidak aktif.
  void _onStatusUpdatedToRejected(BookingModel booking) {
    if (!mounted) return;
    if (!_layakMemberiNotifikasi(booking)) return;

    NotificationService().showBookingRejectedNotification(
      bookingId: booking.id,
      vehicleName: booking.vehicle.name,
      reason: booking.cancellationReason,
    );
  }

  void _onStatusUpdatedToConfirmed(BookingModel booking) {
    if (!mounted || _notificationShown) return;
    if (!_layakMemberiNotifikasi(booking)) return;
    _notificationShown = true;

    NotificationService().showTariffReadyNotification(
      bookingId: booking.id,
      vehicleName: booking.vehicle.name,
      totalCost: booking.totalCost,
    );
  }

  /// Apakah notifikasi status pesanan [booking] masih layak ditampilkan.
  ///
  /// Polling status berjalan di latar dan bisa selesai setelah pengguna keluar
  /// akun atau berganti akun. Tanpa pemeriksaan ini, notifikasi yang menyebut
  /// nomor pesanan dan nama armada pelanggan lama bisa muncul di perangkat
  /// pelanggan berikutnya.
  ///
  /// Ada dua syarat yang diperiksa:
  /// 1. Pemilik cache pesanan di basis data sama dengan akun yang sedang
  ///    ditampilkan. Setelah keluar akun, pemilik cache bernilai null sehingga
  ///    syarat ini otomatis gagal.
  /// 2. Pesanan masih ada di riwayat yang ditampilkan. Riwayat itu berasal dari
  ///    langganan Drift yang sudah disaring `userId` pemilik aktif, jadi baris
  ///    yang tidak lagi muncul di sana bukan milik sesi ini.
  bool _layakMemberiNotifikasi(BookingModel booking) {
    final bookingController = context.read<BookingController>();

    final pemilikSesi = bookingController.sessionUserId;
    final pemilikCache = bookingController.repository?.activeUserId;

    if (!bookingController.bookingHistory.any((b) => b.id == booking.id)) {
      return false;
    }

    return NotificationService.milikSesiAktif(
      pemilikPesanan: pemilikCache,
      penggunaAktif: pemilikSesi,
    );
  }

  Future<void> _manualRefreshStatus(BookingModel booking) async {
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    final controller = context.read<BookingController>();
    final hasUpdated = await controller.refreshActiveBookingStatus(booking.id);
    await Future.wait([
      _loadBookingDocuments(),
      _loadPayment(),
    ]);
    if (!mounted || _disposed) return;
    setState(() => _isRefreshing = false);

    final targetId = booking.id;
    BookingModel? updatedBooking;
    try {
      updatedBooking = controller.bookingHistory.firstWhere((b) => b.id == targetId);
    } catch (_) {
      updatedBooking = controller.activeBooking;
    }

    if (hasUpdated && updatedBooking != null) {
      if (updatedBooking.status == BookingStatus.menungguPembayaran) {
        _onStatusUpdatedToConfirmed(updatedBooking);
      } else if (updatedBooking.status == BookingStatus.selesai) {
        _onStatusUpdatedToCompleted(updatedBooking);
      } else if (updatedBooking.status == BookingStatus.mobilSiapDigunakan ||
          updatedBooking.status == BookingStatus.pembayaranSelesai ||
          updatedBooking.status == BookingStatus.verifikasiKantor) {
        _onStatusUpdatedToInProgress(updatedBooking);
      } else if (updatedBooking.status == BookingStatus.dibatalkan) {
        _onStatusUpdatedToRejected(updatedBooking);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: AppColors.primaryNavy,
            content: Text(
              'Status pesanan diperbarui: ${updatedBooking.statusLabel}',
              style: const TextStyle(fontFamily: 'Inter', color: Colors.white),
            ),
          ),
        );
      }
    } else {
      final statusSekarang = updatedBooking?.status ?? booking.status;
      final payStatusSekarang =
          (updatedBooking?.paymentStatus ?? booking.paymentStatus)?.toUpperCase();
      final String? pesanBelumBerubah = switch (statusSekarang) {
        BookingStatus.menungguTarifFinal =>
          'Belum ada perubahan tarif dari admin operasional.',
        BookingStatus.menungguPembayaran
            when payStatusSekarang == 'PENDING_VERIFICATION' =>
          'Bukti pembayaran masih dalam proses verifikasi admin.',
        BookingStatus.verifikasiKantor =>
          'Bukti pembayaran masih dalam proses verifikasi admin.',
        _ => null,
      };
      if (pesanBelumBerubah != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: AppColors.surfaceLight,
            content: Text(
              pesanBelumBerubah,
              style: const TextStyle(fontFamily: 'Inter', color: AppColors.textPrimary),
            ),
          ),
        );
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _bookingController?.removeListener(_pantauPerubahanPemilikSesi);
    WidgetsBinding.instance.removeObserver(this);
    _pollingTimer?.cancel();

    /* Berkas dan salinan biner dokumen dibuang bersama layar.
       Isinya bisa berupa KTP, SIM, dan surat pernyataan lepas kunci — data
       pribadi yang tidak boleh tetap tinggal di memori proses setelah layar
       ditutup, karena alamat memori itu bisa dibaca ulang oleh widget lain atau
       oleh akun berikutnya di perangkat yang sama. */
    _draftStatement = null;
    _draftKtp = null;
    _draftSim = null;
    _draftStatementBytes = null;
    _draftKtpBytes = null;
    _draftSimBytes = null;

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bookingController = context.watch<BookingController>();
    final targetId = _trackingBookingId ?? widget.booking?.id;
    /* Data dari controller selalu didahulukan: `widget.booking` adalah potret
       saat layar dibuka, dan bisa tertinggal beberapa tahap di belakang status
       yang sudah diperbarui admin. Dulu potret itu dipakai lebih dulu, sehingga
       stepper sempat menampilkan "Permintaan Masuk" padahal pesanan sudah
       dikonfirmasi. */
    final activeBooking = targetId != null
        ? (bookingController.bookingHistory.firstWhere(
            (b) => b.id == targetId,
            orElse: () {
              final aktif = bookingController.activeBooking;
              if (aktif != null && aktif.id == targetId) return aktif;
              return widget.booking ??
                  aktif ??
                  (bookingController.bookingHistory.isNotEmpty
                      ? bookingController.bookingHistory.first
                      : widget.booking!);
            },
          ))
        : bookingController.activeBooking;

    if (activeBooking == null) {
      return Scaffold(
        backgroundColor: AppColors.scaffoldBackground,
        appBar: const CustomAppBar(title: 'Status Pesanan', showBackButton: true),
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.receipt_long_outlined, size: 64, color: AppColors.textSecondary),
              const SizedBox(height: 16),
              const Text(
                'Belum Ada Pesanan Aktif',
                style: TextStyle(
                  fontSize: AppTypography.sizeHeading,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Silakan lakukan pemesanan armada kendaraan terlebih dahulu.',
                style: TextStyle(
                  fontSize: AppTypography.sizeBody,
                  color: AppColors.textSecondary,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(height: 20),
              ElevatedButton(
                onPressed: () {
                  Navigator.of(context).pushAndRemoveUntil(
                    MaterialPageRoute(builder: (_) => const MainNavigationScreen()),
                    (route) => false,
                  );
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primaryNavy,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                child: const Text('Buka Katalog Armada'),
              ),
            ],
          ),
        ),
      );
    }

    final isCancelled = activeBooking.status == BookingStatus.dibatalkan;
    final isCompleted = activeBooking.status == BookingStatus.selesai;
    final isPaid = activeBooking.status == BookingStatus.pembayaranSelesai ||
        activeBooking.status == BookingStatus.verifikasiKantor ||
        activeBooking.status == BookingStatus.mobilSiapDigunakan ||
        activeBooking.status == BookingStatus.selesai;
    final isWaitingPayment = activeBooking.status == BookingStatus.menungguPembayaran ||
        (activeBooking.isFinalTariffConfirmed &&
            activeBooking.status != BookingStatus.pembayaranSelesai &&
            activeBooking.status != BookingStatus.verifikasiKantor &&
            activeBooking.status != BookingStatus.mobilSiapDigunakan &&
            activeBooking.status != BookingStatus.selesai &&
            activeBooking.status != BookingStatus.dibatalkan);

    return Scaffold(
      backgroundColor: AppColors.scaffoldBackground,
      appBar: CustomAppBar(
        title: 'Status Pesanan',
        showBackButton: true,
        onBackPressed: () {
          if (widget.fromOrderSubmission) {
            Navigator.of(context).pushAndRemoveUntil(
              MaterialPageRoute(
                builder: (_) => const MainNavigationScreen(initialTabIndex: 0),
              ),
              (route) => false,
            );
          } else if (Navigator.canPop(context)) {
            Navigator.pop(context);
          } else {
            Navigator.of(context).pushAndRemoveUntil(
              MaterialPageRoute(
                builder: (_) => const MainNavigationScreen(initialTabIndex: 0),
              ),
              (route) => false,
            );
          }
        },
      ),
      bottomNavigationBar: isWaitingPayment
          ? _buildStickyPaymentBar(context, activeBooking)
          : null,
      body: RefreshIndicator(
        color: AppColors.primaryTeal,
        onRefresh: () async {
          await _manualRefreshStatus(activeBooking);
        },
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            AppSpacing.screenH,
            16,
            AppSpacing.screenH,
            isWaitingPayment ? 110 : 24,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (isCancelled) ...[
                _buildCancelledBannerCard(activeBooking),
                const SizedBox(height: 16),
                _buildVehicleSummaryCard(activeBooking),
                const SizedBox(height: 16),
                _buildCancelledAssistanceCard(context, activeBooking),
                const SizedBox(height: 16),
              ] else if (isCompleted) ...[
                _buildCompletedBannerCard(activeBooking),
                const SizedBox(height: 16),
                _buildVehicleSummaryCard(activeBooking),
                const SizedBox(height: 16),
                _buildFigmaStepper(activeBooking),
                const SizedBox(height: 16),
              ] else if (isPaid) ...[
                // Tahap 4: Sewa Berjalan (E-Ticket sebagai Hero Card Mandiri)
                _buildETicketCard(context, activeBooking),
                const SizedBox(height: 16),
                _buildFigmaStepper(activeBooking),
                const SizedBox(height: 16),
                if (activeBooking.withDriver) ...[
                  _buildAssignedDriverCard(context, activeBooking),
                  const SizedBox(height: 16),
                ],
              ] else ...[
                // Tahap 1, 2, & 3: Sebelum Lunas (Permintaan Masuk, Konfirmasi Tarif, Menunggu Pembayaran)
                _buildUnifiedHeroStatusCard(context, activeBooking),
                const SizedBox(height: 16),
                if (!activeBooking.withDriver) ...[
                  _buildLepasKunciDocumentCard(activeBooking),
                  const SizedBox(height: 16),
                ],
                _buildFigmaStepper(activeBooking),
                const SizedBox(height: 16),
                if (activeBooking.withDriver) ...[
                  // Card sopir hanya ditampilkan setelah pengajuan diterima/diverifikasi (Tahap 2 ke atas)
                  if (activeBooking.status != BookingStatus.permintaanDiterima) ...[
                    _buildAssignedDriverCard(context, activeBooking),
                    const SizedBox(height: 16),
                  ],
                ],
              ],

              _buildActionButtons(context, activeBooking),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }

  /// Unified Hero Status Card: Melebur Header Kode Booking & Notice Card menjadi satu Hero terpadu
  Widget _buildUnifiedHeroStatusCard(BuildContext context, BookingModel booking) {
    final isWaitingPayment = booking.status == BookingStatus.menungguPembayaran ||
        (booking.isFinalTariffConfirmed &&
            booking.status != BookingStatus.pembayaranSelesai &&
            booking.status != BookingStatus.verifikasiKantor &&
            booking.status != BookingStatus.mobilSiapDigunakan &&
            booking.status != BookingStatus.selesai &&
            booking.status != BookingStatus.dibatalkan);

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: AppColors.borderSubtle,
          width: 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 1. Header Metadata Reservasi & Sinkronisasi
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        'KODE RESERVASI',
                        style: TextStyle(
                          fontSize: AppTypography.sizeMicro,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.6,
                          color: AppColors.textSecondary,
                          fontFamily: 'Inter',
                        ),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              booking.id,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: AppTypography.sizeHeading,
                                fontWeight: FontWeight.w800,
                                color: AppColors.textPrimary,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          InkWell(
                            onTap: () {
                              Clipboard.setData(ClipboardData(text: booking.id));
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Kode reservasi berhasil disalin'),
                                  duration: Duration(seconds: 2),
                                ),
                              );
                            },
                            borderRadius: BorderRadius.circular(6),
                            child: Container(
                              padding: const EdgeInsets.all(4),
                              decoration: BoxDecoration(
                                color: AppColors.primaryTeal.withValues(alpha: 0.08),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Icon(
                                Icons.copy_rounded,
                                size: 14,
                                color: AppColors.primaryTeal,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                InkWell(
                  onTap: _isRefreshing ? null : () => _manualRefreshStatus(booking),
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: _isRefreshing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.primaryTeal),
                          )
                        : const Icon(Icons.sync_rounded, size: 18, color: AppColors.textSecondary),
                  ),
                ),
              ],
            ),
          ),

          const Divider(height: 1, thickness: 1, color: AppColors.borderSubtle),

          // 2. Hero Body: Aksi & Status Aktif Saat Ini
          Padding(
            padding: const EdgeInsets.all(16),
            child: isWaitingPayment
                ? _buildHeroWaitingPaymentContent(context, booking)
                : _buildHeroPendingTariffContent(booking),
          ),
        ],
      ),
    );
  }

  Widget _buildHeroWaitingPaymentContent(BuildContext context, BookingModel booking) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: isProofRejected
                        ? const Color(0xFFFEE2E2)
                        : (isProofUploaded ? AppColors.tealLight : const Color(0xFFFEF3C7)),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    isProofRejected
                        ? Icons.error_outline_rounded
                        : (isProofUploaded ? Icons.hourglass_bottom_rounded : Icons.schedule_rounded),
                    size: 20,
                    color: isProofRejected
                        ? const Color(0xFFDC2626)
                        : (isProofUploaded ? AppColors.primaryTeal : const Color(0xFFD97706)),
                  ),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isProofRejected
                            ? 'Bukti Pembayaran Ditolak'
                            : (isProofUploaded
                                ? 'Menunggu Verifikasi Pembayaran'
                                : 'Selesaikan Pembayaran'),
                        style: TextStyle(
                          fontSize: AppTypography.sizeBodyLarge,
                          fontWeight: FontWeight.w700,
                          color: isProofRejected
                              ? const Color(0xFF991B1B)
                              : (isProofUploaded ? AppColors.primaryNavy : const Color(0xFF92400E)),
                          fontFamily: 'Inter',
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        isProofRejected
                            ? (_payment?.rejectionReason != null
                                ? 'Alasan: ${_payment!.rejectionReason}'
                                : 'Bukti sebelumnya ditolak admin. Silakan unggah ulang bukti transfer yang valid.')
                            : (isProofUploaded
                                ? 'Bukti transfer telah diterima dan sedang diperiksa oleh admin operasional.'
                                : 'Rincian tarif final telah diterbitkan oleh admin'),
                        style: TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          color: isProofRejected ? const Color(0xFFB91C1C) : AppColors.textSecondary,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (isProofUploaded)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.tealLight,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: AppColors.primaryTeal.withValues(alpha: 0.3),
                  ),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.verified_outlined,
                      size: 13,
                      color: AppColors.primaryTeal,
                    ),
                    SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        'Sedang Diverifikasi',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          fontWeight: FontWeight.w700,
                          color: AppColors.primaryTeal,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              /* Batas waktu diambil dari tagihan yang diterbitkan server, dan
                 chip ini memegang ticker sendiri supaya detiknya benar-benar
                 berjalan tanpa menunggu polling 30 detik. */
              PaymentCountdownChip(expiresAt: _payment?.expiresAt),
          ],
        ),
        const SizedBox(height: 12),
        // Ringkasan Unit Kompak (Sesuai Mockup)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: const Color(0xFFF8FAFC),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.borderSubtle),
          ),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 32,
                decoration: BoxDecoration(
                  color: AppColors.surfaceLight,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: GambarKendaraan(
                    sumber: booking.vehicle.imageUrl,
                    fit: BoxFit.cover,
                    lebarLogis: 44,
                    tinggiLogis: 32,
                    cadangan: const Icon(
                      Icons.directions_car_filled_outlined,
                      size: 20,
                      color: AppColors.textSecondary,
                    )),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${booking.vehicle.name} • ${booking.vehicle.plateNumber}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${formatRentangSewa(booking.startDate, booking.endDate)} (${booking.durationDays} Hari) • ${booking.pickupLocation}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppTypography.sizeTiny,
                        color: AppColors.textSecondary,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildStickyPaymentBar(BuildContext context, BookingModel booking) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: const Border(
          top: BorderSide(color: Color(0xFFE2E8F0), width: 1.0),
        ),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A).withValues(alpha: 0.06),
            blurRadius: 12,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              // Kolom Kiri: Total Pembayaran / Bukti Terkirim + Tautan Rincian
              Expanded(
                flex: 5,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (isProofRejected) ...[
                      const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.cancel_rounded,
                            size: 13,
                            color: Color(0xFFDC2626),
                          ),
                          SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              'Bukti Ditolak',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppTypography.sizeTiny,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFFDC2626),
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        'Rp ${_formatRupiah(booking.totalCost)}',
                        style: const TextStyle(
                          fontSize: AppTypography.sizeBodyLarge,
                          fontWeight: FontWeight.w800,
                          color: AppColors.primaryNavy,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ] else if (isProofUploaded) ...[
                      const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.check_circle_rounded,
                            size: 13,
                            color: AppColors.statusSuccessFg,
                          ),
                          SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              'Bukti Terkirim',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppTypography.sizeTiny,
                                fontWeight: FontWeight.w700,
                                color: AppColors.statusSuccessFg,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        'Rp ${_formatRupiah(booking.totalCost)}',
                        style: const TextStyle(
                          fontSize: AppTypography.sizeBodyLarge,
                          fontWeight: FontWeight.w800,
                          color: AppColors.primaryNavy,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ] else ...[
                      const Text(
                        'Total Pembayaran',
                        style: TextStyle(
                          fontSize: AppTypography.sizeTiny,
                          fontWeight: FontWeight.w500,
                          color: AppColors.textSecondary,
                          fontFamily: 'Inter',
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        'Rp ${_formatRupiah(booking.totalCost)}',
                        style: const TextStyle(
                          fontSize: AppTypography.sizeHeading,
                          fontWeight: FontWeight.w800,
                          color: AppColors.primaryNavy,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                    const SizedBox(height: 2),
                    InkWell(
                      onTap: () => _showTariffDetailModal(context, booking),
                      borderRadius: BorderRadius.circular(4),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              'Lihat Rincian Tarif',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppTypography.sizeCaption,
                                fontWeight: FontWeight.w600,
                                color: AppColors.primaryTeal,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                          SizedBox(width: 2),
                          Icon(
                            Icons.keyboard_arrow_up,
                            size: 14,
                            color: AppColors.primaryTeal,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              // Kolom Kanan: Tombol Bayar Sekarang / Ganti Bukti
              Expanded(
                flex: 6,
                child: SizedBox(
                  height: (48 * MediaQuery.textScalerOf(context).scale(1)).clamp(48, 96),
                  child: isProofUploaded
                      ? OutlinedButton.icon(
                          onPressed: () => _showOnlinePaymentSheet(context, booking),
                          icon: const Icon(Icons.refresh_rounded, size: 16, color: AppColors.primaryTeal),
                          label: const FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              'Ganti Bukti',
                              style: TextStyle(
                                fontSize: AppTypography.sizeBody,
                                fontWeight: FontWeight.w700,
                                color: AppColors.primaryTeal,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                          style: OutlinedButton.styleFrom(
                            side: const BorderSide(color: AppColors.primaryTeal, width: 1.5),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          ),
                        )
                      : ElevatedButton.icon(
                          onPressed: () => _showOnlinePaymentSheet(context, booking),
                          icon: Icon(
                            isProofRejected ? Icons.upload_file_rounded : Icons.payment_rounded,
                            size: 18,
                            color: Colors.white,
                          ),
                          label: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              isProofRejected ? 'Unggah Ulang' : 'Bayar Sekarang',
                              style: const TextStyle(
                                fontSize: AppTypography.sizeBodyLarge,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: isProofRejected
                                ? const Color(0xFFDC2626)
                                : AppColors.primaryNavy,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            elevation: 0,
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showTariffDetailModal(BuildContext context, BookingModel booking) {
    StandardBottomSheet.show<void>(
      context: context,
      child: Builder(
        builder: (ctx) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(
                  child: Text(
                    'Rincian Tarif Final',
                    style: TextStyle(
                      fontSize: AppTypography.sizeHeading,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(ctx),
                  tooltip: 'Tutup',
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  icon: const Icon(
                    Icons.close,
                    size: 20,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Divider(height: 1, color: AppColors.borderSubtle),
            const SizedBox(height: 14),
            _buildTariffRow(
              'Sewa Unit (${booking.durationDays} Hari)',
              'Rp ${_formatRupiah(booking.vehicleSubtotal)}',
            ),
            if (booking.withDriver) ...[
              const SizedBox(height: 8),
              _buildTariffRow(
                'Layanan Sopir (${booking.durationDays} Hari)',
                'Rp ${_formatRupiah(booking.driverSubtotal)}',
              ),
            ],
            if (booking.serviceFee > 0) ...[
              const SizedBox(height: 8),
              _buildTariffRow(
                'Biaya Layanan Sistem Operasional',
                'Rp ${_formatRupiah(booking.serviceFee)}',
              ),
            ],
            _buildTariffGapRow(booking),
            if (booking.adminAdjustments.isNotEmpty) ...[
              const Divider(height: 20, color: AppColors.borderSubtle),
              const Text(
                'Penyesuaian Biaya Operasional:',
                style: TextStyle(
                  fontSize: AppTypography.sizeCaption,
                  fontWeight: FontWeight.w700,
                  color: AppColors.primaryNavy,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(height: 8),
              ...booking.adminAdjustments.map((adj) {
                final isNegative = adj.isDeduction;
                final prefix = isNegative ? '-Rp ' : '+Rp ';
                final absAmount = adj.amount.abs();
                final color = isNegative
                    ? AppColors.statusSuccessFg
                    : AppColors.primaryNavy;

                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              adj.title,
                              style: TextStyle(
                                fontSize: AppTypography.sizeBody,
                                fontWeight: FontWeight.w500,
                                color: color,
                                fontFamily: 'Inter',
                              ),
                            ),
                            if (adj.note != null)
                              Text(
                                adj.note!,
                                style: const TextStyle(
                                  fontSize: AppTypography.sizeTiny,
                                  color: AppColors.textSecondary,
                                  fontFamily: 'Inter',
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '$prefix${_formatRupiah(absAmount)}',
                        style: TextStyle(
                          fontSize: AppTypography.sizeBody,
                          fontWeight: FontWeight.w700,
                          color: color,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                );
              }),
            ],
            const Divider(height: 20, color: AppColors.borderSubtle),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(
                  child: Text(
                    'Total Pembayaran',
                    style: TextStyle(
                      fontSize: AppTypography.sizeBodyLarge,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  'Rp ${_formatRupiah(booking.totalCost)}',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeHeading,
                    fontWeight: FontWeight.w800,
                    color: AppColors.primaryNavy,
                    fontFamily: 'Inter',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeroPendingTariffContent(BookingModel booking) {
    final isDriver = booking.withDriver;
    final isDocRejected = _bookingDocument?.status == DocumentStatus.rejected;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: isDocRejected ? const Color(0xFFFEE2E2) : const Color(0xFFFEF3C7),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                isDocRejected ? Icons.warning_amber_rounded : Icons.hourglass_top_rounded,
                size: 20,
                color: isDocRejected ? const Color(0xFFDC2626) : const Color(0xFFD97706),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isDocRejected
                        ? 'Perlu Revisi Dokumen Lepas Kunci'
                        : 'Pengajuan Sedang Ditinjau Admin',
                    style: TextStyle(
                      fontSize: AppTypography.sizeBodyLarge,
                      fontWeight: FontWeight.w700,
                      color: isDocRejected ? const Color(0xFF991B1B) : const Color(0xFF92400E),
                      fontFamily: 'Inter',
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    isDocRejected
                        ? 'Unggah berkas perbaikan yang ditandai agar pesanan dapat diproses.'
                        : (isDriver
                            ? 'Pemeriksaan kesiapan armada dan alokasi sopir'
                            : 'Pemeriksaan ketersediaan unit armada'),
                    style: TextStyle(
                      fontSize: AppTypography.sizeCaption,
                      color: isDocRejected ? const Color(0xFFB91C1C) : AppColors.textSecondary,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        // Ringkasan Unit Kompak (Sesuai Mockup)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: const Color(0xFFF8FAFC),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.borderSubtle),
          ),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 32,
                decoration: BoxDecoration(
                  color: AppColors.surfaceLight,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: GambarKendaraan(
                    sumber: booking.vehicle.imageUrl,
                    fit: BoxFit.cover,
                    lebarLogis: 44,
                    tinggiLogis: 32,
                    cadangan: const Icon(
                      Icons.directions_car_filled_outlined,
                      size: 20,
                      color: AppColors.textSecondary,
                    )),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${booking.vehicle.name} • ${booking.vehicle.plateNumber}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${formatRentangSewa(booking.startDate, booking.endDate)} (${booking.durationDays} Hari) • ${booking.pickupLocation}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppTypography.sizeTiny,
                        color: AppColors.textSecondary,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          decoration: BoxDecoration(
            color: const Color(0xFFF8FAFC),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.borderSubtle),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            'Estimasi Total Biaya',
                            style: TextStyle(
                              fontSize: AppTypography.sizeBody,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textSecondary,
                              fontFamily: 'Inter',
                            ),
                          ),
                          const SizedBox(height: 2),
                          InkWell(
                            onTap: () {
                              setState(() {
                                _isTariffDetailsExpanded = !_isTariffDetailsExpanded;
                              });
                            },
                            borderRadius: BorderRadius.circular(4),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _isTariffDetailsExpanded
                                      ? 'Sembunyikan Rincian'
                                      : 'Lihat Rincian Tarif',
                                  style: const TextStyle(
                                    fontSize: AppTypography.sizeCaption,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.primaryTeal,
                                    fontFamily: 'Inter',
                                  ),
                                ),
                                const SizedBox(width: 2),
                                Icon(
                                  _isTariffDetailsExpanded
                                      ? Icons.keyboard_arrow_up
                                      : Icons.keyboard_arrow_down,
                                  size: 16,
                                  color: AppColors.primaryTeal,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Rp ${_formatRupiah(booking.totalCost)}',
                      style: const TextStyle(
                        fontSize: AppTypography.sizeHeading,
                        fontWeight: FontWeight.w800,
                        color: AppColors.primaryNavy,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
              ),
              if (_isTariffDetailsExpanded) ...[
                const Divider(height: 1, color: AppColors.borderSubtle),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                  child: Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Text(
                              'Sewa Unit ${booking.vehicle.name} (${booking.durationDays} Hari)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: AppTypography.sizeCaption,
                                color: AppColors.textSecondary,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            'Rp ${_formatRupiah(booking.vehicle.pricePerDay * booking.durationDays)}',
                            style: const TextStyle(
                              fontSize: AppTypography.sizeCaption,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textPrimary,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFFF8FAFC),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.borderSubtle),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.info_outline, size: 16, color: AppColors.primaryTeal),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isDriver
                      ? 'Admin sedang memeriksa ketersediaan armada, penugasan sopir, dan rincian tarif.'
                      : 'Admin sedang memeriksa ketersediaan armada dan menyusun rincian tarif final.',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    fontWeight: FontWeight.w400,
                    color: AppColors.textSecondary,
                    fontFamily: 'Inter',
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildVehicleSummaryCard(BookingModel booking) {
    final isCancelled = booking.status == BookingStatus.dibatalkan;
    final isWaitingPayment = booking.status == BookingStatus.menungguPembayaran ||
        (booking.isFinalTariffConfirmed &&
            booking.status != BookingStatus.pembayaranSelesai &&
            booking.status != BookingStatus.verifikasiKantor &&
            booking.status != BookingStatus.mobilSiapDigunakan &&
            booking.status != BookingStatus.selesai &&
            booking.status != BookingStatus.dibatalkan);

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: AppColors.borderSubtle,
          width: 1.0,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header info kendaraan
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Container(
                  width: 64,
                  height: (50 * MediaQuery.textScalerOf(context).scale(1)).clamp(50, 100),
                  decoration: BoxDecoration(
                    color: AppColors.surfaceLight,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: GambarKendaraan(
                      sumber: booking.vehicle.imageUrl,
                      fit: BoxFit.contain,
                      lebarLogis: 64,
                      tinggiLogis: 50,
                      cadangan: const Icon(
                        Icons.directions_car,
                        color: AppColors.textSecondary,
                      )),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: double.infinity,
                        child: Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            Text(
                              booking.vehicle.name,
                              style: const TextStyle(
                                fontSize: AppTypography.sizeTitle,
                                fontWeight: FontWeight.w700,
                                color: AppColors.textPrimary,
                                fontFamily: 'Inter',
                              ),
                            ),
                            if (isCancelled)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: AppColors.surfaceLight,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  'Reservasi Ditutup',
                                  style: TextStyle(
                                    fontSize: AppTypography.sizeTiny,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.textSecondary,
                                    fontFamily: 'Inter',
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${booking.vehicle.plateNumber} • ${booking.durationDays} Hari (${booking.modeLabel})',
                        style: const TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          color: AppColors.textSecondary,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          const Divider(height: 1, color: AppColors.borderSubtle),

          if (isWaitingPayment) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        const Icon(Icons.calendar_today_outlined, size: 14, color: AppColors.primaryTeal),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '${formatTanggalSingkat(booking.startDate)} (${booking.startTime})',
                            style: const TextStyle(
                              fontSize: AppTypography.sizeCaption,
                              color: AppColors.textSecondary,
                              fontWeight: FontWeight.w500,
                              fontFamily: 'Inter',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Row(
                      children: [
                        const Icon(Icons.location_on_outlined, size: 15, color: AppColors.primaryTeal),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            booking.pickupLocation,
                            style: const TextStyle(
                              fontSize: AppTypography.sizeCaption,
                              color: AppColors.textSecondary,
                              fontWeight: FontWeight.w500,
                              fontFamily: 'Inter',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ] else ...[
            // Baris Total Tarif dengan tombol interaktif buka/tutup rincian (Tahap 1, 2, atau Batal)
            Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: isCancelled
                    ? null
                    : () {
                        setState(() {
                          _isTariffDetailsExpanded = !_isTariffDetailsExpanded;
                        });
                      },
                borderRadius: BorderRadius.vertical(
                  bottom: Radius.circular(_isTariffDetailsExpanded ? 0 : 14),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  // Wrap: nominal harga turun ke baris berikutnya saat ukuran
                  // teks sistem diperbesar, bukan menimpa label di sebelahnya.
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            isCancelled
                                ? 'Total Nilai Sewa (Batal)'
                                : (booking.isFinalTariffConfirmed
                                    ? 'Total Pembayaran'
                                    : 'Estimasi Total Biaya'),
                            style: const TextStyle(
                              fontSize: AppTypography.sizeBody,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textSecondary,
                              fontFamily: 'Inter',
                            ),
                          ),
                          if (!isCancelled) ...[
                            const SizedBox(height: 2),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _isTariffDetailsExpanded
                                      ? 'Sembunyikan Rincian'
                                      : 'Lihat Rincian Tarif',
                                  style: const TextStyle(
                                    fontSize: AppTypography.sizeCaption,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.primaryTeal,
                                    fontFamily: 'Inter',
                                  ),
                                ),
                                const SizedBox(width: 2),
                                Icon(
                                  _isTariffDetailsExpanded
                                      ? Icons.keyboard_arrow_up
                                      : Icons.keyboard_arrow_down,
                                  size: 16,
                                  color: AppColors.primaryTeal,
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                      Text(
                        'Rp ${_formatRupiah(booking.totalCost)}',
                        style: TextStyle(
                          fontSize: AppTypography.sizeAmount,
                          fontWeight: FontWeight.w800,
                          color: isCancelled
                              ? AppColors.textMuted
                              : (booking.isFinalTariffConfirmed
                                  ? AppColors.primaryTeal
                                  : AppColors.primaryNavy),
                          fontFamily: 'Inter',
                          decoration: isCancelled ? TextDecoration.lineThrough : null,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // Konten rincian biaya yang terbuka saat di-expand
            if (_isTariffDetailsExpanded && !isCancelled) ...[
              const Divider(height: 1, color: AppColors.borderSubtle),
              Container(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                decoration: const BoxDecoration(
                  color: Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.vertical(bottom: Radius.circular(14)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    /* Saat tarif belum ditetapkan admin, yang ditampilkan hanya
                       satu angka perkiraan. Rincian per komponen baru punya arti
                       setelah admin mengonfirmasi tarif resmi. */
                    if (!booking.isFinalTariffConfirmed) ...[
                      const Text(
                        'Perkiraan dari katalog. Rincian resmi muncul setelah admin menetapkan tarif.',
                        style: TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          color: AppColors.textSecondary,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ] else ...[
                      _buildTariffRow('Sewa Unit (${booking.durationDays} Hari)', 'Rp ${_formatRupiah(booking.vehicleSubtotal)}'),
                      if (booking.withDriver) ...[
                        const SizedBox(height: 6),
                        _buildTariffRow(
                          'Layanan Sopir (${booking.durationDays} Hari)',
                          'Rp ${_formatRupiah(booking.driverSubtotal)}',
                        ),
                      ],
                      if (booking.serviceFee > 0) ...[
                        const SizedBox(height: 6),
                        _buildTariffRow('Biaya Layanan Sistem Operasional', 'Rp ${_formatRupiah(booking.serviceFee)}'),
                      ],
                      _buildTariffGapRow(booking),
                    ],

                    // Penyesuaian Biaya Operasional jika ada
                    if (booking.adminAdjustments.isNotEmpty) ...[
                      const Divider(height: 16, color: AppColors.borderSubtle),
                      const Text(
                        'Penyesuaian Biaya Operasional:',
                        style: TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          fontWeight: FontWeight.w700,
                          color: AppColors.primaryNavy,
                          fontFamily: 'Inter',
                        ),
                      ),
                      const SizedBox(height: 8),
                      ...booking.adminAdjustments.map((adj) {
                        final isNegative = adj.isDeduction;
                        final prefix = isNegative ? '-Rp ' : '+Rp ';
                        final absAmount = adj.amount.abs();
                        final color = isNegative ? const Color(0xFF059669) : AppColors.primaryNavy;

                        return Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      adj.title,
                                      style: TextStyle(
                                        fontSize: AppTypography.sizeBody,
                                        fontWeight: FontWeight.w500,
                                        color: color,
                                        fontFamily: 'Inter',
                                      ),
                                    ),
                                    if (adj.note != null)
                                      Text(
                                        adj.note!,
                                        style: const TextStyle(
                                          fontSize: AppTypography.sizeTiny,
                                          color: AppColors.textSecondary,
                                          fontFamily: 'Inter',
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              Text(
                                '$prefix${_formatRupiah(absAmount)}',
                                style: TextStyle(
                                  fontSize: AppTypography.sizeBody,
                                  fontWeight: FontWeight.w700,
                                  color: color,
                                  fontFamily: 'Inter',
                                ),
                              ),
                            ],
                          ),
                        );
                      }),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  /// Stepper 3 Tahap Utama (Pengajuan & Verifikasi -> Pembayaran -> Sewa & Selesai)
  Widget _buildFigmaStepper(BookingModel booking) {
    final status = booking.status;
    final isDriver = booking.withDriver;

    // Tahap 1: Pengajuan & Verifikasi (CREATED / PENDING_CONFIRMATION)
    final step1Done =
        booking.isFinalTariffConfirmed ||
        status == BookingStatus.menungguPembayaran ||
        status == BookingStatus.pembayaranSelesai ||
        status == BookingStatus.verifikasiKantor ||
        status == BookingStatus.mobilSiapDigunakan ||
        status == BookingStatus.selesai;
    final step1Active = !step1Done;

    // Tahap 2: Pembayaran (CONFIRMED / PENDING_PAYMENT)
    final step2Done =
        status == BookingStatus.pembayaranSelesai ||
        status == BookingStatus.verifikasiKantor ||
        status == BookingStatus.mobilSiapDigunakan ||
        status == BookingStatus.selesai;
    final step2Active =
        !step2Done &&
        (status == BookingStatus.menungguPembayaran ||
            booking.isFinalTariffConfirmed);

    // Tahap 3: Siap Serah Terima / Sewa Berjalan / Selesai
    final step3Done = status == BookingStatus.selesai;
    final step3Active =
        !step3Done &&
        (status == BookingStatus.pembayaranSelesai ||
            status == BookingStatus.verifikasiKantor ||
            status == BookingStatus.mobilSiapDigunakan);

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: AppColors.borderSubtle, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Tahapan Proses Pesanan',
            style: TextStyle(
              fontSize: AppTypography.sizeTitle,
              fontWeight: FontWeight.w700,
              color: AppColors.textPrimary,
              fontFamily: 'Inter',
            ),
          ),
          const SizedBox(height: 16),
          _buildStepRow(
            stepNumber: 1,
            title: 'Pengajuan & Verifikasi',
            subtitle: step1Done
                ? (isDriver
                      ? 'Tarif sewa dan alokasi sopir telah dikonfirmasi admin'
                      : 'Dokumen dan tarif sewa telah dikonfirmasi admin')
                : (status == BookingStatus.permintaanDiterima
                      ? 'Formulir pengajuan sewa berhasil dikirim ke tim kantor'
                      : (isDriver
                            ? 'Pemeriksaan rute perjalanan dan alokasi sopir'
                            : (_bookingDocument?.status ==
                                      DocumentStatus.verified
                                  ? 'Dokumen disetujui, menunggu rincian tarif final'
                                  : 'Pemeriksaan kesiapan unit dan verifikasi 3 dokumen'))),
            isDone: step1Done,
            isActive: step1Active,
            isLast: false,
          ),
          _buildStepRow(
            stepNumber: 2,
            title: step2Done ? 'Pembayaran Diterima' : 'Pembayaran',
            subtitle: step2Done
                ? 'Pembayaran telah terverifikasi dan tercatat lunas'
                : (step2Active
                      ? (isProofRejected
                            ? 'Bukti pembayaran ditolak admin, silakan unggah ulang'
                            : (isProofUploaded
                                  ? 'Bukti transfer telah diunggah dan sedang diverifikasi admin'
                                  : 'Batas pelunasan sesuai tagihan yang diterbitkan admin'))
                      : (isDriver
                            ? 'Menunggu penetapan rincian tarif final'
                            : 'Menunggu konfirmasi tarif dan verifikasi dokumen')),
            isDone: step2Done,
            isActive: step2Active,
            isLast: false,
            badgeText: step2Active
                ? (isProofRejected
                      ? 'BUKTI DITOLAK'
                      : (isProofUploaded ? 'VERIFIKASI ADMIN' : 'MENUNGGU BAYAR'))
                : null,
            badgeColor: step2Active
                ? (isProofRejected ? const Color(0xFFDC2626) : AppColors.primaryTeal)
                : null,
            badgeBgColor: step2Active
                ? (isProofRejected ? const Color(0xFFFEE2E2) : AppColors.tealLight)
                : null,
          ),
          _buildStepRow(
            stepNumber: 3,
            title: status == BookingStatus.selesai
                ? 'Selesai'
                : (status == BookingStatus.pembayaranSelesai
                      ? 'Siap Serah Terima'
                      : 'Sewa Berjalan'),
            subtitle: step3Done
                ? (isDriver
                      ? 'Layanan sopir telah selesai dan armada telah kembali ke kantor'
                      : 'Masa sewa telah selesai dan unit telah kembali ke kantor')
                : (status == BookingStatus.pembayaranSelesai
                      ? 'Pembayaran lunas. Silakan ambil unit di kantor atau tunggu penjemputan sopir sesuai jadwal'
                      : (step3Active
                            ? (isDriver
                                  ? 'Sopir siaga dan perjalanan sewa Anda sedang berjalan'
                                  : 'Unit armada telah diserahterimakan dan masa sewa aktif')
                            : (isDriver
                                  ? 'Sopir akan siaga menjemput setelah pembayaran terkonfirmasi'
                                  : 'Kunci dan unit diserahkan setelah pembayaran terkonfirmasi'))),
            isDone: step3Done,
            isActive: step3Active,
            isLast: true,
            badgeText: step3Done ? 'SELESAI' : null,
            badgeColor: step3Done ? AppColors.statusSuccessFg : null,
            badgeBgColor: step3Done ? AppColors.statusSuccessBg : null,
          ),
        ],
      ),
    );
  }

  /// Kartu Informasi Staf Pengemudi Tetap (Khusus Dengan Sopir, Tanpa Rating Ojol)
  Widget _buildAssignedDriverCard(BuildContext context, BookingModel booking) {
    final driver = booking.assignedDriver;
    final hasDriver = driver != null && driver.driverName.trim().isNotEmpty;
    final driverName = hasDriver ? driver.driverName : 'Staf Sopir Sedang Disiapkan';
    final role = hasDriver
        ? (driver.operationalRole.isNotEmpty
            ? driver.operationalRole
            : 'Pengemudi Area Merauke')
        : 'Akan dialokasikan oleh tim admin sebelum jadwal sewa';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.borderSubtle, width: 1.0),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Wrap: badge "Sopir Resmi" atau "Menunggu Alokasi"
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.badge_outlined, size: 18, color: AppColors.primaryTeal),
                  const SizedBox(width: 8),
                  const Text(
                    'Pengemudi Anda',
                    style: TextStyle(
                      fontSize: AppTypography.sizeBodyLarge,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: hasDriver ? AppColors.badgeGreenBg : AppColors.badgeAmberBg,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  hasDriver ? 'Sopir Resmi' : 'Menunggu Alokasi',
                  style: TextStyle(
                    fontSize: AppTypography.sizeTiny,
                    fontWeight: FontWeight.w700,
                    color: hasDriver ? AppColors.badgeGreenText : AppColors.badgeAmberText,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Container(
                width: 44,
                height: (44 * MediaQuery.textScalerOf(context).scale(1)).clamp(44, 88),
                decoration: BoxDecoration(
                  color: hasDriver ? AppColors.primaryNavy : AppColors.textMuted,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Center(
                  child: Icon(
                    hasDriver ? Icons.person : Icons.schedule,
                    color: Colors.white,
                    size: 24,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      driverName,
                      style: const TextStyle(
                        fontSize: AppTypography.sizeTitle,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      role,
                      style: const TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        color: AppColors.textSecondary,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.surfaceLight,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.borderSubtle),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  hasDriver ? Icons.chat_outlined : Icons.info_outline,
                  size: 16,
                  color: AppColors.primaryTeal,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    hasDriver
                        ? (driver.phoneNumber.isNotEmpty
                            ? 'Kontak supir (${driver.phoneNumber}) telah terdaftar resmi. Sopir akan menghubungi sebelum waktu penjemputan untuk koordinasi lokasi.'
                            : 'Staf sopir resmi telah ditugaskan. Tim CS dan sopir akan berkoordinasi sebelum waktu penjemputan untuk titik lokasi.')
                        : 'Tim MobilJuragan sedang menetapkan staf pengemudi resmi yang siaga untuk jadwal perjalanan Anda. Info lengkap pengemudi akan otomatis muncul di sini.',
                    style: const TextStyle(
                      fontSize: AppTypography.sizeCaption,
                      fontWeight: FontWeight.w400,
                      height: 1.4,
                      color: AppColors.textSecondary,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          // Wrap: tautan "Buka Chat CS" hanya ditampilkan setelah pembayaran lunas
          // karena tiket bantuan khusus pesanan baru dibuka sistem saat PAID.
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.access_time, size: 14, color: AppColors.textSecondary),
                  const SizedBox(width: 6),
                  Text(
                    'Standby 12 Jam/Hari (mulai ${booking.startTime})',
                    style: const TextStyle(
                      fontSize: AppTypography.sizeCaption,
                      fontWeight: FontWeight.w500,
                      color: AppColors.textSecondary,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
              if (booking.isPaidOnline)
                InkWell(
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => ChatSupportScreen(booking: booking),
                      ),
                    );
                  },
                  borderRadius: BorderRadius.circular(4),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text(
                      'Buka Chat CS',
                      style: TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        fontWeight: FontWeight.w700,
                        color: AppColors.primaryTeal,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /* Chip tenggat unggah dokumen.

     Keadaan "dijeda" sengaja tanpa angka: selama admin memeriksa, jamnya
     memang berhenti, dan angka yang terus turun akan membuat pelanggan
     mengira pesanannya akan batal padahal tidak. */
  Widget _buildDocumentDeadlineChip(DocumentDeadline deadline) {
    if (deadline.isPaused) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: const Color(0xFFF1F5F9),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: const Color(0xFFCBD5E1)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.pause_circle_outline, size: 14, color: Color(0xFF475569)),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                'Waktu dijeda: ${deadline.pausedReason ?? 'menunggu pemeriksaan admin'}',
                style: const TextStyle(
                  fontSize: AppTypography.sizeCaption,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF475569),
                  fontFamily: 'Inter',
                ),
              ),
            ),
          ],
        ),
      );
    }

    final remaining = deadline.remaining;
    if (remaining == null || remaining.isNegative) {
      return const SizedBox.shrink();
    }

    if (remaining.inMilliseconds <= 0) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: const Color(0xFFFEF2F2),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: const Color(0xFFFECACA)),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.timer_off_outlined,
              size: 14,
              color: Color(0xFFB91C1C),
            ),
            SizedBox(width: 6),
            Flexible(
              child: Text(
                'Batas waktu unggah dokumen telah lewat',
                style: TextStyle(
                  fontSize: AppTypography.sizeCaption,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFFB91C1C),
                  fontFamily: 'Inter',
                ),
              ),
            ),
          ],
        ),
      );
    }

    final jam = remaining.inHours;
    final menit = remaining.inMinutes.remainder(60);
    final mendesak = remaining.inHours < 1;
    final String labelWaktu;
    if (jam == 0 && menit == 0) {
      labelWaktu = 'Sisa waktu unggah dokumen: kurang dari 1 menit';
    } else if (jam == 0) {
      labelWaktu = 'Sisa waktu unggah dokumen: $menit menit';
    } else {
      labelWaktu = 'Sisa waktu unggah dokumen: $jam jam $menit menit';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: mendesak ? const Color(0xFFFEF3C7) : const Color(0xFFF0F9FF),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: mendesak ? const Color(0xFFFDE68A) : const Color(0xFFBAE6FD),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.timer_outlined,
            size: 14,
            color: mendesak ? const Color(0xFFB45309) : const Color(0xFF0369A1),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              labelWaktu,
              style: TextStyle(
                fontSize: AppTypography.sizeCaption,
                fontWeight: FontWeight.w600,
                color: mendesak ? const Color(0xFFB45309) : const Color(0xFF0369A1),
                fontFamily: 'Inter',
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _formatRejectionReason(String? reason) {
    if (reason == null || reason.trim().isEmpty) {
      return 'Dokumen yang diunggah belum memenuhi syarat. Mohon periksa kejelasan foto dan kelengkapan berkas.';
    }
    /* Penolakan lama menyimpan target di dalam teks ("[Foto SIM A]: buram").
       Target itu kini ditampilkan terpisah, jadi awalannya dibuang agar tidak
       terbaca dua kali. */
    final trimmed = reason.trim().replaceFirst(RegExp(r'^\[[^\]]*\]\s*:?\s*'), '');
    if (trimmed.isEmpty) {
      return 'Dokumen yang diunggah belum memenuhi syarat. Mohon periksa kejelasan foto dan kelengkapan berkas.';
    }
    if (trimmed.length == 1) return trimmed.toUpperCase();
    return trimmed[0].toUpperCase() + trimmed.substring(1);
  }

  /// Kartu Pengelolaan & Verifikasi Dokumen Persyaratan Lepas Kunci (Clean Anti-Slop UI)
  Widget _buildLepasKunciDocumentCard(BookingModel booking) {
    final doc = _bookingDocument;
    final status = doc?.status ?? DocumentStatus.pendingUpload;

    /* "Terunggah" hanya dihitung dari data server. Draft lokal tidak boleh
       dihitung, kalau tidak tombol kirim ikut hilang setelah berkas terkirim. */
    final hasStatement = doc?.statementLetterUrl != null && doc!.statementLetterUrl!.isNotEmpty;
    final hasKtp = doc?.ktpUrl != null && doc!.ktpUrl!.isNotEmpty;
    final hasSim = doc?.simUrl != null && doc!.simUrl!.isNotEmpty;

    final isVerified = status == DocumentStatus.verified;
    final hasAnyDraft = _draftStatement != null || _draftKtp != null || _draftSim != null;

    int uploadedCount = 0;
    if (hasKtp) uploadedCount++;
    if (hasSim) uploadedCount++;
    if (hasStatement) uploadedCount++;

    final isRejected = status == DocumentStatus.rejected;
    final isDraftKtpNew = _draftKtp != null;
    final isDraftSimNew = _draftSim != null;
    final isDraftStatementNew = _draftStatement != null;

    /* Admin sekarang mengirim dokumen mana yang ditolak sebagai data
       (`rejectionTargets`). Penebakan dari kata kunci hanya dipakai untuk
       penolakan lama yang belum punya data itu. */
    final rejectionReasonRaw = doc?.rejectionReason?.trim() ?? '';
    final reasonLower = rejectionReasonRaw.toLowerCase();
    final structuredTargets = doc?.rejectionTargets ?? const <String>[];
    final hasStructuredTargets = structuredTargets.isNotEmpty;

    final hasKeywordForAnyDocument = reasonLower.contains('ktp') ||
        reasonLower.contains('identitas') ||
        reasonLower.contains('sim') ||
        reasonLower.contains('pernyataan') ||
        reasonLower.contains('surat') ||
        reasonLower.contains('ttd') ||
        reasonLower.contains('tanda tangan') ||
        reasonLower.contains('meterai');

    /* Catatan umum tanpa kata kunci dokumen dianggap berlaku untuk semua berkas,
       sama seperti perilaku versi sebelumnya. */
    bool legacyTargeted(List<bool> keywords) {
      return isRejected && (keywords.any((matched) => matched) || !hasKeywordForAnyDocument);
    }

    final isKtpTargeted = hasStructuredTargets
        ? isRejected && structuredTargets.contains('KTP')
        : legacyTargeted([
            reasonLower.contains('ktp'),
            reasonLower.contains('identitas'),
          ]);
    final isSimTargeted = hasStructuredTargets
        ? isRejected && structuredTargets.contains('SIM')
        : legacyTargeted([reasonLower.contains('sim')]);
    final isStatementTargeted = hasStructuredTargets
        ? isRejected && structuredTargets.contains('STATEMENT')
        : legacyTargeted([
            reasonLower.contains('pernyataan'),
            reasonLower.contains('surat'),
            reasonLower.contains('ttd'),
            reasonLower.contains('tanda tangan'),
            reasonLower.contains('meterai'),
          ]);

    /* Banner di atas kartu sudah menyatakan "perlu revisi", jadi badge di sini
       hanya perlu menunjukkan berapa berkas yang harus diperbaiki. */
    final jumlahPerluPerbaikan = [
      isKtpTargeted,
      isSimTargeted,
      isStatementTargeted,
    ].where((targeted) => targeted).length;

    Color badgeBg;
    Color badgeText;
    Color badgeBorder;
    String badgeLabel;

    if (isVerified) {
      badgeBg = const Color(0xFFF0FDF4);
      badgeText = const Color(0xFF15803D);
      badgeBorder = const Color(0xFFBBF7D0);
      badgeLabel = '3/3 Terverifikasi';
    } else if (isRejected) {
      badgeBg = const Color(0xFFFEF2F2);
      badgeText = const Color(0xFFDC2626);
      badgeBorder = const Color(0xFFFECACA);
      badgeLabel = '$jumlahPerluPerbaikan/3 Perlu Perbaikan';
    } else if (uploadedCount == 3) {
      badgeBg = const Color(0xFFF0F9FF);
      badgeText = const Color(0xFF0369A1);
      badgeBorder = const Color(0xFFBAE6FD);
      badgeLabel = '3/3 Menunggu Cek';
    } else {
      badgeBg = const Color(0xFFFEF3C7);
      badgeText = const Color(0xFFB45309);
      badgeBorder = const Color(0xFFFDE68A);
      badgeLabel = '$uploadedCount/3 Lengkap';
    }

    final isWaitingPayment = booking.status == BookingStatus.menungguPembayaran ||
        (booking.isFinalTariffConfirmed &&
            booking.status != BookingStatus.pembayaranSelesai &&
            booking.status != BookingStatus.verifikasiKantor &&
            booking.status != BookingStatus.mobilSiapDigunakan &&
            booking.status != BookingStatus.selesai &&
            booking.status != BookingStatus.dibatalkan);

    final canCollapse = isWaitingPayment && uploadedCount == 3 && !isRejected;

    if (canCollapse && _isLepasKunciDocsCollapsed) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: AppColors.cardWhite,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.borderSubtle, width: 1),
        ),
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.verified_user_outlined, size: 18, color: AppColors.primaryTeal),
                SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'Dokumen Lepas Kunci',
                    style: TextStyle(
                      fontSize: AppTypography.sizeBodyLarge,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
              ],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: badgeBg,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: badgeBorder),
                  ),
                  child: Text(
                    badgeLabel,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: AppTypography.sizeTiny,
                      fontWeight: FontWeight.w700,
                      color: badgeText,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                InkWell(
                  onTap: () {
                    setState(() {
                      _isLepasKunciDocsCollapsed = false;
                    });
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Lihat',
                          style: TextStyle(
                            fontSize: AppTypography.sizeCaption,
                            fontWeight: FontWeight.w600,
                            color: AppColors.primaryTeal,
                            fontFamily: 'Inter',
                          ),
                        ),
                        SizedBox(width: 2),
                        Icon(Icons.keyboard_arrow_down, size: 16, color: AppColors.primaryTeal),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.borderSubtle, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Kartu Dokumen (Fleksibel & Anti-Overflow)
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: [
              const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.verified_user_outlined,
                    size: 18,
                    color: AppColors.primaryTeal,
                  ),
                  SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      'Dokumen Wajib Lepas Kunci',
                      style: TextStyle(
                        fontSize: AppTypography.sizeBodyLarge,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ],
              ),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 6,
                runSpacing: 4,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: badgeBorder),
                    ),
                    child: Text(
                      badgeLabel,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: AppTypography.sizeTiny,
                        fontWeight: FontWeight.w700,
                        color: badgeText,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                  if (canCollapse) ...[
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: () {
                        setState(() {
                          _isLepasKunciDocsCollapsed = true;
                        });
                      },
                      borderRadius: BorderRadius.circular(6),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'Sembunyikan',
                              style: TextStyle(
                                fontSize: AppTypography.sizeCaption,
                                fontWeight: FontWeight.w600,
                                color: AppColors.primaryTeal,
                                fontFamily: 'Inter',
                              ),
                            ),
                            SizedBox(width: 2),
                            Icon(Icons.keyboard_arrow_up, size: 16, color: AppColors.primaryTeal),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'E-Ticket aktif setelah semua berkas diverifikasi petugas.',
            style: TextStyle(
              fontSize: AppTypography.sizeCaption,
              color: AppColors.textSecondary,
              fontFamily: 'Inter',
              height: 1.35,
            ),
          ),
          /* Tenggat unggah dari server. Saat admin sedang memeriksa, jamnya
             berhenti — jadi yang ditampilkan chip tanpa angka, bukan hitungan
             mundur yang seolah terus berjalan. */
          if (booking.documentDeadline != null &&
              booking.documentDeadline!.state != DocumentDeadlineState.tidakAda) ...[
            const SizedBox(height: 10),
            _buildDocumentDeadlineChip(booking.documentDeadline!),
          ],
          const SizedBox(height: 12),

          // Peringatan Revisi Jika Ditolak Admin (Clean UI)
          if (status == DocumentStatus.rejected) ...[
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF2F2),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFFECACA)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.warning_amber_rounded, size: 16, color: Color(0xFFDC2626)),
                      const SizedBox(width: 6),
                      const Text(
                        'Catatan staf',
                        style: TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF991B1B),
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  // Kutipan blok: ditandai garis kiri, tanpa tanda kutip ganda.
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.only(left: 10),
                    decoration: const BoxDecoration(
                      border: Border(left: BorderSide(color: Color(0xFFDC2626), width: 2)),
                    ),
                    child: Text(
                      _formatRejectionReason(doc?.rejectionReason),
                      style: const TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        fontWeight: FontWeight.w400,
                        height: 1.35,
                        color: Color(0xFF991B1B),
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],

          // 3 Baris Dokumen Sesuai Mockup Clean UI
          // 1. e-KTP
          _buildCleanDocRow(
            title: '1. Foto e-KTP Asli',
            subtitle: isDraftKtpNew
                ? '✓ Berkas baru dipilih, siap dikirim'
                : (isKtpTargeted
                    ? 'Ditolak • Perlu foto ulang'
                    : (hasKtp
                        ? (isVerified
                            ? 'Terverifikasi oleh staf'
                            : (isRejected
                                ? 'Foto e-KTP terunggah'
                                : 'Foto e-KTP menunggu verifikasi'))
                        : 'Belum diunggah • Wajib sesuai nama penyewa')),
            isUploaded: hasKtp,
            isVerified: isVerified,
            isDraftNew: isDraftKtpNew,
            isRejected: isKtpTargeted && !isDraftKtpNew,
            icon: Icons.badge_outlined,
            previewBytes: _draftKtpBytes,
            previewUrl: doc?.ktpUrl,
            onAction: () => _pickDocument('ktp', 'Foto e-KTP Asli'),
          ),
          const SizedBox(height: 10),

          // 2. SIM A
          _buildCleanDocRow(
            title: '2. Foto SIM A Aktif',
            subtitle: isDraftSimNew
                ? '✓ Berkas baru dipilih, siap dikirim'
                : (isSimTargeted
                    ? 'Ditolak • Perlu foto ulang'
                    : (hasSim
                        ? (isVerified
                            ? 'Terverifikasi oleh staf'
                            : (isRejected
                                ? 'Foto SIM A terunggah'
                                : 'Foto SIM A menunggu verifikasi'))
                        : 'Belum diunggah • Masa berlaku masih aktif')),
            isUploaded: hasSim,
            isVerified: isVerified,
            isDraftNew: isDraftSimNew,
            isRejected: isSimTargeted && !isDraftSimNew,
            icon: Icons.credit_card_outlined,
            previewBytes: _draftSimBytes,
            previewUrl: doc?.simUrl,
            onAction: () => _pickDocument('sim', 'Foto SIM A Aktif'),
          ),
          const SizedBox(height: 10),

          // 3. Surat Pernyataan (Dengan 2 Tombol Berdampingan)
          _buildCleanStatementRow(
            booking: booking,
            hasStatement: hasStatement,
            isVerified: isVerified,
            isDraftNew: isDraftStatementNew,
            isRejected: isStatementTargeted && !isDraftStatementNew,
            previewBytes: _draftStatementBytes,
            previewUrl: doc?.statementLetterUrl,
          ),
          const SizedBox(height: 12),

          // Tombol Kirim Berkas ke Admin (Bila ada draft baru atau rejected)
          if (hasAnyDraft || status == DocumentStatus.rejected) ...[
            SizedBox(
              width: double.infinity,
              height: (44 * MediaQuery.textScalerOf(context).scale(1)).clamp(44, 88),
              child: ElevatedButton.icon(
                onPressed: (!hasAnyDraft || _isUploadingDocument)
                    ? null
                    : () => _submitDocuments(booking),
                icon: _isUploadingDocument
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.cloud_upload_outlined, size: 16),
                label: Text(
                  _isUploadingDocument
                      ? 'Mengirim Berkas...'
                      : (hasAnyDraft
                          ? 'Kirim Pembaruan Dokumen'
                          : 'Pilih berkas untuk diunggah'),
                  style: const TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'Inter',
                  ),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primaryTeal,
                  disabledBackgroundColor: const Color(0xFFCBD5E1),
                  foregroundColor: Colors.white,
                  disabledForegroundColor: const Color(0xFF64748B),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  elevation: 0,
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
        ],
      ),
    );
  }

  String? _resolveDocumentPreviewUrl(String? rawUrl) {
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      return null;
    }
    final clean = rawUrl?.trim() ?? '';
    if (clean.isEmpty) return null;
    return ApiConstants.alamatMedia(clean);
  }

  DocumentUploadState _resolveDocUploadState({
    required bool isDraftNew,
    required bool isRejected,
    required bool isVerified,
    required bool isUploaded,
  }) {
    if (isDraftNew) return DocumentUploadState.previewSelected;
    if (isRejected) return DocumentUploadState.rejected;
    if (isVerified) return DocumentUploadState.approved;
    if (isUploaded) return DocumentUploadState.waitingVerification;
    return DocumentUploadState.empty;
  }

  Widget _buildCleanDocRow({
    required String title,
    required String subtitle,
    required bool isUploaded,
    required bool isVerified,
    required IconData icon,
    required VoidCallback onAction,
    bool isDraftNew = false,
    bool isRejected = false,
    String? actionLabel,
    Uint8List? previewBytes,
    String? previewUrl,
  }) {
    final state = _resolveDocUploadState(
      isDraftNew: isDraftNew,
      isRejected: isRejected,
      isVerified: isVerified,
      isUploaded: isUploaded,
    );
    final label = isDraftNew
        ? (actionLabel ?? 'Ganti File')
        : isRejected
        ? (actionLabel ?? 'Unggah Ulang')
        : isVerified
        ? 'Selesai'
        : isUploaded
        ? (actionLabel ?? 'Ubah')
        : (actionLabel ?? 'Unggah');

    return UnifiedDocumentUploader(
      title: title,
      subtitle: subtitle,
      state: state,
      icon: icon,
      actionLabel: label,
      onAction: isVerified ? null : onAction,
      previewBytes: previewBytes,
      previewImageUrl: _resolveDocumentPreviewUrl(previewUrl),
    );
  }

  Widget _buildCleanStatementRow({
    required BookingModel booking,
    required bool hasStatement,
    required bool isVerified,
    bool isDraftNew = false,
    bool isRejected = false,
    Uint8List? previewBytes,
    String? previewUrl,
  }) {
    late final String statementSubtitle;
    late final String uploadButtonLabel;
    late final Color uploadTextColor;
    late final BorderSide uploadSide;

    if (isDraftNew) {
      statementSubtitle = '✓ Berkas baru dipilih, siap dikirim';
      uploadButtonLabel = 'Ganti File';
      uploadTextColor = AppColors.textSecondary;
      uploadSide = const BorderSide(color: AppColors.borderMedium);
    } else if (isRejected) {
      statementSubtitle = 'Ditolak • Perlu tanda tangan ulang dan difoto jelas';
      uploadButtonLabel = 'Unggah Ulang';
      uploadTextColor = AppColors.primaryNavy;
      uploadSide = const BorderSide(color: AppColors.primaryNavy, width: 1.1);
    } else if (isVerified) {
      statementSubtitle = 'Surat pernyataan telah diverifikasi staf.';
      uploadButtonLabel = 'Selesai';
      uploadTextColor = AppColors.statusSuccessFg;
      uploadSide = const BorderSide(color: AppColors.statusSuccessBorder);
    } else if (hasStatement) {
      statementSubtitle = 'surat_ttd_basah.jpg • Menunggu verifikasi staf.';
      uploadButtonLabel = 'Unggah Ulang';
      uploadTextColor = AppColors.primaryNavy;
      uploadSide = const BorderSide(color: AppColors.borderMedium);
    } else {
      statementSubtitle =
          'Unduh template, cetak, isi & tanda tangan basah, lalu unggah fotonya.';
      uploadButtonLabel = 'Unggah TTD';
      uploadTextColor = AppColors.primaryNavy;
      uploadSide = const BorderSide(color: AppColors.borderMedium);
    }

    final state = _resolveDocUploadState(
      isDraftNew: isDraftNew,
      isRejected: isRejected,
      isVerified: isVerified,
      isUploaded: hasStatement,
    );

    return UnifiedDocumentUploader(
      title: '3. Surat Pernyataan Penyewa',
      subtitle: statementSubtitle,
      state: state,
      icon: Icons.description_outlined,
      previewBytes: previewBytes,
      previewImageUrl: _resolveDocumentPreviewUrl(previewUrl),
      secondaryAction: Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () => _showStatementTemplateModal(context),
              icon: const Icon(Icons.download_rounded, size: 15),
              label: const FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  'Unduh Template',
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 44),
                foregroundColor: AppColors.textPrimary,
                side: const BorderSide(color: AppColors.borderMedium),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: isVerified
                  ? null
                  : () => _pickDocument('statement', 'Surat Pernyataan TTD Basah'),
              icon: const Icon(Icons.upload_rounded, size: 15),
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  uploadButtonLabel,
                  maxLines: 1,
                  style: const TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 44),
                foregroundColor: uploadTextColor,
                side: uploadSide,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /* Surat pernyataan diisi tangan, bukan dicetak terisi: yang dibagikan ke
     penyewa hanya blanko resmi. Sebelumnya layar ini menampilkan nama, unit,
     dan periode yang diklaim "terisi otomatis", padahal berkas yang benar-benar
     dipakai admin adalah hasil pindaian bertanda tangan basah. */
  void _showStatementTemplateModal(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.88),
          child: Column(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: const BoxDecoration(
                  color: AppColors.primaryNavy,
                  borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                ),
                child: Row(
                  children: [
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'TEMPLATE SURAT PERNYATAAN',
                            style: TextStyle(
                              fontSize: AppTypography.sizeTiny,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.6,
                              color: Color(0xFF38BDF8),
                              fontFamily: 'Inter',
                            ),
                          ),
                          SizedBox(height: 2),
                          Text(
                            'Blanko kosong: cetak, isi, tanda tangan, lalu foto',
                            style: TextStyle(
                              fontSize: AppTypography.sizeCaption,
                              color: Colors.white70,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(Icons.close, color: Colors.white70, size: 20),
                    ),
                  ],
                ),
              ),
              Expanded(child: _buildStatementTemplatePreview()),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(ctx),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size.fromHeight(44),
                            foregroundColor: AppColors.textPrimary,
                            side: const BorderSide(color: AppColors.borderSubtle),
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: const Text('Tutup'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _downloadStatementTemplate();
                          },
                          icon: const Icon(Icons.download_rounded, size: 16),
                          label: const Text('Unduh Template'),
                          style: ElevatedButton.styleFrom(
                            minimumSize: const Size.fromHeight(44),
                            backgroundColor: AppColors.primaryTeal,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            elevation: 0,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Pratinjau blanko diambil dari server supaya teks klausul tidak disalin
  /// ganda di klien dan selalu sama dengan berkas PDF yang diunduh.
  Widget _buildStatementTemplatePreview() {
    return Container(
      color: const Color(0xFFF1F5F9),
      padding: const EdgeInsets.all(16),
      child: FutureBuilder<Map<String, dynamic>>(
        future: _statementTemplateFuture ??=
            _documentApiService.fetchStatementTemplateText(),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }

          final data = snapshot.data ?? const <String, dynamic>{};
          final clauses = (data['clauses'] as List?) ?? const [];
          final instructions = (data['instructions'] as List?) ?? const [];

          return SingleChildScrollView(
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFCBD5E1)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Column(
                      children: [
                        Text(
                          (data['title'] ?? 'FORM KESANGGUPAN SEWA ARMADA LEPAS KUNCI').toString(),
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: AppTypography.sizeCaption,
                            fontWeight: FontWeight.w800,
                            color: AppColors.textPrimary,
                            fontFamily: 'Inter',
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          (data['company'] ?? 'PT MOBILJURAGAN TRANS MERAUKE').toString(),
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: AppTypography.sizeTiny,
                            color: AppColors.textSecondary,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 16, color: Color(0xFFCBD5E1)),
                  Text(
                    (data['introduction'] ?? '').toString(),
                    style: const TextStyle(
                      fontSize: AppTypography.sizeTiny,
                      height: 1.4,
                      color: AppColors.textPrimary,
                      fontFamily: 'Inter',
                    ),
                  ),
                  const SizedBox(height: 10),
                  for (final clause in clauses) ...[
                    Text(
                      '${clause['number']}. ${clause['title']}',
                      style: const TextStyle(
                        fontSize: AppTypography.sizeTiny,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      (clause['text'] ?? '').toString(),
                      style: const TextStyle(
                        fontSize: AppTypography.sizeTiny,
                        height: 1.4,
                        color: AppColors.textSecondary,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  const Divider(height: 16, color: Color(0xFFCBD5E1)),
                  const Text(
                    'Cara mengisi',
                    style: TextStyle(
                      fontSize: AppTypography.sizeTiny,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                      fontFamily: 'Inter',
                    ),
                  ),
                  const SizedBox(height: 4),
                  for (var i = 0; i < instructions.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        '${i + 1}. ${instructions[i]}',
                        style: const TextStyle(
                          fontSize: AppTypography.sizeTiny,
                          height: 1.35,
                          color: AppColors.textSecondary,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                  if (snapshot.hasError)
                    const Padding(
                      padding: EdgeInsets.only(top: 8),
                      child: Text(
                        'Pratinjau tidak dapat dimuat. Tombol unduh tetap bisa dipakai.',
                        style: TextStyle(
                          fontSize: AppTypography.sizeTiny,
                          color: Color(0xFFB45309),
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /*
   * Mengunduh formulir kosong, MENYIMPANNYA, lalu membuka lembar bagikan.
   *
   * Versi sebelumnya hanya menampilkan notifikasi "berhasil diunduh" padahal
   * isi berkasnya dibuang. Pelanggan tidak pernah memegang file, sehingga tidak
   * ada yang bisa dicetak dan alur tanda tangan basah tidak mungkin berjalan.
   */
  Future<void> _downloadStatementTemplate() async {
    try {
      final berkas = await _documentApiService.downloadStatementTemplatePdf();
      final kbSize = (berkas.isi.lengthInBytes / 1024).toStringAsFixed(1);

      /*
       * Nama dan tipe berkas mengikuti apa yang dikirim server, karena dokumen
       * resmi bisa berupa PDF atau Word tergantung unggahan admin. Memaksakan
       * akhiran .pdf pada berkas Word membuat penerima gagal membukanya.
       */
      final path = await BerkasUnduhan.simpanDanBagikan(
        isi: berkas.isi,
        namaBerkas: berkas.namaBerkas,
        mime: berkas.mime,
        judul: 'Form Kesanggupan Penyewa',
        teks:
            'Cetak formulir ini di kertas A4, tanda tangani dengan meterai, lalu foto dan unggah kembali di aplikasi.',
      );

      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: AppColors.primaryNavy,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          duration: const Duration(seconds: 6),
          content: Text(
            'Formulir tersimpan ($kbSize KB). Cetak A4, tanda tangani, lalu foto dan unggah kembali.\n$path',
            style: const TextStyle(fontFamily: 'Inter', fontSize: 12),
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: const Color(0xFFB91C1C),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          content: Text(
            PesanGalat.ramah('Formulir gagal diunduh', galat: e),
            style: const TextStyle(fontFamily: 'Inter'),
          ),
        ),
      );
    }
  }
  final ImagePicker _imagePicker = ImagePicker();

  Future<void> _pickDocument(String slotType, String slotTitle) async {
    /* Di lingkungan pengujian tidak ada kamera/galeri. Draft diisi berkas
       contoh di memori supaya alur "pilih berkas -> kirim" tetap bisa diuji. */
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      final sample = XFile.fromData(
        Uint8List.fromList(const [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46]),
        name: '$slotType.jpg',
      );
      setState(() {
        if (slotType == 'statement') {
          _draftStatement = sample;
        } else if (slotType == 'ktp') {
          _draftKtp = sample;
        } else if (slotType == 'sim') {
          _draftSim = sample;
        }
      });
      return;
    }


    final ImageSource? source = await showModalBottomSheet<ImageSource>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      backgroundColor: AppColors.cardWhite,
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Unggah $slotTitle',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeBodyLarge,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Pilih sumber dokumen resmi yang jelas dan tidak buram.',
                  style: TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    color: AppColors.textSecondary,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 16),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.tealLight,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.camera_alt_outlined, color: AppColors.primaryTeal),
                  ),
                  title: const Text(
                    'Ambil Foto Kamera',
                    style: TextStyle(fontWeight: FontWeight.w600, fontFamily: 'Inter'),
                  ),
                  onTap: () => Navigator.pop(ctx, ImageSource.camera),
                ),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.surfaceLight,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.photo_library_outlined, color: AppColors.primaryNavy),
                  ),
                  title: const Text(
                    'Pilih dari Galeri HP',
                    style: TextStyle(fontWeight: FontWeight.w600, fontFamily: 'Inter'),
                  ),
                  onTap: () => Navigator.pop(ctx, ImageSource.gallery),
                ),
              ],
            ),
          ),
        );
      },
    );

    if (source == null) return;

    final hasilIzin = await _cekIzinSumberGambar(source);
    if (!mounted) return;
    if (hasilIzin != null) {
      _tampilkanSnackBarErrorMedia(
        context,
        hasilIzin.$1,
        bukaPengaturan: hasilIzin.$2,
      );
      return;
    }

    try {
      /* Batas server 5 MB. Perekam gambar sudah mengecilkan dimensi dan
         menurunkan kualitas; kalau hasilnya masih terlalu besar, berkas
         ditolak di sini supaya pengguna tidak menunggu unggahan yang pasti
         gagal. */
      final XFile? file = await _imagePicker.pickImage(
        source: source,
        maxWidth: 1280,
        maxHeight: 1280,
        imageQuality: 72,
      );

      if (file == null) return;

      final sizeBytes = await file.length();
      if (sizeBytes > _maxDocumentBytes) {
        if (!mounted) return;
        final sizeMb = (sizeBytes / (1024 * 1024)).toStringAsFixed(1);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Foto $sizeMb MB, melebihi batas 5 MB. Ambil ulang dari jarak lebih dekat atau pilih foto lain.',
            ),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            backgroundColor: const Color(0xFFDC2626),
          ),
        );
        return;
      }

      Uint8List? pickedBytes;
      if (!(!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST'))) {
        try {
          pickedBytes = await file.readAsBytes();
        } catch (_) {}
      }

      if (!mounted) return;
      setState(() {
        if (slotType == 'statement') {
          _draftStatement = file;
          _draftStatementBytes = pickedBytes;
        } else if (slotType == 'ktp') {
          _draftKtp = file;
          _draftKtpBytes = pickedBytes;
        } else if (slotType == 'sim') {
          _draftSim = file;
          _draftSimBytes = pickedBytes;
        }
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Berkas $slotTitle berhasil dipilih.'),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          backgroundColor: AppColors.primaryNavy,
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      final (pesanGalat, bukaPengaturan) = _pesanErrorPilihGambar(e);
      _tampilkanSnackBarErrorMedia(
        context,
        pesanGalat,
        bukaPengaturan: bukaPengaturan,
      );
    }
  }

  Future<void> _submitDocuments(BookingModel booking) async {
    if (_isUploadingDocument) return;
    final statement = _draftStatement;
    final ktp = _draftKtp;
    final sim = _draftSim;

    if (statement == null && ktp == null && sim == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Pilih minimal salah satu dokumen persyaratan untuk diunggah.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    /* Controller diambil sebelum ada await: memakai context setelah unggahan
       selesai berisiko kalau layar sudah ditutup pengguna. */
    final bookingController = context.read<BookingController>();
    setState(() => _isUploadingDocument = true);
    try {
      final updated = await _documentApiService.uploadBookingDocuments(
        bookingId: booking.id,
        statementLetter: statement,
        ktp: ktp,
        sim: sim,
      );

      if (mounted) {
        setState(() {
          _bookingDocument = updated;
          _isUploadingDocument = false;
          /* Draft dikosongkan setelah server menyimpan berkas. Kalau dibiarkan,
             tombol kirim tetap dianggap "ada berkas baru" dan pengguna bisa
             mengirim ulang berkas yang sama tanpa sadar. */
          _draftStatement = null;
          _draftKtp = null;
          _draftSim = null;
          _draftStatementBytes = null;
          _draftKtpBytes = null;
          _draftSimBytes = null;
        });

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: AppColors.primaryNavy,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: const Text(
              'Dokumen persyaratan berhasil dikirim ke admin operasional untuk diverifikasi.',
              style: TextStyle(fontFamily: 'Inter'),
            ),
          ),
        );

        /* Respons unggah hanya memuat data dokumen. Status pesanan bisa berubah
           bersamaan (mis. admin sudah memverifikasi), jadi data server diambil
           ulang alih-alih menebak dari respons tadi. */
        await _loadBookingDocuments();
        if (mounted) {
          await bookingController.refreshActiveBookingStatus(booking.id);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isUploadingDocument = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFB91C1C),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: Text(
              PesanGalat.ramah('Dokumen gagal dikirim', galat: e),
              style: const TextStyle(fontFamily: 'Inter'),
            ),
          ),
        );
      }
    }
  }

  Widget _buildStepRow({
    required int stepNumber,
    required String title,
    required String subtitle,
    required bool isDone,
    required bool isActive,
    required bool isLast,
    String? badgeText,
    Color? badgeColor,
    Color? badgeBgColor,
  }) {
    Color iconColor;
    Color iconBgColor;
    Widget iconChild;

    if (isDone) {
      iconBgColor = AppColors.badgeGreenBg;
      iconColor = AppColors.badgeGreenText;
      iconChild = Icon(Icons.check, size: 14, color: iconColor);
    } else if (isActive) {
      iconBgColor = badgeBgColor ?? AppColors.tealLight;
      iconColor = badgeColor ?? AppColors.primaryTeal;
      iconChild = Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(
          color: iconColor,
          shape: BoxShape.circle,
        ),
      );
    } else {
      iconBgColor = AppColors.surfaceLight;
      iconColor = AppColors.textSecondary;
      iconChild = Text(
        '$stepNumber',
        style: TextStyle(
          fontSize: AppTypography.sizeCaption,
          fontWeight: FontWeight.w600,
          color: iconColor,
          fontFamily: 'Inter',
        ),
      );
    }

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Column(
            children: [
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: iconBgColor,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: isActive
                        ? (badgeColor ?? AppColors.primaryTeal)
                        : (isDone ? AppColors.badgeGreenText : AppColors.borderSubtle),
                    width: isActive ? 2 : 1,
                  ),
                ),
                child: Center(child: iconChild),
              ),
              if (!isLast)
                Expanded(
                  child: Container(
                    width: 2,
                    color: isDone ? AppColors.badgeGreenText : AppColors.borderSubtle,
                    margin: const EdgeInsets.symmetric(vertical: 4),
                  ),
                ),
            ],
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: isLast ? 0 : 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: double.infinity,
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            fontSize: AppTypography.sizeBodyLarge,
                            fontWeight: (isActive || isDone)
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: isActive
                                ? AppColors.primaryNavy
                                : (isDone
                                      ? AppColors.textPrimary
                                      : AppColors.textSecondary),
                            fontFamily: 'Inter',
                          ),
                        ),
                        if (isActive && !isDone)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: badgeBgColor ?? AppColors.tealLight,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              badgeText ?? 'PROSES',
                              style: TextStyle(
                                fontSize: AppTypography.sizeMicro,
                                fontWeight: FontWeight.w700,
                                color: badgeColor ?? AppColors.primaryTeal,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                        if (isLast && isDone)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: badgeBgColor ?? AppColors.statusSuccessBg,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              badgeText ?? 'SELESAI',
                              style: TextStyle(
                                fontSize: AppTypography.sizeMicro,
                                fontWeight: FontWeight.w700,
                                color: badgeColor ?? AppColors.statusSuccessFg,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      fontSize: AppTypography.sizeCaption,
                      fontWeight: FontWeight.w400,
                      color: AppColors.textSecondary,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }




  /// Baris penyeimbang antara rincian dan total tagihan.
  ///
  /// Tarif dari admin bersifat final (flat), sedangkan rincian dihitung dari
  /// harga katalog. Tanpa baris ini jumlah rincian bisa berbeda dengan total
  /// yang harus dibayar — sumber pertanyaan "kok totalnya beda?".
  Widget _buildTariffGapRow(BookingModel booking) {
    final displayed = booking.vehicleSubtotal +
        (booking.withDriver ? booking.driverSubtotal : 0) +
        booking.serviceFee +
        booking.adjustmentsTotal;
    final gap = booking.totalCost - displayed;
    if (gap == 0) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: _buildTariffRow(
        'Penyesuaian tarif dari admin',
        '${gap < 0 ? '-Rp ' : '+Rp '}${_formatRupiah(gap.abs())}',
      ),
    );
  }

  Widget _buildTariffRow(String label, String value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(
              fontSize: AppTypography.sizeBody,
              fontWeight: FontWeight.w400,
              color: AppColors.textSecondary,
              fontFamily: 'Inter',
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          value,
          style: const TextStyle(
            fontSize: AppTypography.sizeBody,
            fontWeight: FontWeight.w600,
            color: AppColors.textPrimary,
            fontFamily: 'Inter',
          ),
        ),
      ],
    );
  }


  Widget _buildTicketDetailItem({
    required String label,
    required String value,
    String? subValue,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: AppTypography.sizeTiny,
            color: AppColors.textSecondary,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: const TextStyle(
            fontSize: AppTypography.sizeBody,
            fontWeight: FontWeight.w700,
            color: AppColors.textPrimary,
            fontFamily: 'Inter',
          ),
        ),
        if (subValue != null) ...[
          const SizedBox(height: 1),
          Text(
            subValue,
            style: const TextStyle(
              fontSize: AppTypography.sizeTiny,
              color: AppColors.textSecondary,
              fontFamily: 'Inter',
            ),
          ),
        ],
      ],
    );
  }


  Widget _buildETicketCard(BuildContext context, BookingModel booking) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.borderSubtle, width: 1.2),
        boxShadow: [
          BoxShadow(
            color: AppColors.primaryNavy.withValues(alpha: 0.04),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Tiket Resmi
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: const BoxDecoration(
              color: AppColors.primaryNavy,
              borderRadius: BorderRadius.vertical(top: Radius.circular(15)),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.confirmation_num_outlined, size: 18, color: Color(0xFF38BDF8)),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'E-TICKET RESERVASI MOBILJURAGAN',
                            style: TextStyle(
                              fontSize: AppTypography.sizeTiny,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.8,
                              color: Colors.white70,
                              fontFamily: 'Inter',
                            ),
                          ),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  booking.id,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: AppTypography.sizeTitle,
                                    fontWeight: FontWeight.w800,
                                    color: Colors.white,
                                    fontFamily: 'Inter',
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              InkWell(
                                onTap: () {
                                  Clipboard.setData(ClipboardData(text: booking.id));
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Kode reservasi berhasil disalin'),
                                      duration: Duration(seconds: 2),
                                    ),
                                  );
                                },
                                borderRadius: BorderRadius.circular(4),
                                child: const Padding(
                                  padding: EdgeInsets.all(3),
                                  child: Icon(
                                    Icons.copy_rounded,
                                    size: 15,
                                    color: Colors.white70,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xFF065F46),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: const Color(0xFF34D399),
                          width: 0.8,
                        ),
                      ),
                      child: const Text(
                        'LUNAS',
                        style: TextStyle(
                          fontSize: AppTypography.sizeTiny,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFFD1FAE5),
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: _isRefreshing ? null : () => _manualRefreshStatus(booking),
                      borderRadius: BorderRadius.circular(6),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: _isRefreshing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                              )
                            : const Icon(Icons.sync_rounded, size: 16, color: Colors.white70),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // Detail Isi Tiket
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Grid Ringkasan Reservasi
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: _buildTicketDetailItem(
                        label: 'Armada Kendaraan',
                        value: booking.vehicle.name,
                        subValue: 'Plat: ${booking.vehicle.plateNumber}',
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _buildTicketDetailItem(
                        label: 'Model Sewa',
                        value: booking.modeLabel,
                        subValue: '${booking.durationDays} Hari Operasional',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: _buildTicketDetailItem(
                        label: booking.withDriver
                            ? 'Waktu Penjemputan'
                            : 'Waktu Pengambilan Kunci',
                        value: formatTanggalSingkat(booking.startDate),
                        subValue: booking.startTime,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _buildTicketDetailItem(
                        label: booking.withDriver
                            ? 'Lokasi Penjemputan'
                            : 'Lokasi Pengambilan Kunci',
                        value: booking.pickupLocation,
                        subValue: 'Merauke, Papua Selatan',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),

                // Verifikasi Kode Reservasi Serah Terima (Tanpa QR statis / awalan MBJ-)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                  decoration: BoxDecoration(
                    color: AppColors.surfaceLight,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.borderSubtle),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.confirmation_number_outlined,
                        size: 24,
                        color: AppColors.primaryNavy,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Kode Reservasi: ${booking.id}',
                              style: const TextStyle(
                                fontSize: AppTypography.sizeCaption,
                                fontWeight: FontWeight.w700,
                                color: AppColors.textPrimary,
                                fontFamily: 'Inter',
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              booking.withDriver
                                  ? 'Tunjukkan kode reservasi ini ke petugas atau sopir saat serah terima unit'
                                  : 'Tunjukkan kode reservasi ini ke petugas saat pengambilan kunci',
                              style: const TextStyle(
                                fontSize: AppTypography.sizeCaption,
                                color: AppColors.textSecondary,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 4),
                      IconButton(
                        tooltip: 'Salin kode reservasi',
                        constraints: const BoxConstraints(
                          minWidth: 44,
                          minHeight: 44,
                        ),
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: booking.id));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Kode reservasi berhasil disalin'),
                              duration: Duration(seconds: 2),
                            ),
                          );
                        },
                        icon: const Icon(
                          Icons.copy_rounded,
                          size: 18,
                          color: AppColors.primaryNavy,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _showOnlinePaymentSheet(BuildContext context, BookingModel booking) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) {
        return OnlinePaymentSheetModal(
          booking: booking,
          onPaymentUpdated: (updatedPayment) {
            setState(() {
              _payment = updatedPayment;
            });
          },
        );
      },
    );
  }

  Widget _buildCompletedBannerCard(BookingModel booking) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.statusSuccessBorder, width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: (42 * MediaQuery.textScalerOf(context).scale(1)).clamp(42, 84),
                decoration: BoxDecoration(
                  color: AppColors.statusSuccessBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.statusSuccessBorder),
                ),
                child: const Icon(
                  Icons.verified_rounded,
                  size: 24,
                  color: AppColors.statusSuccessFg,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Penyewaan Selesai',
                      style: TextStyle(
                        fontSize: AppTypography.sizeTitle,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF15803D),
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Unit ${booking.vehicle.name} telah kembali ke kantor',
                      style: const TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        color: AppColors.textSecondary,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.badgeGreenBg,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text(
                  'TUNTAS',
                  style: TextStyle(
                    fontSize: AppTypography.sizeTiny,
                    fontWeight: FontWeight.w700,
                    color: AppColors.badgeGreenText,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Divider(height: 1, color: Color(0xFFDCFCE7)),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  'Kode reservasi: ${booking.id}',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Salin kode reservasi',
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: booking.id));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Kode reservasi berhasil disalin'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                },
                icon: const Icon(
                  Icons.copy_rounded,
                  size: 16,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            'Masa sewa ${booking.vehicle.name} telah selesai dan unit telah diterima dalam kondisi baik oleh tim kantor operasional CV. Mobil Juragan Merauke. Terima kasih telah mempercayai layanan kami!',
            style: const TextStyle(
              fontSize: AppTypography.sizeBody,
              height: 1.45,
              fontWeight: FontWeight.w400,
              color: AppColors.textPrimary,
              fontFamily: 'Inter',
            ),
          ),
        ],
      ),
    );
  }

  String _alasanBatalBanner(BookingModel booking) {
    final reason = booking.cancellationReason?.trim();
    if (reason != null && reason.isNotEmpty) return reason;
    if (booking.isRejectedByAdmin) {
      return 'Pengajuan sewa tidak dapat disetujui admin kantor.';
    }
    final actor = booking.cancelledBy?.toUpperCase();
    if (actor == 'ADMIN') return 'Dibatalkan oleh admin kantor.';
    if (actor == 'SYSTEM') {
      return 'Dibatalkan otomatis karena batas waktu terlewati.';
    }
    return 'Dibatalkan oleh pemesan';
  }

  Widget _buildCancelledActorBadge(BookingModel booking) {
    if (booking.isRejectedByAdmin) {
      return const StatusBadge(
        label: 'Ditolak Admin',
        tone: StatusTone.danger,
        icon: Icons.block_rounded,
      );
    }
    final actor = booking.cancelledBy?.toUpperCase();
    if (actor == 'ADMIN') {
      return const StatusBadge(
        label: 'Dibatalkan Admin',
        tone: StatusTone.danger,
        icon: Icons.cancel_outlined,
      );
    }
    if (actor == 'SYSTEM') {
      return const StatusBadge(
        label: 'Dibatalkan Otomatis',
        tone: StatusTone.neutral,
        icon: Icons.timer_off_outlined,
      );
    }
    return StatusBadge(
      label: actor == 'CUSTOMER' || actor == 'PELANGGAN'
          ? 'Dibatalkan Anda'
          : 'Selesai Ditutup',
      tone: StatusTone.neutral,
    );
  }

  Widget _buildCancelledBannerCard(BookingModel booking) {
    final hasRefund = booking.refundStatus != null ||
        (booking.cancellationRefundAmount ?? 0) > 0;
    final refundAmount = booking.cancellationRefundAmount ?? 0;
    final penaltyAmount = (booking.totalCost - refundAmount).clamp(
      0,
      booking.totalCost,
    );
    final cancelledAtText = booking.cancelledAt != null
        ? '${booking.cancelledAt!.day.toString().padLeft(2, '0')}/${booking.cancelledAt!.month.toString().padLeft(2, '0')}/${booking.cancelledAt!.year}, ${booking.cancelledAt!.hour.toString().padLeft(2, '0')}.${booking.cancelledAt!.minute.toString().padLeft(2, '0')} WIT'
        : 'Waktu pembatalan tidak tercatat';

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: AppColors.borderSubtle, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: (42 * MediaQuery.textScalerOf(context).scale(1)).clamp(42, 84),
                decoration: BoxDecoration(
                  color: AppColors.surfaceLight,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.borderSubtle),
                ),
                child: const Icon(
                  Icons.event_busy_rounded,
                  size: 22,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Text(
                          booking.isRejectedByAdmin
                              ? 'Pengajuan Ditolak'
                              : 'Reservasi Dibatalkan',
                          style: const TextStyle(
                            fontSize: AppTypography.sizeAmount,
                            fontWeight: FontWeight.w800,
                            color: AppColors.textPrimary,
                            fontFamily: 'Inter',
                          ),
                        ),
                        _buildCancelledActorBadge(booking),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        const Icon(
                          Icons.schedule,
                          size: 13,
                          color: AppColors.textSecondary,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            cancelledAtText,
                            style: const TextStyle(
                              fontSize: AppTypography.sizeCaption,
                              color: AppColors.textSecondary,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          const Divider(height: 1, color: AppColors.borderSubtle),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  'Kode reservasi: ${booking.id}',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Salin kode reservasi',
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: booking.id));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Kode reservasi berhasil disalin'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                },
                icon: const Icon(
                  Icons.copy_rounded,
                  size: 16,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Baris Alasan Pembatalan (Layout Rapi & Profesional)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Lebar label sebelumnya dipatok 125 px, sehingga label meluber
              // saat ukuran teks sistem diperbesar. Kini label ikut fleksibel.
              Expanded(
                flex: 2,
                child: Text(
                  'Alasan Pembatalan',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeBody,
                    fontWeight: FontWeight.w500,
                    color: AppColors.textSecondary,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 3,
                child: Text(
                  _alasanBatalBanner(booking),
                  style: const TextStyle(
                    fontSize: AppTypography.sizeBody,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                    fontFamily: 'Inter',
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 14),

          // Penyelesaian Finansial (Ledger Box Flat & Rapi)
          if (hasRefund) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: AppColors.surfaceLight,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.borderSubtle),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(
                        Icons.account_balance_wallet_outlined,
                        size: 16,
                        color: AppColors.primaryTeal,
                      ),
                      SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Rincian Pengembalian Dana',
                          style: TextStyle(
                            fontSize: AppTypography.sizeBody,
                            fontWeight: FontWeight.w700,
                            color: AppColors.textPrimary,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Expanded(
                        child: Text(
                          'Total Telah Dibayar',
                          style: TextStyle(
                            fontSize: AppTypography.sizeCaption,
                            color: AppColors.textSecondary,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ),
                      Text(
                        'Rp ${_formatRupiah(booking.totalCost)}',
                        style: const TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textPrimary,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Expanded(
                        child: Text(
                          'Potongan Pembatalan',
                          style: TextStyle(
                            fontSize: AppTypography.sizeCaption,
                            color: AppColors.statusDangerFg,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ),
                      Text(
                        penaltyAmount == 0
                            ? 'Rp 0 (Dikembalikan Penuh)'
                            : '-Rp ${_formatRupiah(penaltyAmount)}',
                        style: TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          fontWeight: FontWeight.w600,
                          color: penaltyAmount == 0
                              ? AppColors.statusSuccessFg
                              : AppColors.statusDangerFg,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Divider(height: 1, color: AppColors.borderSubtle),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          !booking.danaTerverifikasi
                              ? 'Estimasi Pengembalian (menunggu verifikasi dana)'
                              : (booking.refundStatus?.toUpperCase() == 'SELESAI'
                                    ? 'Dana Dikembalikan'
                                    : 'Dana Akan Dikembalikan'),
                          style: TextStyle(
                            fontSize: AppTypography.sizeBody,
                            fontWeight: FontWeight.w700,
                            color: booking.danaTerverifikasi
                                ? AppColors.statusSuccessFg
                                : AppColors.statusWarningFg,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'Rp ${_formatRupiah(refundAmount)}',
                        style: TextStyle(
                          fontSize: AppTypography.sizeBodyLarge,
                          fontWeight: FontWeight.w800,
                          color: booking.danaTerverifikasi
                              ? AppColors.statusSuccessFg
                              : AppColors.statusWarningFg,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _buildRefundAccountBox(booking),
                  const SizedBox(height: 8),
                  _buildRefundStatusRow(booking),
                ],
              ),
            ),
          ] else ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: const Row(
                children: [
                  Icon(Icons.info_outline, size: 16, color: AppColors.textSecondary),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Pesanan dibatalkan sebelum pembayaran dilakukan. Tidak ada tagihan atau potongan yang timbul.',
                      style: TextStyle(fontSize: AppTypography.sizeCaption, color: AppColors.textSecondary, fontFamily: 'Inter'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Kartu Bantuan Layanan Khusus Pesanan Dibatalkan
  Widget _buildCancelledAssistanceCard(BuildContext context, BookingModel booking) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: AppColors.cardWhite,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.borderSubtle, width: 1),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppColors.tealLight,
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(
              Icons.support_agent_rounded,
              color: AppColors.primaryTeal,
              size: 20,
            ),
          ),
          const SizedBox(width: 12),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Butuh Bantuan atau Jadwal Baru?',
                  style: TextStyle(
                    fontSize: AppTypography.sizeBody,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                    fontFamily: 'Inter',
                  ),
                ),
                SizedBox(height: 2),
                Text(
                  'Konsultasikan tanggal pengganti atau unit armada lainnya bersama tim CS MobilJuragan.',
                  style: TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    color: AppColors.textSecondary,
                    fontFamily: 'Inter',
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const ChatSupportScreen(),
                ),
              );
            },
            style: OutlinedButton.styleFrom(
              foregroundColor: AppColors.primaryTeal,
              side: const BorderSide(color: AppColors.primaryTeal),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            child: const Text(
              'Chat CS',
              style: AppTypography.captionBold,
            ),
          ),
        ],
      ),
    );
  }

  /// Kotak rekening tujuan pengembalian dana pada kartu pesanan yang dibatalkan.
  ///
  /// Rekening bisa kosong: pelanggan yang membatalkan lewat versi aplikasi lama
  /// tidak pernah mengirimnya, dan kantor butuh nomor rekening untuk mentransfer.
  Widget _buildRefundAccountBox(BookingModel booking) =>
      kotakRekeningRefund(booking);

  Widget _buildRefundStatusRow(BookingModel booking) =>
      barisStatusRefund(context, booking);

  void _showCancellationBottomSheet(BuildContext context, BookingModel booking) {
    final isPaid = booking.paymentStatus == 'PAID' ||
        booking.paymentStatus == 'PENDING_VERIFICATION' ||
        _payment?.status == PaymentStatus.paid ||
        _payment?.status == PaymentStatus.pendingVerification ||
        booking.status == BookingStatus.pembayaranSelesai ||
        booking.status == BookingStatus.verifikasiKantor ||
        booking.status == BookingStatus.mobilSiapDigunakan;

    const potonganBatal = 50000;
    final refundAmount = isPaid
        ? (booking.totalCost - potonganBatal).clamp(0, booking.totalCost)
        : 0;
    final penaltyAmount = isPaid ? booking.totalCost - refundAmount : 0;
    final namaAkun =
        context.read<AuthController>().currentUser?.name.trim() ?? '';
    final isUnverifiedPayment =
        booking.paymentStatus == 'PENDING_VERIFICATION' ||
        _payment?.status == PaymentStatus.pendingVerification ||
        !booking.danaTerverifikasi;

    StandardBottomSheet.show<void>(
      context: context,
      title: isPaid ? 'Ajukan Pembatalan & Refund' : 'Batalkan Pesanan',
      subtitle: 'Kode reservasi: ${booking.id}',
      icon: Icons.receipt_long_outlined,
      child: _CancellationBottomSheetContent(
        booking: booking,
        isPaid: isPaid,
        isUnverifiedPayment: isUnverifiedPayment,
        penaltyAmount: penaltyAmount,
        refundAmount: refundAmount,
        namaAkun: namaAkun,
        formatRupiah: _formatRupiah,
        onConfirm: (sheetContext, finalReason, draftRekening) async {
          final controller = context.read<BookingController>();
          final messenger = ScaffoldMessenger.of(context);
          VehicleController? vehicleController;
          try {
            vehicleController = context.read<VehicleController>();
          } catch (_) {}

          Navigator.pop(sheetContext);

          final galatBatal = await controller.cancelBooking(
            bookingId: booking.id,
            reason: finalReason,
            bankName: isPaid ? draftRekening.bankName : null,
            accountNumber: isPaid ? draftRekening.accountNumber : null,
            accountHolderName: isPaid ? draftRekening.accountHolderName : null,
          );

          if (galatBatal != null) {
            messenger.showSnackBar(
              SnackBar(
                backgroundColor: const Color(0xFFDC2626),
                behavior: SnackBarBehavior.floating,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                content: Text(galatBatal, style: AppTypography.bodyStrong),
              ),
            );
            return;
          }

          // Segera sinkronkan katalog armada agar badge ketersediaan langsung kembali Tersedia
          vehicleController?.refreshCatalog(force: true);

          messenger.showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF16A34A),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              content: Text(
                isPaid
                    ? 'Pengajuan pembatalan & refund berhasil dikirim.'
                    : 'Pesanan ${booking.id} berhasil dibatalkan.',
                style: AppTypography.bodyStrong,
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildActionButtons(BuildContext context, BookingModel booking) {
    final isCancelled = booking.status == BookingStatus.dibatalkan;
    final isCompleted = booking.status == BookingStatus.selesai;
    final isWaitingPayment = booking.status == BookingStatus.menungguPembayaran;
    final isPaid = booking.status == BookingStatus.pembayaranSelesai ||
        booking.status == BookingStatus.verifikasiKantor ||
        booking.status == BookingStatus.mobilSiapDigunakan;

    if (isCancelled) {
      return Column(
        children: [
          SizedBox(
            width: double.infinity,
            height: (48 * MediaQuery.textScalerOf(context).scale(1)).clamp(48, 96),
            child: ElevatedButton.icon(
              onPressed: () {
                final controller = context.read<BookingController>();
                controller.selectVehicle(booking.vehicle);
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => DateTimeScreen(vehicle: booking.vehicle),
                  ),
                );
              },
              icon: const Icon(Icons.refresh, size: 18, color: Colors.white),
              label: const Text(
                'Pesan Ulang Mobil Ini',
                style: AppTypography.cardTitle,
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primaryNavy,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                elevation: 0,
              ),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            height: (46 * MediaQuery.textScalerOf(context).scale(1)).clamp(46, 92),
            child: OutlinedButton(
              onPressed: () {
                Navigator.of(context).pushAndRemoveUntil(
                  MaterialPageRoute(builder: (_) => const MainNavigationScreen()),
                  (route) => false,
                );
              },
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.textPrimary,
                side: const BorderSide(color: AppColors.borderSubtle),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              child: const Text(
                'Kembali ke Beranda',
                style: AppTypography.bodyLargeStrong,
              ),
            ),
          ),
        ],
      );
    }

    if (isCompleted) {
      return Column(
        children: [
          SizedBox(
            width: double.infinity,
            height: (48 * MediaQuery.textScalerOf(context).scale(1)).clamp(48, 96),
            child: ElevatedButton.icon(
              onPressed: () {
                Navigator.of(context).pushAndRemoveUntil(
                  MaterialPageRoute(builder: (_) => const MainNavigationScreen(initialTabIndex: 0)),
                  (route) => false,
                );
              },
              icon: const Icon(Icons.home_rounded, size: 20, color: Colors.white),
              label: const Text(
                'Kembali ke Beranda',
                style: AppTypography.cardTitle,
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF16A34A),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                elevation: 0,
              ),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            height: (46 * MediaQuery.textScalerOf(context).scale(1)).clamp(46, 92),
            child: OutlinedButton.icon(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => ChatSupportScreen(booking: booking),
                  ),
                );
              },
              icon: const Icon(Icons.support_agent, size: 18, color: AppColors.primaryTeal),
              label: const Text(
                'Hubungi CS MobilJuragan',
                style: TextStyle(
                  fontSize: AppTypography.sizeBodyLarge,
                  fontWeight: FontWeight.w700,
                  color: AppColors.primaryTeal,
                  fontFamily: 'Inter',
                ),
              ),
              style: OutlinedButton.styleFrom(
                side: const BorderSide(color: AppColors.primaryTeal),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        if (isPaid) ...[
          // Tahap 4: Sewa Berjalan
          SizedBox(
            width: double.infinity,
            height: (48 * MediaQuery.textScalerOf(context).scale(1)).clamp(48, 96),
            child: ElevatedButton.icon(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => ChatSupportScreen(booking: booking),
                  ),
                );
              },
              icon: const Icon(Icons.support_agent_rounded, size: 19, color: Colors.white),
              label: const Text(
                'Chat dengan CS',
                style: AppTypography.cardTitle,
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primaryTeal,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                elevation: 0,
              ),
            ),
          ),
          if (booking.status != BookingStatus.mobilSiapDigunakan) ...[
            const SizedBox(height: 10),
            Center(
              child: TextButton.icon(
                onPressed: () => _showCancellationBottomSheet(context, booking),
                icon: const Icon(Icons.help_outline_rounded, size: 16, color: AppColors.textSecondary),
                label: const Text(
                  'Ajukan Pembatalan & Refund',
                  style: TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    color: AppColors.textSecondary,
                    decoration: TextDecoration.underline,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
            ),
          ],
        ] else if (isWaitingPayment) ...[
          // Tahap 3: Menunggu Pembayaran
          // Tombol Bayar Sekarang telah berada langsung di dalam kartu tagihan atas;
          // tombol Chat CS khusus pesanan disembunyikan sebelum pembayaran terverifikasi lunas (PAID).
          Center(
            child: TextButton(
              onPressed: () => _showCancellationBottomSheet(context, booking),
              child: const Text(
                'Batalkan Pengajuan Sewa Ini',
                style: TextStyle(
                  fontSize: AppTypography.sizeCaption,
                  color: Color(0xFFDC2626),
                  fontWeight: FontWeight.w600,
                  fontFamily: 'Inter',
                ),
              ),
            ),
          ),
        ] else ...[
          // Tahap 1 & 2: Permintaan Masuk / Menunggu Konfirmasi Tarif
          // Tombol Chat CS khusus pesanan disembunyikan sebelum pembayaran terverifikasi lunas (PAID).
          Center(
            child: TextButton(
              onPressed: () => _showCancellationBottomSheet(context, booking),
              child: const Text(
                'Batalkan Pengajuan Sewa Ini',
                style: TextStyle(
                  fontSize: AppTypography.sizeCaption,
                  color: Color(0xFFDC2626),
                  fontWeight: FontWeight.w600,
                  fontFamily: 'Inter',
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  String _formatRupiah(int number) {
    return number.toString().replaceAllMapped(
      RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'),
      (Match m) => '${m[1]}.',
    );
  }
}

class _CancellationBottomSheetContent extends StatefulWidget {
  final BookingModel booking;
  final bool isPaid;
  final bool isUnverifiedPayment;
  final int penaltyAmount;
  final int refundAmount;
  final String namaAkun;
  final String Function(int) formatRupiah;
  final Future<void> Function(
    BuildContext sheetContext,
    String reason,
    RefundAccountDraft draftRekening,
  ) onConfirm;

  const _CancellationBottomSheetContent({
    required this.booking,
    required this.isPaid,
    required this.isUnverifiedPayment,
    required this.penaltyAmount,
    required this.refundAmount,
    required this.namaAkun,
    required this.formatRupiah,
    required this.onConfirm,
  });

  @override
  State<_CancellationBottomSheetContent> createState() =>
      _CancellationBottomSheetContentState();
}

class _CancellationBottomSheetContentState
    extends State<_CancellationBottomSheetContent> {
  static const List<String> _reasonOptions = [
    'Perubahan rencana atau jadwal perjalanan',
    'Salah memilih tanggal, jam, atau lokasi sewa',
    'Ingin mengganti unit mobil atau model sewa',
    'Menemukan alternatif transportasi lain',
    'Alasan lainnya',
  ];

  String _selectedReason = _reasonOptions.first;
  final TextEditingController _customReasonController = TextEditingController();
  RefundAccountDraft _draftRekening = const RefundAccountDraft(
    bankName: '',
    accountNumber: '',
    accountHolderName: '',
  );

  @override
  void dispose() {
    _customReasonController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isOtherSelected = _selectedReason == 'Alasan lainnya';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.isPaid) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.surfaceLight,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppColors.borderSubtle),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(
                      Icons.info_outline,
                      size: 16,
                      color: AppColors.primaryTeal,
                    ),
                    SizedBox(width: 6),
                    Text(
                      'Ketentuan Pengembalian Dana',
                      style: TextStyle(
                        fontSize: AppTypography.sizeBody,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  widget.isUnverifiedPayment
                      ? 'Bukti pembayaran Anda masih menunggu verifikasi admin. Pengembalian dana akan diproses setelah dana masuk dikonfirmasi, dipotong biaya pembatalan Rp 50.000.'
                      : 'Pengembalian dana dipotong biaya pembatalan tetap sebesar Rp 50.000 dari total pembayaran yang masuk.',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    color: AppColors.textSecondary,
                    fontFamily: 'Inter',
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Total Pembayaran:',
                      style: TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        color: AppColors.textSecondary,
                        fontFamily: 'Inter',
                      ),
                    ),
                    Text(
                      'Rp ${widget.formatRupiah(widget.booking.totalCost)}',
                      style: AppTypography.captionStrong,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Biaya Pembatalan:',
                      style: TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        color: AppColors.statusDangerFg,
                        fontFamily: 'Inter',
                      ),
                    ),
                    Text(
                      '-Rp ${widget.formatRupiah(widget.penaltyAmount)}',
                      style: const TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        fontWeight: FontWeight.w600,
                        color: AppColors.statusDangerFg,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Divider(height: 1, color: AppColors.borderSubtle),
                const SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(
                        widget.isUnverifiedPayment
                            ? 'Estimasi Dana Dikembalikan:'
                            : 'Dana Dikembalikan:',
                        style: TextStyle(
                          fontSize: AppTypography.sizeBody,
                          fontWeight: FontWeight.w700,
                          color: widget.isUnverifiedPayment
                              ? AppColors.statusWarningFg
                              : AppColors.statusSuccessFg,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                    Text(
                      'Rp ${widget.formatRupiah(widget.refundAmount)}',
                      style: TextStyle(
                        fontSize: AppTypography.sizeBodyLarge,
                        fontWeight: FontWeight.w800,
                        color: widget.isUnverifiedPayment
                            ? AppColors.statusWarningFg
                            : AppColors.statusSuccessFg,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          RefundAccountForm(
            initialHolderName: widget.namaAkun,
            onChanged: (draft) {
              setState(() => _draftRekening = draft);
            },
          ),
          const SizedBox(height: 16),
        ],
        if (!widget.isPaid) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppColors.borderSubtle),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline, size: 16, color: AppColors.textSecondary),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Armada akan dilepas kembali, sehingga Anda bisa mengajukan sewa lain. Batas sewa aktif Anda 2 mobil sekaligus. Tindakan ini tidak bisa dibatalkan.',
                    style: TextStyle(
                      fontSize: AppTypography.sizeCaption,
                      color: AppColors.textSecondary,
                      fontFamily: 'Inter',
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
        const Text(
          'Pilih Alasan Pembatalan',
          style: TextStyle(
            fontSize: AppTypography.sizeBodyLarge,
            fontWeight: FontWeight.w700,
            color: AppColors.textPrimary,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 6),
        ..._reasonOptions.map((reason) {
          final isSelected = _selectedReason == reason;
          return InkWell(
            onTap: () {
              setState(() {
                _selectedReason = reason;
              });
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Container(
                    width: 18,
                    height: 18,
                    margin: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: isSelected
                            ? AppColors.primaryNavy
                            : AppColors.textSecondary.withValues(alpha: 0.5),
                        width: 2,
                      ),
                    ),
                    child: isSelected
                        ? Center(
                            child: Container(
                              width: 9,
                              height: 9,
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppColors.primaryNavy,
                              ),
                            ),
                          )
                        : null,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      reason,
                      style: TextStyle(
                        fontSize: AppTypography.sizeBody,
                        fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                        color: isSelected
                            ? AppColors.textPrimary
                            : AppColors.textSecondary,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }),
        if (isOtherSelected) ...[
          const SizedBox(height: 6),
          TextFormField(
            controller: _customReasonController,
            maxLength: 300,
            maxLines: 2,
            decoration: InputDecoration(
              hintText: 'Tuliskan alasan spesifik pembatalan Anda...',
              hintStyle: const TextStyle(
                fontSize: AppTypography.sizeCaption,
                color: AppColors.textSecondary,
              ),
              contentPadding: const EdgeInsets.all(12),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
        ],
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () => Navigator.pop(context),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(44),
                  foregroundColor: AppColors.textPrimary,
                  side: const BorderSide(color: AppColors.borderSubtle),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: const Text(
                  'Tetap Lanjutkan',
                  style: AppTypography.bodyStrong,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ElevatedButton(
                onPressed: () {
                  final customText = _customReasonController.text.trim();
                  final finalReason =
                      isOtherSelected && customText.isNotEmpty
                          ? customText
                          : _selectedReason;

                  if (widget.isPaid) {
                    final galat = validasiRefundAccount(_draftRekening);
                    if (galat != null) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(galat),
                          backgroundColor: const Color(0xFFDC2626),
                        ),
                      );
                      return;
                    }
                  }

                  widget.onConfirm(context, finalReason, _draftRekening);
                },
                style: ElevatedButton.styleFrom(
                  minimumSize: const Size.fromHeight(44),
                  backgroundColor: const Color(0xFFDC2626),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  elevation: 0,
                ),
                child: Text(
                  widget.isPaid ? 'Konfirmasi Refund' : 'Ya, Batalkan',
                  style: AppTypography.bodyBold,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Modal lembar pembayaran dinamis dengan integrasi Dynamic QRIS (EMVCo),
/// rincian tarif apa adanya dari server, countdown timer kedaluwarsa, tombol cek status otomatis,
/// dan ketahanan offline saat server backend tidak dapat dijangkau.
class OnlinePaymentSheetModal extends StatefulWidget {
  final BookingModel booking;
  final ValueChanged<PaymentModel>? onPaymentUpdated;

  const OnlinePaymentSheetModal({
    super.key,
    required this.booking,
    this.onPaymentUpdated,
  });

  @override
  State<OnlinePaymentSheetModal> createState() => _OnlinePaymentSheetModalState();
}

class _OnlinePaymentSheetModalState extends State<OnlinePaymentSheetModal>
    with WidgetsBindingObserver {
  static const int _maxProofBytes = 5 * 1024 * 1024;
  static final Uint8List _sampleProofBytes = Uint8List.fromList(const <int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
    0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
    0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
    0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
  ]);

  int _selectedTab = 0; // 0: QRIS Dinamis, 1: Transfer Bank
  String _selectedBank = 'Bank BRI';
  bool _isCheckingStatus = false;
  bool _isLoadingPayment = true;
  bool _isInitPaymentInFlight = false;
  bool _isCreatingPayment = false;
  String? _paymentLoadError;

  PaymentModel? _payment;
  Timer? _countdownTimer;

  /// Batas waktu pembayaran, **hanya** dari server.
  ///
  /// Sebelumnya diisi `DateTime.now() + 12 jam` secara lokal, padahal server
  /// menetapkan 2 jam. Akibatnya hitungan mundur tidak pernah mencerminkan
  /// tagihan sebenarnya dan ikut ter-reset setiap widget dibuat ulang.
  DateTime? _expiresAt;
  bool _wasExpired = false;
  late final ValueNotifier<String> _countdownLabel = ValueNotifier<String>(
    _formatCountdown(),
  );

  late int _baseAmount;
  late int _totalAmount;
  String _qrisPayload = '';
  String? _uploadedProofMediaId;
  String? _uploadedProofKey;

  ApiClient? _sharedApiClient() {
    try {
      return Provider.of<ApiClient>(context, listen: false);
    } catch (_) {
      return null;
    }
  }

  late final PaymentApiService _apiService = PaymentApiService(
    _sharedApiClient(),
  );
  final TextEditingController _senderNameController = TextEditingController();
  String? _proofFileName;
  XFile? _proofFile;
  Uint8List? _proofBytes;
  /// Ukuran berkas sebenarnya; dipakai menampilkan "… KB" tanpa mengarang angka.
  int? _proofSizeBytes;
  bool _isSubmittingProof = false;
  bool _isProofUploaded = false;
  String? _proofFeedbackMessage;
  bool _proofFeedbackIsError = false;

  @override
  void initState() {
    super.initState();
    _baseAmount = widget.booking.totalCost;
    _totalAmount = _baseAmount;

    WidgetsBinding.instance.addObserver(this);
    _startCountdown();
    _initPayment();
  }

  /// Ticker terisolasi lewat ValueNotifier supaya QR code dan seluruh sheet
  /// tidak perlu dibangun ulang setiap detik.
  void _startCountdown() {
    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final label = _formatCountdown();
      if (label != _countdownLabel.value) {
        _countdownLabel.value = label;
      }
      final expiresAt = _expiresAt;
      final expiredNow =
          expiresAt != null && expiresAt.isBefore(DateTime.now());
      if (expiredNow != _wasExpired) {
        _wasExpired = expiredNow;
        setState(() {});
      }
    });
  }

  /* Saat aplikasi kembali ke depan, sisa waktu diambil ulang dari server. Timer
     lokal saja tidak cukup: perangkat bisa tidur lebih lama daripada sisa waktu
     yang tersimpan di memori. */
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startCountdown();
      _initPayment();
    } else {
      _countdownTimer?.cancel();
    }
  }

  String _resolveQrisPayload(PaymentModel active) {
    final serverPayload = active.qrisPayload?.trim() ?? '';
    if (serverPayload.isNotEmpty) {
      final extracted = PaymentModel.extractQrisAmount(serverPayload);
      if (active.totalAmount > 0 && extracted != active.totalAmount) {
        return PaymentModel.generateDynamicQris(active.totalAmount, serverPayload);
      }
      return serverPayload;
    }
    if (active.method == PaymentMethod.qris && active.totalAmount > 0) {
      return PaymentModel.generateDynamicQris(active.totalAmount);
    }
    return '';
  }

  void _terapkanPayment(PaymentModel active) {
    _payment = active;
    _baseAmount = active.baseAmount;
    _totalAmount = active.totalAmount;
    _expiresAt = active.expiresAt;
    _wasExpired = _expiresAt != null && _expiresAt!.isBefore(DateTime.now());
    _countdownLabel.value = _formatCountdown();
    _qrisPayload = _resolveQrisPayload(active);
    if (active.isFailed) {
      _isProofUploaded = false;
    } else if (active.isPendingVerification) {
      _isProofUploaded = true;
    }
    if (_senderNameController.text.isEmpty &&
        active.senderAccount != null &&
        active.senderAccount!.isNotEmpty) {
      _senderNameController.text = active.senderAccount!;
    }
    if (active.method == PaymentMethod.bankTransfer) {
      _selectedTab = 1;
      if (active.bankName != null && active.bankName!.isNotEmpty) {
        _selectedBank = active.bankName!;
      }
    }
    _paymentLoadError = null;
  }

  Future<void> _initPayment() async {
    if (_isInitPaymentInFlight) return;
    _isInitPaymentInFlight = true;
    if (_payment == null && mounted) {
      setState(() {
        _isLoadingPayment = true;
        _paymentLoadError = null;
      });
    }

    try {
      final payment = await _apiService.getPaymentByBooking(widget.booking.id);
      if (!mounted) return;

      if (payment != null) {
        setState(() {
          _terapkanPayment(payment);
          _isLoadingPayment = false;
        });

        if (payment.isPaid) {
          await _handlePaymentSuccess(payment);
        }
        widget.onPaymentUpdated?.call(payment);
      } else {
        setState(() {
          _payment = null;
          _qrisPayload = '';
          _expiresAt = null;
          _wasExpired = false;
          _countdownLabel.value = _formatCountdown();
          _paymentLoadError = null;
          _isLoadingPayment = false;
        });
      }
    } on SocketException {
      if (mounted) {
        setState(() {
          _isLoadingPayment = false;
          _paymentLoadError =
              'Tidak dapat terhubung ke server. Periksa koneksi internet Anda lalu muat ulang.';
        });
      }
    } on TimeoutException {
      if (mounted) {
        setState(() {
          _isLoadingPayment = false;
          _paymentLoadError =
              'Waktu tunggu habis saat mengambil data pembayaran dari server.';
        });
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _isLoadingPayment = false;
          _paymentLoadError = e.message;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoadingPayment = false;
          _paymentLoadError = PesanGalat.ramah(
            'Data pembayaran belum berhasil dimuat',
            galat: e,
          );
        });
      }
    } finally {
      _isInitPaymentInFlight = false;
    }
  }

  Future<PaymentModel> _buatTagihanSesuaiMetode(
    PaymentMethod method, {
    String? notes,
  }) async {
    PaymentModel created;
    try {
      created = await _apiService.createPayment(
        bookingId: widget.booking.id,
        method: method,
        notes: notes,
      );
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        final existing = await _apiService.getPaymentByBooking(widget.booking.id);
        if (existing == null) rethrow;
        created = existing;
      } else {
        rethrow;
      }
    }

    if (mounted) {
      setState(() {
        _terapkanPayment(created);
        _isLoadingPayment = false;
      });
      widget.onPaymentUpdated?.call(created);
      if (created.isPaid) {
        await _handlePaymentSuccess(created);
      }
    }
    return created;
  }

  Future<void> _buatTagihanQris() async {
    if (_isCreatingPayment) return;
    setState(() {
      _isCreatingPayment = true;
      _paymentLoadError = null;
    });
    try {
      await _buatTagihanSesuaiMetode(PaymentMethod.qris);
    } on SocketException {
      if (mounted) {
        setState(() {
          _paymentLoadError =
              'Tidak dapat terhubung ke server untuk membuat kode QRIS.';
        });
      }
    } on TimeoutException {
      if (mounted) {
        setState(() {
          _paymentLoadError = 'Permintaan kode QRIS ke server melebihi batas waktu.';
        });
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _paymentLoadError = e.message;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _paymentLoadError = PesanGalat.ramah(
            'Gagal membuat kode QRIS dari server',
            galat: e,
          );
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _isCreatingPayment = false;
        });
      }
    }
  }

  Future<void> _checkPaymentStatus() async {
    if (_isCheckingStatus) return;
    setState(() {
      _isCheckingStatus = true;
    });

    try {
      // 1. Sinkronisasi status booking dari backend (apabila admin klik "Serahkan Armada" di dashboard atau konfirmasi manual)
      final bookingController = context.read<BookingController>();
      final hasBookingUpdated = await bookingController.refreshActiveBookingStatus(widget.booking.id);
      if (!mounted) return;

      if (hasBookingUpdated) {
        final active = bookingController.bookingHistory.firstWhere(
          (b) => b.id == widget.booking.id,
          orElse: () => bookingController.activeBooking ?? widget.booking,
        );
        if (active.status == BookingStatus.mobilSiapDigunakan ||
            active.status == BookingStatus.selesai ||
            active.status == BookingStatus.pembayaranSelesai) {
          Navigator.pop(context); // Tutup payment modal sheet
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF16A34A),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              content: Text(
                'Armada ${active.vehicle.name} telah diserahkan oleh admin! Masa sewa berjalan aktif.',
                style: const TextStyle(fontFamily: 'Inter', color: Colors.white),
              ),
            ),
          );
          return;
        }
      }

      // 2. Periksa mutasi pembayaran online di tabel payment
      final payment = await _apiService.getPaymentByBooking(widget.booking.id);
      if (!mounted) return;

      if (payment != null) {
        setState(() {
          _terapkanPayment(payment);
          _isLoadingPayment = false;
        });
        widget.onPaymentUpdated?.call(payment);

        if (payment.isPaid) {
          await _handlePaymentSuccess(payment);
          return;
        }

        if (payment.isFailed) {
          setState(() {
            _isProofUploaded = false;
          });
          final reason = payment.rejectionReason;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFFDC2626),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              content: Text(
                reason != null
                    ? 'Bukti pembayaran ditolak: $reason'
                    : 'Bukti pembayaran ditolak admin. Silakan unggah ulang.',
                style: AppTypography.bodyStrong,
              ),
            ),
          );
          return;
        }

        if (payment.isPendingVerification) {
          setState(() {
            _isProofUploaded = true;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFFD97706),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              content: const Text(
                'Bukti transfer dalam antrean verifikasi staf operasional.',
                style: AppTypography.bodyStrong,
              ),
            ),
          );
          return;
        }
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: AppColors.primaryNavy,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          content: Text(
            'Pembayaran belum terdeteksi. Silakan transfer nominal pas Rp ${_formatRupiah(_totalAmount)}.',
            style: const TextStyle(fontFamily: 'Inter', fontSize: AppTypography.sizeBody),
          ),
        ),
      );
    } on SocketException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFDC2626),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: const Text(
              'Tidak dapat terhubung ke server backend (Offline). Periksa koneksi internet Anda.',
              style: TextStyle(fontFamily: 'Inter'),
            ),
          ),
        );
      }
    } on TimeoutException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFDC2626),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: const Text(
              'Koneksi waktu habis (Timeout). Silakan coba lagi beberapa saat.',
              style: TextStyle(fontFamily: 'Inter'),
            ),
          ),
        );
      }
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: Text(
              e.message,
              style: const TextStyle(fontFamily: 'Inter'),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: Text(
              PesanGalat.ramah('Pemeriksaan status belum berhasil', galat: e),
              style: const TextStyle(fontFamily: 'Inter'),
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isCheckingStatus = false;
        });
      }
    }
  }

  Future<void> _handlePaymentSuccess(PaymentModel payment) async {
    if (!mounted) return;
    final controller = context.read<BookingController>();
    final messenger = ScaffoldMessenger.of(context);
    Navigator.pop(context);
    await controller.markPaymentPaid(
      bookingId: widget.booking.id,
      paymentMethod: payment.method == PaymentMethod.qris
          ? PaymentMethodType.qrisOtomatis
          : PaymentMethodType.virtualAccount,
      referenceCode: payment.id,
      paidAt: payment.verifiedAt,
    );
    messenger.showSnackBar(
      SnackBar(
        backgroundColor: const Color(0xFF16A34A),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        content: Text(
          'Pembayaran Rp ${_formatRupiah(payment.totalAmount)} berhasil diverifikasi!',
          style: AppTypography.bodyStrong,
        ),
      ),
    );
  }

  String _formatCountdown() {
    final expiresAt = _expiresAt;
    // Belum ada tagihan dari server: jangan menebak sisa waktu.
    if (expiresAt == null) return 'Menunggu tagihan';

    final diff = expiresAt.difference(DateTime.now());
    if (diff.isNegative) return 'Waktu Habis';
    final hours = diff.inHours.toString().padLeft(2, '0');
    final minutes = (diff.inMinutes % 60).toString().padLeft(2, '0');
    final seconds = (diff.inSeconds % 60).toString().padLeft(2, '0');
    if (diff.inHours > 0) {
      return '$hours:$minutes:$seconds';
    }
    return '$minutes:$seconds';
  }

  String _formatRupiah(int number) {
    return number.toString().replaceAllMapped(
      RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'),
      (Match m) => '${m[1]}.',
    );
  }

  Future<void> _submitPaymentProof() async {
    if (_isSubmittingProof) return;
    final isQris = _selectedTab == 0;
    if (_proofFile == null && _proofBytes == null) {
      final pesan = isQris
          ? 'Silakan lampirkan screenshot bukti pembayaran QRIS terlebih dahulu.'
          : 'Silakan lampirkan foto struk transfer terlebih dahulu.';
      setState(() {
        _proofFeedbackMessage = pesan;
        _proofFeedbackIsError = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(pesan),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      );
      return;
    }

    final senderName = _senderNameController.text.trim();
    if (senderName.isEmpty) {
      final pesan = isQris
          ? 'Silakan isi nama pemilik akun e-wallet / m-banking pengirim.'
          : 'Silakan isi nama pemilik rekening pengirim.';
      setState(() {
        _proofFeedbackMessage = pesan;
        _proofFeedbackIsError = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(pesan),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      );
      return;
    }

    final bookingController = context.read<BookingController>();

    setState(() {
      _isSubmittingProof = true;
      _proofFeedbackMessage = null;
      _proofFeedbackIsError = false;
    });

    try {
      PaymentModel? currentPayment = _payment;
      currentPayment ??= await _buatTagihanSesuaiMetode(
        isQris ? PaymentMethod.qris : PaymentMethod.bankTransfer,
        notes: isQris
            ? 'Pembayaran QRIS Dinamis oleh $senderName'
            : 'Transfer via $_selectedBank oleh $senderName',
      );
      if (currentPayment.isPaid) {
        if (mounted) {
          setState(() => _isSubmittingProof = false);
        }
        return;
      }

      final uploadFile = _proofFile ??
          XFile.fromData(
            _proofBytes!,
            name: _proofFileName ?? 'bukti_pembayaran.jpg',
          );
      final proofKey = '${uploadFile.name}|${_proofSizeBytes ?? 0}';
      String mediaId;
      if (_uploadedProofMediaId != null && _uploadedProofKey == proofKey) {
        mediaId = _uploadedProofMediaId!;
      } else {
        mediaId = await _apiService.uploadPaymentProofMedia(uploadFile);
        _uploadedProofMediaId = mediaId;
        _uploadedProofKey = proofKey;
      }

      final updatedPayment = await _apiService.uploadPaymentProof(
        paymentId: currentPayment.id,
        proofMediaId: mediaId,
        senderAccount: senderName,
        bankName: isQris ? 'QRIS Dinamis' : _selectedBank,
      );

      _uploadedProofMediaId = null;
      _uploadedProofKey = null;

      await bookingController.markPaymentPendingVerification(
        bookingId: widget.booking.id,
        paymentMethod: isQris
            ? PaymentMethodType.qrisOtomatis
            : PaymentMethodType.virtualAccount,
        referenceCode: updatedPayment.id,
      );

      if (mounted) {
        final pesanSukses = isQris
            ? 'Screenshot pembayaran QRIS berhasil dikirim. Menunggu verifikasi admin operasional.'
            : 'Bukti transfer berhasil dikirim. Menunggu verifikasi admin operasional.';
        setState(() {
          _terapkanPayment(updatedPayment);
          _isProofUploaded = true;
          _isSubmittingProof = false;
          _proofFeedbackMessage = pesanSukses;
          _proofFeedbackIsError = false;
        });
        widget.onPaymentUpdated?.call(updatedPayment);

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: AppColors.primaryNavy,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: Text(
              pesanSukses,
              style: const TextStyle(fontFamily: 'Inter'),
            ),
          ),
        );
      }
    } on SocketException {
      if (mounted) {
        const pesanGagal =
            'Tidak dapat terhubung ke server. Periksa koneksi internet Anda lalu coba kirim ulang bukti pembayaran.';
        setState(() {
          _isProofUploaded = false;
          _isSubmittingProof = false;
          _proofFeedbackMessage = pesanGagal;
          _proofFeedbackIsError = true;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFDC2626),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: const Text(
              pesanGagal,
              style: TextStyle(fontFamily: 'Inter'),
            ),
          ),
        );
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _isSubmittingProof = false;
          _proofFeedbackMessage = e.message;
          _proofFeedbackIsError = true;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: Text(e.message, style: const TextStyle(fontFamily: 'Inter')),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        final pesanGalat = PesanGalat.ramah('Bukti pembayaran gagal dikirim', galat: e);
        setState(() {
          _isSubmittingProof = false;
          _proofFeedbackMessage = pesanGalat;
          _proofFeedbackIsError = true;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            content: Text(pesanGalat, style: const TextStyle(fontFamily: 'Inter')),
          ),
        );
      }
    }
  }

  final ImagePicker _paymentImagePicker = ImagePicker();

  Future<void> _pickPaymentProof(bool isQris) async {
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      setState(() {
        _proofFileName = isQris ? 'screenshot_qris_sample.jpg' : 'struk_transfer_sample.jpg';
        _proofFile = null;
        _proofBytes = _sampleProofBytes;
        _proofSizeBytes = 245 * 1024;
      });
      return;
    }

    final ImageSource? source = await showModalBottomSheet<ImageSource>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      backgroundColor: AppColors.cardWhite,
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isQris ? 'Unggah Bukti Pembayaran QRIS' : 'Unggah Struk Transfer Bank',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeBodyLarge,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Lampirkan screenshot atau foto struk yang menampilkan nominal dan tanggal jelas.',
                  style: TextStyle(
                    fontSize: AppTypography.sizeCaption,
                    color: AppColors.textSecondary,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 16),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.tealLight,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.camera_alt_outlined, color: AppColors.primaryTeal),
                  ),
                  title: const Text(
                    'Ambil Foto Kamera',
                    style: TextStyle(fontWeight: FontWeight.w600, fontFamily: 'Inter'),
                  ),
                  onTap: () => Navigator.pop(ctx, ImageSource.camera),
                ),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.surfaceLight,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.photo_library_outlined, color: AppColors.primaryNavy),
                  ),
                  title: const Text(
                    'Pilih dari Galeri HP',
                    style: TextStyle(fontWeight: FontWeight.w600, fontFamily: 'Inter'),
                  ),
                  onTap: () => Navigator.pop(ctx, ImageSource.gallery),
                ),
              ],
            ),
          ),
        );
      },
    );

    if (source == null) return;

    final hasilIzin = await _cekIzinSumberGambar(source);
    if (!mounted) return;
    if (hasilIzin != null) {
      setState(() {
        _proofFeedbackMessage = hasilIzin.$1;
        _proofFeedbackIsError = true;
      });
      _tampilkanSnackBarErrorMedia(
        context,
        hasilIzin.$1,
        bukaPengaturan: hasilIzin.$2,
      );
      return;
    }

    try {
      final XFile? file = await _paymentImagePicker.pickImage(
        source: source,
        maxWidth: 1280,
        maxHeight: 1280,
        imageQuality: 75,
      );

      if (file == null) return;

      final bytes = await file.readAsBytes();
      if (!mounted) return;
      if (bytes.length > _maxProofBytes) {
        const pesan = 'Ukuran gambar melebihi batas 5 MB. Pilih foto lain yang lebih kecil.';
        setState(() {
          _proofFeedbackMessage = pesan;
          _proofFeedbackIsError = true;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text(pesan),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            backgroundColor: const Color(0xFFDC2626),
          ),
        );
        return;
      }

      final pesanDipilih = isQris
          ? 'Screenshot pembayaran QRIS siap dikirim.'
          : 'Foto struk transfer $_selectedBank siap dikirim.';
      setState(() {
        _proofFileName = file.name;
        _proofFile = file;
        _proofBytes = bytes;
        _proofSizeBytes = bytes.length;
        _uploadedProofMediaId = null;
        _uploadedProofKey = null;
        _proofFeedbackMessage = pesanDipilih;
        _proofFeedbackIsError = false;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(pesanDipilih),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      final (pesanGalat, bukaPengaturan) = _pesanErrorPilihGambar(e);
      setState(() {
        _proofFeedbackMessage = pesanGalat;
        _proofFeedbackIsError = true;
      });
      _tampilkanSnackBarErrorMedia(
        context,
        pesanGalat,
        bukaPengaturan: bukaPengaturan,
      );
    }
  }

  String _getAccountNumber(String bank) {
    switch (bank) {
      case 'Bank BRI':
        return '0087 01 002345 53 1';
      case 'Bank BCA':
        return '8801 2026 0043 18';
      case 'Bank Mandiri':
        return '8950 2026 0043 18';
      case 'Bank BNI':
        return '9880 2026 0043 18';
      default:
        return '0087 01 002345 53 1';
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _countdownTimer?.cancel();
    _countdownLabel.dispose();
    _senderNameController.dispose();

    /* Bukti pembayaran dibuang dari memori bersama layar agar salinan gambar
       bukti transfer tidak tertahan lebih lama di memori. */
    _proofFile = null;
    _proofBytes = null;
    _proofFileName = null;

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final expiresAt = _expiresAt;
    final isExpired = expiresAt != null && expiresAt.isBefore(DateTime.now());

    return Container(
      width: double.infinity,
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: SafeArea(
        top: false,
        child: AnimatedPadding(
          // Padding bawah ikut menyesuaikan tinggi papan ketik supaya tombol
          // kirim tidak tertutup saat kolom nama pengirim sedang diisi.
          duration: const Duration(milliseconds: 150),
          padding: EdgeInsets.only(
            left: 20,
            right: 20,
            top: 12,
            bottom: 16 + MediaQuery.of(context).viewInsets.bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildSheetDragHandleRow(),
              const SizedBox(height: 8),

              // Judul + status/waktu di baris atas. Nominal sengaja tidak diulang
              // di bawah: satu angka (di kartu Total Tagihan) lebih jelas daripada
              // tiga tempat berbeda yang menampilkan nominal sama.
              _buildSheetHeadline(isExpired),
              const SizedBox(height: 14),

              // Badan sheet digulir sendiri; judul dan tombol kirim tetap diam
              // sehingga pelanggan tidak perlu menggulir untuk menemukan aksi.
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildAmountCard(),
            const SizedBox(height: 14),

            if (isExpired) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF2F2),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFECACA)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.error_outline, color: Color(0xFFDC2626), size: 20),
                    SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Batas waktu pembayaran berakhir. Muat ulang status pesanan untuk melihat tagihan terbaru.',
                        style: TextStyle(
                          fontSize: AppTypography.sizeCaption,
                          color: Color(0xFF991B1B),
                          fontWeight: FontWeight.w600,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
            ],

            // Pemilih metode. "Dinamis" adalah istilah teknis QRIS, bukan sesuatu
            // yang perlu dibaca penyewa.
            Container(
              height: (44 * MediaQuery.textScalerOf(context).scale(1)).clamp(44, 88),
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  _buildTabItem(0, 'QRIS'),
                  _buildTabItem(1, 'Transfer Bank'),
                ],
              ),
            ),
            const SizedBox(height: 16),

                      // Hanya dua metode yang bisa dipilih pelanggan.
                      if (_selectedTab == 0) ...[
                        _buildQrisContent(isExpired: isExpired),
                      ] else ...[
                        _buildBankTransferContent(isExpired: isExpired),
                      ],
                    ],
                  ),
                ),
              ),

              if (_proofFeedbackMessage != null) ...[
                const SizedBox(height: 10),
                _buildProofFeedbackBanner(),
              ],

              // Tombol kirim di luar area gulir supaya selalu terlihat tanpa
              // harus menggulir ke dasar sheet.
              if (!_isProofUploaded) ...[
                const SizedBox(height: 12),
                _buildSubmitProofButton(isExpired: isExpired),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// Gagang seret di tengah dan tombol tutup di kanan.
  ///
  /// Sebelumnya sheet ini tidak punya kontrol tutup sama sekali: gerakan seret
  /// ke bawah dikonsumsi area gulir, sehingga satu-satunya jalan keluar adalah
  /// tombol back sistem.
  Widget _buildSheetDragHandleRow() {
    return SizedBox(
      height: 48,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: AppColors.borderSubtle,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: IconButton(
              onPressed: () => Navigator.of(context).pop(),
              tooltip: 'Tutup',
              icon: const Icon(Icons.close_rounded, size: 20),
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  /// Judul, nomor reservasi, lalu penanda status di baris sendiri.
  ///
  /// Sengaja ditumpuk vertikal, bukan satu baris dengan penanda status: pada
  /// layar sempit penanda butuh hampir seluruh lebar, sehingga judul tinggal
  /// beberapa piksel dan melipat menjadi belasan baris.
  Widget _buildSheetHeadline(bool isExpired) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Pembayaran Pemesanan',
          style: TextStyle(
            fontSize: AppTypography.sizeHeading,
            fontWeight: FontWeight.w800,
            color: AppColors.textPrimary,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 2),
        Text(
          labelKodeReservasi(widget.booking.id),
          style: const TextStyle(
            fontSize: AppTypography.sizeCaption,
            color: AppColors.textSecondary,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: _buildHeaderStatusChip(isExpired),
        ),
      ],
    );
  }

  Widget _buildProofFeedbackBanner() {
    final pesan = _proofFeedbackMessage;
    if (pesan == null || pesan.isEmpty) return const SizedBox.shrink();
    final isError = _proofFeedbackIsError;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: isError ? const Color(0xFFFEF2F2) : const Color(0xFFECFDF5),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isError ? const Color(0xFFFECACA) : const Color(0xFFA7F3D0),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isError ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
            size: 16,
            color: isError ? const Color(0xFFB91C1C) : const Color(0xFF047857),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              pesan,
              style: TextStyle(
                fontSize: AppTypography.sizeCaption,
                fontWeight: FontWeight.w600,
                color: isError ? const Color(0xFFB91C1C) : const Color(0xFF047857),
                fontFamily: 'Inter',
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Tombol kirim bukti bayar. Hanya hidup saat nama pengirim dan berkas sudah
  /// lengkap, supaya pelanggan tidak baru tahu kekurangannya setelah menekan.
  Widget _buildSubmitProofButton({required bool isExpired}) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _senderNameController,
      builder: (context, senderValue, _) {
        final formComplete =
            _proofFileName != null && senderValue.text.trim().isNotEmpty;
        return SizedBox(
          width: double.infinity,
          height: (46 * MediaQuery.textScalerOf(context).scale(1)).clamp(46, 92),
          child: ElevatedButton(
            onPressed: (_isSubmittingProof || isExpired || !formComplete)
                ? null
                : _submitPaymentProof,
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.primaryNavy,
              foregroundColor: Colors.white,
              disabledBackgroundColor: const Color(0xFFCBD5E1),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              elevation: 0,
            ),
            child: _isSubmittingProof
                ? const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      ),
                      SizedBox(width: 8),
                      Text('Mengirim bukti…', style: TextStyle(fontSize: AppTypography.sizeBody)),
                    ],
                  )
                : Text(
                    isExpired ? 'Batas waktu berakhir' : 'Kirim Bukti Pembayaran',
                    style: const TextStyle(
                      fontSize: AppTypography.sizeBody,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'Inter',
                    ),
                  ),
          ),
        );
      },
    );
  }

  /// Penanda waktu/status di kanan judul.
  Widget _buildHeaderStatusChip(bool isExpired) {
    final isWaitingVerification = _isProofUploaded ||
        _payment?.status == PaymentStatus.pendingVerification ||
        _payment?.status == PaymentStatus.paid;
    final isRejected = !_isProofUploaded && _payment?.isFailed == true;

    final Color background;
    final Color foreground;
    final Color border;
    final IconData icon;
    final String? staticLabel;

    if (isWaitingVerification) {
      background = const Color(0xFFF0FDF4);
      foreground = const Color(0xFF15803D);
      border = const Color(0xFFBBF7D0);
      icon = Icons.verified_outlined;
      staticLabel = 'Menunggu verifikasi';
    } else if (isRejected) {
      background = const Color(0xFFFEF2F2);
      foreground = const Color(0xFFDC2626);
      border = const Color(0xFFFECACA);
      icon = Icons.error_outline_rounded;
      staticLabel = 'Bukti Ditolak';
    } else if (isExpired) {
      background = const Color(0xFFFEF2F2);
      foreground = const Color(0xFFDC2626);
      border = const Color(0xFFFECACA);
      icon = Icons.schedule;
      staticLabel = 'Kedaluwarsa';
    } else {
      background = const Color(0xFFFFFBEB);
      foreground = const Color(0xFFB45309);
      border = const Color(0xFFFDE68A);
      icon = Icons.schedule;
      staticLabel = null;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: foreground),
          const SizedBox(width: 4),
          if (staticLabel != null)
            Text(
              staticLabel,
              style: TextStyle(
                fontSize: AppTypography.sizeCaption,
                fontWeight: FontWeight.w700,
                color: foreground,
                fontFamily: 'Inter',
              ),
            )
          else
            ValueListenableBuilder<String>(
              valueListenable: _countdownLabel,
              builder: (_, label, _) => Text(
                label,
                style: TextStyle(
                  fontSize: AppTypography.sizeCaption,
                  fontWeight: FontWeight.w700,
                  color: foreground,
                  fontFamily: 'Inter',
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Satu-satunya tempat nominal tagihan ditampilkan.
  Widget _buildAmountCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 14, 10, 14),
      decoration: BoxDecoration(
        color: AppColors.primaryNavy,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'TOTAL TAGIHAN',
                  style: TextStyle(
                    fontSize: AppTypography.sizeMicro,
                    letterSpacing: 0.6,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF94A3B8),
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Rp ${_formatRupiah(_totalAmount)}',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeMetric,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                    fontFamily: 'Inter',
                    letterSpacing: -0.5,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Tanpa biaya tambahan. Transfer sesuai nominal ini.',
                  style: TextStyle(
                    fontSize: AppTypography.sizeTiny,
                    color: Color(0xFFCBD5E1),
                    fontFamily: 'Inter',
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Salin nominal',
            onPressed: () {
              Clipboard.setData(ClipboardData(text: _totalAmount.toString()));
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text('Nominal Rp ${_formatRupiah(_totalAmount)} disalin.'),
                  behavior: SnackBarBehavior.floating,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
              );
            },
            icon: const Icon(Icons.copy_rounded, size: 18),
            color: Colors.white,
            style: IconButton.styleFrom(
              backgroundColor: Colors.white.withValues(alpha: 0.12),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTabItem(int index, String label) {
    final isSelected = _selectedTab == index;
    return Expanded(
      child: InkWell(
        onTap: () {
          setState(() {
            _selectedTab = index;
          });
        },
        borderRadius: BorderRadius.circular(8),
        child: Container(
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: isSelected ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            boxShadow: isSelected
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.05),
                      blurRadius: 4,
                      offset: const Offset(0, 1),
                    ),
                  ]
                : null,
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: AppTypography.sizeCaption,
              fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
              color: isSelected ? AppColors.primaryNavy : AppColors.textSecondary,
              fontFamily: 'Inter',
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildQrisContent({bool isExpired = false}) {
    final Widget qrisBody;
    if (_isLoadingPayment || _isCreatingPayment) {
      qrisBody = const Padding(
        padding: EdgeInsets.symmetric(vertical: 32),
        child: Column(
          children: [
            CircularProgressIndicator(strokeWidth: 2.5, color: AppColors.primaryNavy),
            SizedBox(height: 12),
            Text(
              'Memuat kode QRIS dari server...',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppTypography.sizeCaption,
                color: AppColors.textSecondary,
                fontFamily: 'Inter',
              ),
            ),
          ],
        ),
      );
    } else if (_paymentLoadError != null) {
      qrisBody = Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(
          children: [
            const Icon(Icons.cloud_off_rounded, size: 36, color: Color(0xFFDC2626)),
            const SizedBox(height: 8),
            Text(
              _paymentLoadError!,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: AppTypography.sizeCaption,
                color: AppColors.textSecondary,
                fontFamily: 'Inter',
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _initPayment,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Coba Lagi'),
            ),
          ],
        ),
      );
    } else if (_qrisPayload.isNotEmpty) {
      qrisBody = Column(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: RepaintBoundary(
              child: QrImageView(
                data: _qrisPayload,
                version: QrVersions.auto,
                size: 190.0,
                backgroundColor: Colors.white,
                eyeStyle: const QrEyeStyle(
                  eyeShape: QrEyeShape.square,
                  color: AppColors.primaryNavy,
                ),
                dataModuleStyle: const QrDataModuleStyle(
                  dataModuleShape: QrDataModuleShape.square,
                  color: AppColors.primaryNavy,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'Pindai dengan m-banking atau e-wallet apa pun',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: AppTypography.sizeTiny,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
              fontFamily: 'Inter',
            ),
          ),
          const SizedBox(height: 2),
          const Text(
            'Nominal sudah tercantum di dalam kode QR. Tidak perlu mengetik ulang.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: AppTypography.sizeMicro,
              color: AppColors.textMuted,
              fontFamily: 'Inter',
              height: 1.3,
            ),
          ),
        ],
      );
    } else if (_payment?.method == PaymentMethod.bankTransfer) {
      qrisBody = Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(
          children: [
            const Icon(Icons.account_balance_rounded, size: 32, color: AppColors.primaryNavy),
            const SizedBox(height: 8),
            const Text(
              'Tagihan ini dibuat dengan metode Transfer Bank. Silakan lanjutkan pada tab Transfer Bank.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppTypography.sizeCaption,
                color: AppColors.textSecondary,
                fontFamily: 'Inter',
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () => setState(() => _selectedTab = 1),
              child: const Text('Buka Transfer Bank'),
            ),
          ],
        ),
      );
    } else {
      qrisBody = Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(
          children: [
            const Icon(Icons.qr_code_2_rounded, size: 42, color: AppColors.primaryNavy),
            const SizedBox(height: 8),
            const Text(
              'Kode QRIS resmi dibuat dari server sesuai nominal tagihan Anda.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppTypography.sizeCaption,
                color: AppColors.textSecondary,
                fontFamily: 'Inter',
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            ElevatedButton.icon(
              onPressed: _buatTagihanQris,
              icon: const Icon(Icons.qr_code_rounded, size: 18),
              label: const Text('Buat Kode QRIS'),
            ),
          ],
        ),
      );
    }

    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFFE2E8F0)),
          ),
          child: qrisBody,
        ),
        const SizedBox(height: 16),
        _buildPaymentProofUploadSection(),
      ],
    );
  }

  Widget _buildBankTransferContent({bool isExpired = false}) {
    final accountNumber = _getAccountNumber(_selectedBank);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Pilih Bank Tujuan Transfer',
          style: AppTypography.bodyBold,
        ),
        const SizedBox(height: 8),
        Row(
          children: ['Bank BRI', 'Bank BCA', 'Bank Mandiri', 'Bank BNI'].map((bank) {
            final isBankSelected = _selectedBank == bank;
            return Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: InkWell(
                  onTap: () {
                    setState(() {
                      _selectedBank = bank;
                    });
                  },
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: isBankSelected ? AppColors.primaryNavy : const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: isBankSelected ? AppColors.primaryNavy : AppColors.borderSubtle,
                      ),
                    ),
                    child: Text(
                      bank.replaceFirst('Bank ', ''),
                      style: TextStyle(
                        fontSize: AppTypography.sizeCaption,
                        fontWeight: FontWeight.w700,
                        color: isBankSelected ? Colors.white : AppColors.textPrimary,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 12),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFFF8FAFC),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.borderSubtle),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Nomor Rekening $_selectedBank Resmi',
                style: const TextStyle(
                  fontSize: AppTypography.sizeCaption,
                  color: AppColors.textSecondary,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(height: 4),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 4,
                children: [
                  Text(
                    accountNumber,
                    style: const TextStyle(
                      fontSize: AppTypography.sizeHeading,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary,
                      fontFamily: 'Inter',
                      letterSpacing: 0.5,
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: accountNumber.replaceAll(' ', '')));
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text('Nomor rekening $_selectedBank berhasil disalin.'),
                          behavior: SnackBarBehavior.floating,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                      );
                    },
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: const Text('Salin', style: TextStyle(fontSize: AppTypography.sizeBody, fontWeight: FontWeight.w700)),
                    style: TextButton.styleFrom(
                      foregroundColor: AppColors.accent,
                      minimumSize: const Size(0, 44),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'Atas Nama: CV Mobil Juragan Express Transport',
                style: TextStyle(
                  fontSize: AppTypography.sizeCaption,
                  color: AppColors.textSecondary,
                  fontFamily: 'Inter',
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        _buildPaymentProofUploadSection(),
      ],
    );
  }

  Widget _buildPaymentProofUploadSection() {
    final isQris = _selectedTab == 0;

    if (_isProofUploaded) {
      return _buildProofSubmittedCard(isQris);
    }

    final isRejected = _payment?.isFailed == true;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (isRejected) ...[
          _buildPaymentRejectedBanner(_payment!),
          const SizedBox(height: 14),
        ],
        Text(
          isRejected ? 'Unggah ulang bukti pembayaran' : 'Sudah melakukan pembayaran?',
          style: const TextStyle(
            fontSize: AppTypography.sizeBody,
            fontWeight: FontWeight.w700,
            color: AppColors.textPrimary,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 2),
        Text(
          isRejected
              ? 'Lampirkan foto atau screenshot bukti transfer yang baru agar admin dapat memverifikasi ulang.'
              : 'Unggah bukti agar admin dapat memverifikasi pembayaran Anda.',
          style: const TextStyle(
            fontSize: AppTypography.sizeCaption,
            color: AppColors.textSecondary,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _senderNameController,
          maxLength: 60,
          textCapitalization: TextCapitalization.words,
          style: const TextStyle(fontSize: AppTypography.sizeBody, fontFamily: 'Inter'),
          decoration: InputDecoration(
            labelText: 'Nama pengirim',
            counterText: '',
            hintText: isQris ? 'Sesuai nama di e-wallet' : 'Sesuai nama di rekening',
            prefixIcon: const Icon(Icons.person_outline_rounded, size: 18),
            labelStyle: const TextStyle(
              fontSize: AppTypography.sizeCaption,
              color: AppColors.textSecondary,
              fontFamily: 'Inter',
            ),
            hintStyle: const TextStyle(
              fontSize: AppTypography.sizeCaption,
              color: AppColors.textMuted,
              fontFamily: 'Inter',
            ),
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            filled: true,
            fillColor: AppColors.surfaceLight,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppRadius.control),
              borderSide: const BorderSide(color: AppColors.borderMedium),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppRadius.control),
              borderSide: const BorderSide(color: AppColors.borderMedium),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppRadius.control),
              borderSide: const BorderSide(color: AppColors.primaryNavy, width: 1.5),
            ),
          ),
        ),
        const SizedBox(height: 10),
        _buildProofPicker(isQris),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _senderNameController,
          builder: (_, senderValue, _) {
            final complete =
                _proofFileName != null && senderValue.text.trim().isNotEmpty;
            if (complete) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _proofFileName == null
                    ? 'Unggah bukti pembayaran untuk melanjutkan.'
                    : 'Isi nama pengirim untuk melanjutkan.',
                style: const TextStyle(
                  fontSize: AppTypography.sizeBody,
                  color: AppColors.textSecondary,
                  fontFamily: 'Inter',
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  /// Kotak pemilih berkas menggunakan UnifiedDocumentUploader agar seragam
  /// dengan seluruh unggahan dokumen lain di aplikasi.
  Widget _buildProofPicker(bool isQris) {
    final hasFile = _proofFileName != null;
    final sizeInfo = _proofSizeBytes != null
        ? '${_formatFileSize(_proofSizeBytes!)} · siap dikirim'
        : 'Siap dikirim';

    return UnifiedDocumentUploader(
      title: hasFile ? _proofFileName! : 'Unggah bukti pembayaran',
      subtitle: hasFile ? sizeInfo : 'Foto atau tangkapan layar · JPG/PNG · maks 5 MB',
      state: hasFile ? DocumentUploadState.previewSelected : DocumentUploadState.empty,
      icon: hasFile ? Icons.receipt_long_rounded : Icons.add_photo_alternate_outlined,
      previewBytes: hasFile ? _proofBytes : null,
      actionLabel: hasFile ? 'Ganti' : 'Unggah',
      onAction: () => _pickPaymentProof(isQris),
      onRemove: hasFile
          ? () {
              setState(() {
                _proofFileName = null;
                _proofFile = null;
                _proofBytes = null;
                _proofSizeBytes = null;
                _proofFeedbackMessage = null;
                _proofFeedbackIsError = false;
              });
            }
          : null,
    );
  }

  String _formatFileSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1).replaceAll('.', ',')} MB';
    }
    return '${(bytes / 1024).round()} KB';
  }

  /// Peringatan penolakan bukti pembayaran oleh admin agar pelanggan segera unggah ulang.
  Widget _buildPaymentRejectedBanner(PaymentModel payment) {
    final reason = payment.rejectionReason;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF2F2),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFFECACA)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.error_outline_rounded, size: 18, color: Color(0xFFDC2626)),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Bukti pembayaran sebelumnya ditolak',
                  style: TextStyle(
                    fontSize: AppTypography.sizeBody,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF991B1B),
                    fontFamily: 'Inter',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            reason != null
                ? 'Alasan penolakan: $reason'
                : 'Admin operasional menolak bukti sebelumnya. Pastikan nominal transfer dan foto bukti terlihat jelas.',
            style: const TextStyle(
              fontSize: AppTypography.sizeCaption,
              color: Color(0xFF7F1D1D),
              fontFamily: 'Inter',
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  /// Keadaan setelah bukti terkirim: tidak ada tombol kirim ulang yang besar,
  /// hanya penjelasan dan jalan keluar bila salah unggah.
  Widget _buildProofSubmittedCard(bool isQris) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF0FDF4),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFBBF7D0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.mark_email_read_outlined, size: 18, color: Color(0xFF15803D)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isQris ? 'Bukti pembayaran QRIS terkirim' : 'Bukti transfer terkirim',
                  style: const TextStyle(
                    fontSize: AppTypography.sizeBody,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF14532D),
                    fontFamily: 'Inter',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'Admin operasional memeriksa bukti secara manual. Status pesanan berubah otomatis setelah disetujui.',
            style: TextStyle(
              fontSize: AppTypography.sizeCaption,
              color: Color(0xFF166534),
              fontFamily: 'Inter',
              height: 1.35,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              TextButton.icon(
                onPressed: _isCheckingStatus ? null : _checkPaymentStatus,
                icon: _isCheckingStatus
                    ? const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF15803D)),
                      )
                    : const Icon(Icons.refresh_rounded, size: 16),
                label: const Text(
                  'Perbarui status',
                  style: TextStyle(fontSize: AppTypography.sizeCaption, fontWeight: FontWeight.w700),
                ),
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFF15803D),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
              const SizedBox(width: 8),
              TextButton.icon(
                onPressed: () {
                  setState(() {
                    _isProofUploaded = false;
                    _proofFileName = null;
                    _proofFile = null;
                    _proofBytes = null;
                    _proofSizeBytes = null;
                  });
                },
                icon: const Icon(Icons.swap_horiz_rounded, size: 16),
                label: const Text(
                  'Ganti bukti',
                  style: TextStyle(fontSize: AppTypography.sizeCaption, fontWeight: FontWeight.w600),
                ),
                style: TextButton.styleFrom(
                  foregroundColor: AppColors.textSecondary,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

}
