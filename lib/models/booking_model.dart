import 'dart:convert';

import 'package:drift/drift.dart' show Value;

import '../core/config/app_config_store.dart';
import '../core/util/rental_duration.dart';
import '../data/local/database/app_database.dart';
import 'vehicle_model.dart';

/// Status siklus tahapan pesanan rental (Sesuai alur Figma Frame 07 + Tahap Menunggu Pembayaran)
enum BookingStatus {
  permintaanDiterima, // Tahap 1 Figma: Permintaan diterima
  pemeriksaanArmada, // Tahap 2 Figma: Pemeriksaan armada (jadwal & unit terkonfirmasi)
  menungguTarifFinal, // Tahap 3 Figma: Konfirmasi tarif final (sedang dihitung admin)
  menungguPembayaran, // Tahap Tambahan: Menunggu Pembayaran (tarif final terbit)
  pembayaranSelesai, // Pembayaran sewa tervalidasi
  verifikasiKantor, // Verifikasi dokumen fisik KTP & SIM A di kantor saat serah terima
  mobilSiapDigunakan, // Tahap 4 Figma: Mobil siap digunakan (kunci diserahkan di lokasi)
  selesai, // Riwayat sewa selesai & unit kembali
  dibatalkan, // Dibatalkan oleh pelanggan atau sistem
}

/// Jenis metode pembayaran yang dipilih oleh pelanggan
enum PaymentMethodType {
  belumDipilih,
  qrisOtomatis,
  virtualAccount,
}

/// Model item penyesuaian biaya / surcharge / deposit / diskon yang diinput dinamis oleh admin dari dashboard website
class BookingFeeAdjustment {
  final String title;
  final int
  amount; // Nilai rupiah (+ untuk surcharge/deposit, - untuk potongan)
  final String? note; // Keterangan opsional misal "Refundable", "Promo perdana"

  const BookingFeeAdjustment({
    required this.title,
    required this.amount,
    this.note,
  });

  bool get isDeduction => amount < 0;

  Map<String, dynamic> toJson() => {
    'title': title,
    'amount': amount,
    if (note != null) 'note': note,
  };

  factory BookingFeeAdjustment.fromJson(Map<String, dynamic> json) {
    /* Dua bentuk diterima: bentuk lama `{title, amount, note}` dan bentuk baris
       penyesuaian backend `{deskripsi, nominal, arah, justifikasi}`. `nominal`
       selalu positif; arahnya ada di `arah`. */
    final arah = json['arah']?.toString();
    final nominalMentah = json['nominal'] ?? json['amount'];
    final nominal = (nominalMentah is num)
        ? nominalMentah.round()
        : num.tryParse(nominalMentah?.toString().trim() ?? '0')?.round() ?? 0;

    return BookingFeeAdjustment(
      title: json['deskripsi']?.toString() ?? json['title']?.toString() ?? '',
      amount: arah == 'KURANG' ? -nominal : nominal,
      note: json['justifikasi']?.toString() ?? json['note']?.toString(),
    );
  }
}

/// Entitas data staf pengemudi tetap MobilJuragan
class DriverAssignment {
  final String driverName;
  final String staffId;
  final String phoneNumber;
  final String operationalRole;

  const DriverAssignment({
    required this.driverName,
    required this.staffId,
    required this.phoneNumber,
    this.operationalRole = 'Staf Pengemudi Tetap MobilJuragan Merauke',
  });

  Map<String, dynamic> toJson() => {
    'driverName': driverName,
    'staffId': staffId,
    'phoneNumber': phoneNumber,
    'operationalRole': operationalRole,
  };

  factory DriverAssignment.fromJson(Map<String, dynamic> json) {
    return DriverAssignment(
      driverName: json['driverName']?.toString() ?? '',
      staffId: json['staffId']?.toString() ?? '',
      phoneNumber: json['phoneNumber']?.toString() ?? '',
      operationalRole:
          json['operationalRole']?.toString() ??
          'Staf Pengemudi Tetap MobilJuragan Merauke',
    );
  }
}

/// Entitas data pemesanan rental mobil pelanggan
class BookingModel {
  final String id;
  final VehicleModel vehicle;
  final DateTime startDate;
  final String startTime;
  final int durationDays;
  final bool withDriver;
  final String pickupLocation;
  final double? pickupLatitude;
  final double? pickupLongitude;
  final DriverAssignment? assignedDriver;
  final String? note;
  final BookingStatus status;
  final DateTime createdAt;
  final int dailyRate;

  /* Tarif final yang ditetapkan admin di portal, dibaca dari server.
     Null berarti admin belum menetapkan tarif, jadi yang ditampilkan hanya
     estimasi. Sebelumnya nilai ini tidak pernah dibaca sama sekali. */
  final int? quotedAmount;
  /* Total yang dikunci server saat admin menetapkan tarif: subtotal katalog
     ditambah seluruh penyesuaian yang masih berlaku. Null selama tarif belum
     ditetapkan. Angka inilah yang ditagihkan, bukan `quotedAmount` mentah. */
  final int? finalAmount;
  final int serviceFee;
  final String paymentBank;
  final String paymentAccountNumber;
  final List<BookingFeeAdjustment> adminAdjustments;
  final bool isFinalTariffConfirmed;
  final String? cancellationReason;
  final DateTime? cancelledAt;
  final int? cancellationRefundAmount;
  final String? cancellationBank;
  final String? cancellationAccountNumber;
  final String? cancellationAccountName;

  /* Status pengembalian dana dari server: MENUNGGU / DIPROSES / SELESAI.
     Null berarti pembatalan ini tidak memunculkan baris pengembalian dana. */
  final String? refundStatus;
  final String? refundProofUrl;
  final bool danaTerverifikasi;
  final String? cancelledBy;
  final bool isRejectedByAdmin;
  final PaymentMethodType? _paymentMethodType;
  final DateTime? paidAt;
  final String? paymentReference;
  final String? documentStatus;
  final String? documentRejectionReason;
  final DocumentDeadline? documentDeadline;
  final String? paymentStatus;

  /// Menandai bahwa baris Drift asal pesanan ini gagal dibaca sebagian.
  ///
  /// Kolom JSON (penyesuaian biaya, data pengemudi, atau data pembatalan) bisa
  /// rusak karena penulisan yang terputus. Saat itu terjadi, model ini tetap
  /// dibentuk dari kolom lain supaya pesanan masih bisa dilihat, tetapi isi
  /// mentahnya tidak boleh ditulis ulang: menimpanya dengan data kosong berarti
  /// menghapus satu-satunya salinan yang tersisa.
  final bool rawCorrupted;

  PaymentMethodType get paymentMethodType =>
      _paymentMethodType ?? PaymentMethodType.belumDipilih;

  bool get isDocumentRejected => documentStatus == 'REJECTED';
  bool get isPaymentRejected =>
      paymentStatus == 'FAILED' || paymentStatus == 'REJECTED';

  const BookingModel({
    required this.id,
    required this.vehicle,
    required this.startDate,
    required this.startTime,
    required this.durationDays,
    required this.withDriver,
    required this.pickupLocation,
    this.pickupLatitude,
    this.pickupLongitude,
    this.assignedDriver,
    this.note,
    required this.status,
    required this.createdAt,
    required this.dailyRate,
    this.serviceFee = 0,
    this.quotedAmount,
    this.finalAmount,
    this.paymentBank = 'Bank BRI Merauke',
    this.paymentAccountNumber = '0087-01-002345-53-1',
    this.adminAdjustments = const [],
    this.isFinalTariffConfirmed = false,
    this.cancellationReason,
    this.cancelledAt,
    this.cancellationRefundAmount,
    this.cancellationBank,
    this.cancellationAccountNumber,
    this.cancellationAccountName,
    this.refundStatus,
    this.refundProofUrl,
    this.danaTerverifikasi = true,
    this.cancelledBy,
    this.isRejectedByAdmin = false,
    PaymentMethodType? paymentMethodType = PaymentMethodType.belumDipilih,
    this.paidAt,
    this.paymentReference,
    this.documentStatus,
    this.documentRejectionReason,
    this.documentDeadline,
    this.paymentStatus,
    this.rawCorrupted = false,
  }) : _paymentMethodType = paymentMethodType ?? PaymentMethodType.belumDipilih;

  /// Pemetaan status dari respons backend Prisma ke BookingStatus aplikasi mobile
  static BookingStatus mapBackendStatus(
    String backendStatus,
    String? tariffStatus, [
    String? paymentStatus,
  ]) {
    switch (backendStatus.toUpperCase()) {
      case 'CREATED':
        return BookingStatus.permintaanDiterima;
      case 'PENDING_CONFIRMATION':
        return BookingStatus.menungguTarifFinal;
      case 'CONFIRMED':
        if (paymentStatus?.toUpperCase() == 'PAID') {
          return BookingStatus.pembayaranSelesai;
        }
        return BookingStatus.menungguPembayaran;
      case 'IN_PROGRESS':
        return BookingStatus.mobilSiapDigunakan;
      case 'COMPLETED':
        return BookingStatus.selesai;
      case 'CANCELLED':
      case 'REJECTED':
        return BookingStatus.dibatalkan;
      default:
        if (tariffStatus == 'CONFIRMED') {
          if (paymentStatus?.toUpperCase() == 'PAID') {
            return BookingStatus.pembayaranSelesai;
          }
          return BookingStatus.menungguPembayaran;
        }
        return BookingStatus.menungguTarifFinal;
    }
  }

  /// Konversi dari entitas tabel Drift (Booking) ke domain BookingModel
  ///
  /// Kegagalan membaca salah satu kolom JSON tidak lagi dilewati diam-diam.
  /// Model yang dihasilkan membawa [rawCorrupted] bernilai benar, sehingga
  /// [BookingRepository.saveBooking] tahu bahwa kolom mentahnya tidak boleh
  /// ditimpa dengan data kosong hasil pembacaan yang gagal.
  factory BookingModel.fromDrift(Booking entry, VehicleModel vehicle) {
    var rusak = false;

    BookingStatus parseStatus(String statusStr) {
      for (final s in BookingStatus.values) {
        if (s.name == statusStr) return s;
      }
      return BookingStatus.permintaanDiterima;
    }

    DriverAssignment? assignedDriver;
    if (entry.driverJson != null && entry.driverJson!.isNotEmpty) {
      try {
        final decoded = jsonDecode(entry.driverJson!) as Map<String, dynamic>;
        final parsed = DriverAssignment.fromJson(decoded);
        if (parsed.driverName.isNotEmpty) {
          assignedDriver = parsed;
        }
      } catch (_) {
        rusak = true;
      }
    }

    List<BookingFeeAdjustment> adjustments = [];
    if (entry.adminAdjustmentsJson != null &&
        entry.adminAdjustmentsJson!.isNotEmpty) {
      try {
        final decoded = jsonDecode(entry.adminAdjustmentsJson!) as List;
        adjustments = decoded
            .map(
              (e) => BookingFeeAdjustment.fromJson(
                Map<String, dynamic>.from(e as Map),
              ),
            )
            .toList();
      } catch (_) {
        rusak = true;
      }
    } else if (entry.isFinalTariffConfirmed) {
      adjustments = [];
    }

    String? cancelReason;
    DateTime? cancelledAt;
    int? refundNominal;
    String? refundBank;
    String? refundAccountNumber;
    String? refundAccountName;
    String? refundState;
    String? refundProofUrl;
    bool danaTerverifikasi = true;
    String? cancelledBy;
    bool isRejectedByAdmin = false;
    String? savedPaymentStatus;
    String? savedDocumentStatus;
    String? savedDocumentRejectionReason;

    if (entry.cancellationJson != null &&
        entry.cancellationJson!.isNotEmpty) {
      try {
        final decoded =
            jsonDecode(entry.cancellationJson!) as Map<String, dynamic>;
        cancelReason = decoded['reason']?.toString();
        cancelledAt = DateTime.tryParse(
          decoded['cancelledAt']?.toString() ?? '',
        )?.toLocal();
        refundNominal = decoded['refundNominal'] is num
            ? (decoded['refundNominal'] as num).round()
            : num.tryParse('${decoded['refundNominal'] ?? ''}'.trim())?.round();
        refundBank = decoded['bank']?.toString();
        refundAccountNumber = decoded['accountNumber']?.toString();
        refundAccountName = decoded['accountName']?.toString();
        refundState = decoded['refundStatus']?.toString();
        refundProofUrl = decoded['refundProofUrl']?.toString();
        if (decoded.containsKey('danaTerverifikasi')) {
          danaTerverifikasi = decoded['danaTerverifikasi'] == true;
        }
        cancelledBy = decoded['cancelledBy']?.toString();
        isRejectedByAdmin = decoded['isRejectedByAdmin'] == true;
        savedPaymentStatus = decoded['paymentStatus']?.toString();
        savedDocumentStatus = decoded['documentStatus']?.toString();
        savedDocumentRejectionReason = decoded['documentRejectionReason']?.toString();
      } catch (_) {
        rusak = true;
      }
    }

    return BookingModel(
      id: entry.id,
      vehicle: vehicle,
      startDate: DateTime.fromMillisecondsSinceEpoch(entry.startDate),
      startTime: entry.startTime,
      durationDays: entry.durationDays,
      withDriver: entry.withDriver,
      pickupLocation: entry.pickupLocation,
      pickupLatitude: entry.pickupLatitude,
      pickupLongitude: entry.pickupLongitude,
      assignedDriver: assignedDriver,
      note: entry.customerNote,
      status: parseStatus(entry.status),
      createdAt: DateTime.fromMillisecondsSinceEpoch(entry.createdAt),
      dailyRate: entry.dailyRate,
      serviceFee: entry.serviceFee,
      quotedAmount: entry.quotedAmount,
      finalAmount: entry.finalAmount,
      paymentBank: entry.paymentBank,
      paymentAccountNumber: entry.paymentAccountNumber,
      adminAdjustments: adjustments,
      isFinalTariffConfirmed: entry.isFinalTariffConfirmed,
      cancellationReason: cancelReason,
      cancelledAt: cancelledAt,
      cancellationRefundAmount: refundNominal,
      cancellationBank: refundBank,
      cancellationAccountNumber: refundAccountNumber,
      cancellationAccountName: refundAccountName,
      refundStatus: refundState,
      refundProofUrl: refundProofUrl,
      danaTerverifikasi: danaTerverifikasi,
      cancelledBy: cancelledBy,
      isRejectedByAdmin: isRejectedByAdmin,
      paymentStatus: savedPaymentStatus,
      documentStatus: savedDocumentStatus,
      documentRejectionReason: savedDocumentRejectionReason,
      rawCorrupted: rusak,
    );
  }

  /// Konversi ke Drift BookingsCompanion
  BookingsCompanion toCompanion({int? lastFetchedMillis}) {
    final nowMillis =
        lastFetchedMillis ?? DateTime.now().toUtc().millisecondsSinceEpoch;
    final adjustmentsJson = adminAdjustments.isNotEmpty
        ? jsonEncode(adminAdjustments.map((a) => a.toJson()).toList())
        : null;
    final driverDataJson = assignedDriver != null
        ? jsonEncode(assignedDriver!.toJson())
        : null;

    final cancellationData = <String, dynamic>{
      if (cancellationReason != null) 'reason': cancellationReason,
      if (cancelledAt != null)
        'cancelledAt': cancelledAt!.toUtc().toIso8601String(),
      if (cancellationRefundAmount != null)
        'refundNominal': cancellationRefundAmount,
      if (cancellationBank != null) 'bank': cancellationBank,
      if (cancellationAccountNumber != null)
        'accountNumber': cancellationAccountNumber,
      if (cancellationAccountName != null)
        'accountName': cancellationAccountName,
      if (refundStatus != null) 'refundStatus': refundStatus,
      if (refundProofUrl != null) 'refundProofUrl': refundProofUrl,
      if (!danaTerverifikasi) 'danaTerverifikasi': false,
      if (cancelledBy != null) 'cancelledBy': cancelledBy,
      if (isRejectedByAdmin) 'isRejectedByAdmin': true,
      if (paymentStatus != null) 'paymentStatus': paymentStatus,
      if (documentStatus != null) 'documentStatus': documentStatus,
      if (documentRejectionReason != null)
        'documentRejectionReason': documentRejectionReason,
    };
    final cancellationDataJson = cancellationData.isEmpty
        ? null
        : jsonEncode(cancellationData);

    return BookingsCompanion(
      id: Value(id),
      vehicleId: Value(vehicle.id),
      startDate: Value(startDate.millisecondsSinceEpoch),
      startTime: Value(startTime),
      durationDays: Value(durationDays),
      withDriver: Value(withDriver),
      pickupLocation: Value(pickupLocation),
      pickupLatitude: Value(pickupLatitude),
      pickupLongitude: Value(pickupLongitude),
      customerNote: Value(note),
      status: Value(status.name),
      dailyRate: Value(dailyRate),
      serviceFee: Value(serviceFee),
      quotedAmount: Value(quotedAmount),
      finalAmount: Value(finalAmount),
      paymentBank: Value(paymentBank),
      paymentAccountNumber: Value(paymentAccountNumber),
      isFinalTariffConfirmed: Value(isFinalTariffConfirmed),
      adminAdjustmentsJson: Value(adjustmentsJson),
      driverJson: Value(driverDataJson),
      cancellationJson: Value(cancellationDataJson),
      createdAt: Value(createdAt.millisecondsSinceEpoch),
      lastFetched: Value(nowMillis),
    );
  }

  /// Factory untuk mengonversi data JSON resmi dari REST API backend
  factory BookingModel.fromJson(
    Map<String, dynamic> json,
    VehicleModel vehicle,
  ) {
    final rawId =
        json['bookingCode']?.toString() ?? json['id']?.toString() ?? '';
    final rawStart = DateTime.tryParse(json['startDateTime']?.toString() ?? '');
    final start = rawStart != null ? keWaktuWit(rawStart) : sekarangWit();
    final rawEnd = DateTime.tryParse(json['endDateTime']?.toString() ?? '');
    final end =
        rawEnd != null ? keWaktuWit(rawEnd) : start.add(const Duration(days: 1));
    final duration = hitungHariSewa(start, end);
    final withDriver = json['rentalType'] == 'WITH_DRIVER';

    final rawStatus = json['status']?.toString() ?? 'CREATED';
    final tariffStatus = json['tariffStatus']?.toString();
    final payObj = json['payment'];
    final String? payStatusFromJson = payObj is Map
        ? payObj['status']?.toString()
        : null;
    final mappedStatus = mapBackendStatus(
      rawStatus,
      tariffStatus,
      payStatusFromJson,
    );

    int? parseNominal(dynamic nilai) {
      if (nilai == null) return null;
      if (nilai is num) return nilai.round();
      return num.tryParse(nilai.toString().trim())?.round();
    }

    final quotedInt = parseNominal(json['quotedAmount']);
    final finalInt = parseNominal(json['finalAmount']);

    final isTariffConfirmed =
        tariffStatus == 'CONFIRMED' ||
        (quotedInt != null && quotedInt > 0) ||
        rawStatus == 'CONFIRMED';

    /* Sumber penyesuaian biaya adalah `lineItems` dari backend. Kunci lama
       `surcharges` tidak pernah dikirim server, sehingga daftar ini selalu
       kosong dan total di aplikasi tidak pernah ikut diskon/biaya tambahan. */
    final List<BookingFeeAdjustment> adjustments = [];
    final sumberPenyesuaian = json['lineItems'] ?? json['surcharges'];
    if (sumberPenyesuaian is List) {
      for (final s in sumberPenyesuaian) {
        if (s is Map) {
          adjustments.add(
            BookingFeeAdjustment.fromJson(Map<String, dynamic>.from(s)),
          );
        }
      }
    }

    DriverAssignment? assignedDriver;
    if (json['driver'] is Map) {
      final d = Map<String, dynamic>.from(json['driver'] as Map);
      final fullName = d['fullName']?.toString().trim();
      if (fullName != null && fullName.isNotEmpty) {
        final phone = d['phoneNumber']?.toString().trim() ?? '';
        final staffId =
            d['externalId']?.toString() ?? d['id']?.toString() ?? '';
        final routeScope = d['routeScope']?.toString();
        final role = routeScope == 'LUAR_KOTA'
            ? 'Staf Pengemudi Rute Luar Kota Merauke'
            : 'Staf Pengemudi Area Merauke';
        assignedDriver = DriverAssignment(
          driverName: fullName,
          staffId: staffId,
          phoneNumber: phone,
          operationalRole: role,
        );
      }
    }

    final createdAt =
        DateTime.tryParse(json['createdAt']?.toString() ?? '')?.toLocal() ??
        DateTime.now();

    final doc = json['document'];
    final String? docStatus = doc is Map ? doc['status']?.toString() : null;
    final String? docRejectionReason = doc is Map
        ? doc['rejectionReason']?.toString()
        : null;
    final pay = json['payment'];
    final String? payStatus = pay is Map ? pay['status']?.toString() : null;

    /* Tenggat unggah dokumen dihitung server. Aplikasi hanya menampilkan apa
       yang dikirim: saat berjalan, saat dijeda menunggu pemeriksaan admin, atau
       tidak ada tenggat sama sekali. Menghitung sendiri di klien membuat jam
       perangkat yang salah ikut menentukan kapan pesanan batal. */
    final deadlineJson = json['deadline'];
    final DocumentDeadline? documentDeadline = deadlineJson is Map
        ? DocumentDeadline.fromJson(deadlineJson)
        : null;

    /* Pengembalian dana dicatat server. Sebelumnya bagian ini tidak dibaca sama
       sekali, sehingga setiap sinkronisasi ulang menghapus nominal refund dan
       alasan pembatalan dari kartu riwayat. Nominalnya tetap milik server:
       aplikasi tidak menghitung potongan sendiri. */
    final refundJson = json['refund'];
    final Map<String, dynamic>? refund = refundJson is Map
        ? Map<String, dynamic>.from(refundJson)
        : null;

    String? bersihkanAlasan(String? teks) {
      if (teks == null) return null;
      var hasil = teks.replaceFirst(
        RegExp(
          r'^(?:Dibatalkan(?:\s+oleh)?\s+(?:pemesan|pelanggan|admin|sistem)|Dibatalkan\s+otomatis(?:\s+oleh\s+sistem)?|Ditolak(?:\s+oleh)?\s+admin)\s*:\s*',
          caseSensitive: false,
        ),
        '',
      );
      hasil = hasil.split('Bukti transfer belum diverifikasi').first.trim();
      return hasil.isEmpty ? null : hasil;
    }

    final statusHistoryJson = json['statusHistory'];
    Map<String, dynamic>? latestHistory;
    if (statusHistoryJson is List && statusHistoryJson.isNotEmpty) {
      final first = statusHistoryJson.first;
      if (first is Map) {
        latestHistory = Map<String, dynamic>.from(first);
      }
    }

    final historyActor = latestHistory?['actor']?.toString().trim();
    final historyToStatus = latestHistory?['toStatus']?.toString().trim();
    final historyNote = latestHistory?['note']?.toString();
    final historyChangedAt = DateTime.tryParse(
      latestHistory?['changedAt']?.toString() ?? '',
    )?.toLocal();

    final refundNominal = parseNominal(refund?['nominal']);
    final refundDicatat =
        DateTime.tryParse(
          refund?['dicatatPada']?.toString() ?? '',
        )?.toLocal();

    final rawCancelledBy =
        refund?['dibatalkanOleh']?.toString().trim() ??
        (mappedStatus == BookingStatus.dibatalkan ? historyActor : null);
    final bool isRejectedByAdmin =
        rawStatus.toUpperCase() == 'REJECTED' ||
        historyToStatus?.toUpperCase() == 'REJECTED';
    final bool danaTerverifikasi = refund == null
        ? true
        : (refund['danaTerverifikasi'] == null
              ? (payStatus != 'PENDING_VERIFICATION' && payStatus != 'FAILED')
              : refund['danaTerverifikasi'] == true);

    return BookingModel(
      id: rawId,
      vehicle: vehicle,
      startDate: start,
      startTime:
          '${start.hour.toString().padLeft(2, '0')}.${start.minute.toString().padLeft(2, '0')} WIT',
      durationDays: duration > 0 ? duration : 1,
      withDriver: withDriver,
      pickupLocation:
          json['pickupLocation']?.toString() ?? 'Bandara Mopah Merauke',
      note: json['customerRequest']?.toString(),
      status: mappedStatus,
      createdAt: createdAt,
      dailyRate: vehicle.pricePerDay,
      serviceFee: 0,
      quotedAmount: quotedInt,
      finalAmount: finalInt,
      adminAdjustments: adjustments,
      isFinalTariffConfirmed: isTariffConfirmed,
      assignedDriver: assignedDriver,
      documentStatus: docStatus,
      documentRejectionReason: docRejectionReason,
      documentDeadline: documentDeadline,
      paymentStatus: payStatus,
      cancellationReason: bersihkanAlasan(
        refund?['alasan']?.toString() ?? historyNote,
      ),
      cancelledAt: refundDicatat ?? historyChangedAt,
      cancellationRefundAmount: refundNominal,
      cancellationBank: refund?['namaBank']?.toString(),
      cancellationAccountNumber: refund?['nomorRekening']?.toString(),
      cancellationAccountName: refund?['namaPemilik']?.toString(),
      refundStatus: refund?['status']?.toString(),
      refundProofUrl: refund?['buktiUrl']?.toString(),
      danaTerverifikasi: danaTerverifikasi,
      cancelledBy: rawCancelledBy?.isEmpty == true ? null : rawCancelledBy,
      isRejectedByAdmin: isRejectedByAdmin,
    );
  }

  /// Tanggal selesai masa sewa
  DateTime get endDate => startDate.add(Duration(days: durationDays));

  /// Subtotal sewa unit mobil
  int get vehicleSubtotal => dailyRate * durationDays;

  /// Subtotal biaya jasa pengemudi di Merauke.
  ///
  /// Tarif per hari dibaca dari backend (`GET /config`), bukan dikarang di
  /// aplikasi: kalau admin mengubah tarif, layar pelanggan harus ikut berubah
  /// supaya perkiraan di aplikasi sama dengan tagihan server.
  int get driverSubtotal =>
      withDriver ? (AppConfigStore.driverDailyRate * durationDays) : 0;

  /// Label mode sewa
  String get modeLabel => withDriver ? 'Dengan Sopir' : 'Lepas Kunci';

  /// Estimasi biaya dasar sebelum penyesuaian/surcharge admin
  int get baseEstimatedCost => vehicleSubtotal + driverSubtotal + serviceFee;

  /// Total akumulasi penyesuaian biaya dari admin dashboard
  int get adjustmentsTotal =>
      adminAdjustments.fold(0, (sum, item) => sum + item.amount);

  /// Apakah admin sudah menetapkan tarif final untuk pesanan ini.
  bool get tarifFinalAda => quotedAmount != null && quotedAmount! > 0;

  /// Total tarif resmi: angka yang dikunci server saat tarif ditetapkan
  /// (`finalAmount`) sudah mencakup seluruh penyesuaian, jadi dipakai apa
  /// adanya. Sebelum tarif ditetapkan, yang ditampilkan hanya estimasi.
  int get totalCost {
    if (finalAmount != null && finalAmount! > 0) {
      return finalAmount!;
    }
    if (tarifFinalAda) {
      return quotedAmount!;
    }
    return isFinalTariffConfirmed
        ? (baseEstimatedCost + adjustmentsTotal)
        : baseEstimatedCost;
  }

  /// Label tampilan status pesanan
  String get statusLabel {
    switch (status) {
      case BookingStatus.permintaanDiterima:
        return 'Permintaan Diterima';
      case BookingStatus.pemeriksaanArmada:
        return 'Pemeriksaan Armada';
      case BookingStatus.menungguTarifFinal:
        return 'Hitung Tarif Final';
      case BookingStatus.menungguPembayaran:
        return 'Menunggu Pembayaran';
      case BookingStatus.pembayaranSelesai:
        return 'Siap Serah Terima';
      case BookingStatus.verifikasiKantor:
        return 'Verifikasi Fisik Kantor';
      case BookingStatus.mobilSiapDigunakan:
        return 'Mobil Siap Digunakan';
      case BookingStatus.selesai:
        return 'Selesai';
      case BookingStatus.dibatalkan:
        return 'Dibatalkan';
    }
  }

  /// Keterangan ringkas posisi pesanan saat ini
  String get statusDescription {
    switch (status) {
      case BookingStatus.permintaanDiterima:
        return 'Pengajuan Anda telah masuk ke sistem operasional MobilJuragan Merauke.';
      case BookingStatus.pemeriksaanArmada:
        return 'Armada unit mobil siap dan jadwal penggunaan telah terkonfirmasi.';
      case BookingStatus.menungguTarifFinal:
        return 'Admin operasional sedang meninjau rute dan menghitung rincian tarif resmi (surcharge/diskon).';
      case BookingStatus.menungguPembayaran:
        return 'Rincian tarif resmi final telah diterbitkan. Silakan lakukan pembayaran ke Bank BRI Merauke.';
      case BookingStatus.pembayaranSelesai:
        return 'Pembayaran lunas. Silakan ambil unit di kantor / tunggu penjemputan sopir sesuai jadwal.';
      case BookingStatus.verifikasiKantor:
        return 'Verifikasi fisik KTP asli dan SIM A dilakukan langsung oleh staf kantor saat serah terima unit.';
      case BookingStatus.mobilSiapDigunakan:
        return 'Armada telah diserahterimakan dan kunci diserahkan di lokasi penjemputan.';
      case BookingStatus.selesai:
        return 'Masa sewa telah selesai dan unit telah dikembalikan ke garasi dengan baik.';
      case BookingStatus.dibatalkan:
        return 'Pengajuan sewa ini telah dibatalkan.';
    }
  }

  /// Apakah pesanan sudah lunas terverifikasi secara online atau otomatis
  bool get isPaidOnline =>
      status == BookingStatus.pembayaranSelesai ||
      status == BookingStatus.verifikasiKantor ||
      status == BookingStatus.mobilSiapDigunakan ||
      status == BookingStatus.selesai;

  /// Judul ringkas metode pembayaran
  String get paymentMethodTitle {
    switch (paymentMethodType) {
      case PaymentMethodType.qrisOtomatis:
        return 'QRIS (Otomatis)';
      case PaymentMethodType.virtualAccount:
        return 'Virtual Account Bank';
      case PaymentMethodType.belumDipilih:
        return 'Belum Dipilih';
    }
  }

  /// Badge status pelunasan resmi untuk E-Ticket
  String get paymentTicketBadge {
    if (isPaidOnline) {
      return 'LUNAS (TERVERIFIKASI OTOMATIS)';
    }
    return 'MENUNGGU PEMBAYARAN';
  }

  BookingModel copyWith({
    String? id,
    VehicleModel? vehicle,
    DateTime? startDate,
    String? startTime,
    int? durationDays,
    bool? withDriver,
    String? pickupLocation,
    double? pickupLatitude,
    double? pickupLongitude,
    DriverAssignment? assignedDriver,
    String? note,
    BookingStatus? status,
    DateTime? createdAt,
    int? dailyRate,
    int? quotedAmount,
    int? finalAmount,
    int? serviceFee,
    String? paymentBank,
    String? paymentAccountNumber,
    List<BookingFeeAdjustment>? adminAdjustments,
    bool? isFinalTariffConfirmed,
    String? cancellationReason,
    DateTime? cancelledAt,
    int? cancellationRefundAmount,
    String? cancellationBank,
    String? cancellationAccountNumber,
    String? cancellationAccountName,
    String? refundStatus,
    String? refundProofUrl,
    bool? danaTerverifikasi,
    String? cancelledBy,
    bool? isRejectedByAdmin,
    PaymentMethodType? paymentMethodType,
    DateTime? paidAt,
    String? paymentReference,
    String? documentStatus,
    String? documentRejectionReason,
    DocumentDeadline? documentDeadline,
    String? paymentStatus,
    bool? rawCorrupted,
  }) {
    return BookingModel(
      id: id ?? this.id,
      vehicle: vehicle ?? this.vehicle,
      startDate: startDate ?? this.startDate,
      startTime: startTime ?? this.startTime,
      durationDays: durationDays ?? this.durationDays,
      withDriver: withDriver ?? this.withDriver,
      pickupLocation: pickupLocation ?? this.pickupLocation,
      pickupLatitude: pickupLatitude ?? this.pickupLatitude,
      pickupLongitude: pickupLongitude ?? this.pickupLongitude,
      assignedDriver: assignedDriver ?? this.assignedDriver,
      note: note ?? this.note,
      status: status ?? this.status,
      createdAt: createdAt ?? this.createdAt,
      dailyRate: dailyRate ?? this.dailyRate,
      quotedAmount: quotedAmount ?? this.quotedAmount,
      finalAmount: finalAmount ?? this.finalAmount,
      serviceFee: serviceFee ?? this.serviceFee,
      paymentBank: paymentBank ?? this.paymentBank,
      paymentAccountNumber: paymentAccountNumber ?? this.paymentAccountNumber,
      adminAdjustments: adminAdjustments ?? this.adminAdjustments,
      isFinalTariffConfirmed:
          isFinalTariffConfirmed ?? this.isFinalTariffConfirmed,
      cancellationReason: cancellationReason ?? this.cancellationReason,
      cancelledAt: cancelledAt ?? this.cancelledAt,
      cancellationRefundAmount:
          cancellationRefundAmount ?? this.cancellationRefundAmount,
      cancellationBank: cancellationBank ?? this.cancellationBank,
      cancellationAccountNumber:
          cancellationAccountNumber ?? this.cancellationAccountNumber,
      cancellationAccountName:
          cancellationAccountName ?? this.cancellationAccountName,
      refundStatus: refundStatus ?? this.refundStatus,
      refundProofUrl: refundProofUrl ?? this.refundProofUrl,
      danaTerverifikasi: danaTerverifikasi ?? this.danaTerverifikasi,
      cancelledBy: cancelledBy ?? this.cancelledBy,
      isRejectedByAdmin: isRejectedByAdmin ?? this.isRejectedByAdmin,
      paymentMethodType: paymentMethodType ?? this.paymentMethodType,
      paidAt: paidAt ?? this.paidAt,
      paymentReference: paymentReference ?? this.paymentReference,
      documentStatus: documentStatus ?? this.documentStatus,
      documentRejectionReason:
          documentRejectionReason ?? this.documentRejectionReason,
      documentDeadline: documentDeadline ?? this.documentDeadline,
      paymentStatus: paymentStatus ?? this.paymentStatus,
      rawCorrupted: rawCorrupted ?? this.rawCorrupted,
    );
  }
}

/// Keadaan tenggat unggah dokumen menurut server.
///
/// Tiga keadaan, bukan satu angka: `berjalan` menghitung mundur, `dijeda`
/// berarti jam berhenti karena admin sedang memeriksa, dan `tidakAda` berarti
/// pesanan sudah lewat tahap dokumen. Menampilkan angka saat dijeda akan
/// menakut-nakuti pelanggan dengan hitungan yang sebenarnya tidak berjalan.
enum DocumentDeadlineState { berjalan, dijeda, tidakAda }

class DocumentDeadline {
  const DocumentDeadline({
    required this.state,
    this.deadlineAt,
    this.pausedReason,
    this.remainingMs,
  });

  final DocumentDeadlineState state;
  final DateTime? deadlineAt;
  final String? pausedReason;
  final int? remainingMs;

  bool get isRunning => state == DocumentDeadlineState.berjalan;
  bool get isPaused => state == DocumentDeadlineState.dijeda;

  /// Sisa waktu menurut server, bukan selisih jam perangkat.
  Duration? get remaining =>
      remainingMs == null ? null : Duration(milliseconds: remainingMs!);

  factory DocumentDeadline.fromJson(Map<dynamic, dynamic> json) {
    final rawState = json['state']?.toString().toUpperCase();
    final state = switch (rawState) {
      'RUNNING' => DocumentDeadlineState.berjalan,
      'PAUSED' => DocumentDeadlineState.dijeda,
      _ => DocumentDeadlineState.tidakAda,
    };

    return DocumentDeadline(
      state: state,
      deadlineAt: DateTime.tryParse(json['deadlineAt']?.toString() ?? '')?.toLocal(),
      pausedReason: json['pausedReason']?.toString(),
      remainingMs: json['remainingMs'] is num
          ? (json['remainingMs'] as num).toInt()
          : null,
    );
  }
}
