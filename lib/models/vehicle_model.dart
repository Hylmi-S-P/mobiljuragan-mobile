import 'package:drift/drift.dart';

import '../data/local/database/app_database.dart';
import '../data/local/database/daos/vehicle_dao.dart';
import '../core/constants/status_labels.dart';

/// Model data kendaraan untuk katalog dan detail rental MobilJuragan
class VehicleModel {
  final String id;
  final String name;
  final String plateNumber;
  final String category; // MPV, SUV, Pickup
  final String seatCapacity;
  final String transmission;
  final String bodyType;
  final String condition;
  final String availabilityTag;
  final bool isPopular;
  final int pricePerDay;
  final String imageUrl;
  final String? heroImageUrl;
  final String? detailImageUrl;
  final bool isFavorite;
  final int? lastFetched;
  final int? updatedAt;

  const VehicleModel({
    required this.id,
    required this.name,
    required this.plateNumber,
    required this.category,
    required this.seatCapacity,
    required this.transmission,
    required this.bodyType,
    required this.condition,
    required this.availabilityTag,
    this.isPopular = false,
    required this.pricePerDay,
    required this.imageUrl,
    this.heroImageUrl,
    this.detailImageUrl,
    this.isFavorite = false,
    this.lastFetched,
    this.updatedAt,
  });

  /// Status armada hasil pemetaan tag, dipakai semua layar lewat satu sumber.
  VehicleAvailability get availability =>
      classifyVehicleAvailability(availabilityTag);

  /// Penanda ketersediaan unit untuk reservasi baru
  bool get isAvailable => isVehicleRentable(availability);

  /// Penanda unit sedang terkunci karena dipakai pesanan aktif
  bool get isBooked => availability == VehicleAvailability.disewa;

  /// Penanda unit sedang dalam pemeriksaan pasca-sewa (maksimal 6 jam)
  bool get isInService => availability == VehicleAvailability.pemeriksaan;

  /// Konversi dari entitas tabel Drift (Vehicle) ke domain model VehicleModel
  ///
  /// [isFavorite] tidak lagi dibaca dari baris armada karena penanda favorit
  /// sudah dipindahkan ke tabel Favorites yang terikat pemilik. Nilainya
  /// diberikan oleh DAO lewat hasil join, sehingga akun lain di perangkat yang
  /// sama tidak ikut melihat favorit milik akun aktif.
  factory VehicleModel.fromDrift(
    Vehicle entry, {
    bool isFavorite = false,
  }) {
    return VehicleModel(
      id: entry.id,
      name: entry.name,
      plateNumber: entry.plateNumber,
      category: entry.category,
      seatCapacity: entry.seatCapacity,
      transmission: entry.transmission,
      bodyType: entry.bodyType,
      condition: entry.condition,
      availabilityTag: entry.availabilityTag,
      isPopular: entry.isPopular,
      pricePerDay: entry.pricePerDay,
      imageUrl: entry.imageUrl,
      heroImageUrl: entry.heroImageUrl,
      detailImageUrl: entry.detailImageUrl,
      isFavorite: isFavorite,
      lastFetched: entry.lastFetched,
      updatedAt: entry.updatedAt,
    );
  }

  /// Konversi dari baris gabungan armada dan penanda favorit milik pemilik.
  factory VehicleModel.fromDriftRow(VehicleWithFavorite row) {
    return VehicleModel.fromDrift(row.vehicle, isFavorite: row.isFavorite);
  }

  /// Konversi ke Drift VehiclesCompanion untuk penulisan ke database SQLite lokal
  VehiclesCompanion toCompanion({int? lastFetchedMillis}) {
    final nowMillis =
        lastFetchedMillis ?? DateTime.now().toUtc().millisecondsSinceEpoch;
    return VehiclesCompanion(
      id: Value(id),
      name: Value(name),
      plateNumber: Value(plateNumber),
      category: Value(category),
      seatCapacity: Value(seatCapacity),
      transmission: Value(transmission),
      bodyType: Value(bodyType),
      condition: Value(condition),
      availabilityTag: Value(availabilityTag),
      isPopular: Value(isPopular),
      pricePerDay: Value(pricePerDay),
      imageUrl: Value(imageUrl),
      heroImageUrl: Value(heroImageUrl),
      detailImageUrl: Value(detailImageUrl),
      isFavorite: Value(isFavorite),
      lastFetched: Value(nowMillis),
      updatedAt: Value(updatedAt ?? nowMillis),
    );
  }

  /// Konversi dari JSON backend API
  factory VehicleModel.fromJson(
    Map<String, dynamic> json, {
    bool isFavorite = false,
  }) {
    final extId =
        json['externalId']?.toString() ?? json['id']?.toString() ?? '';
    final rawName = json['name']?.toString() ?? 'Armada MobilJuragan';
    final rawCategory = json['category']?.toString() ?? 'MPV';
    final seating = json['seatingCapacity'] != null
        ? '${json['seatingCapacity']} Penumpang'
        : '7 Penumpang';
    final trans = json['transmission']?.toString() ?? 'Manual';
    final rawPlate = json['licensePlate']?.toString() ?? 'PA-MKQ';

    // Harga sewa harian dinamis dari API backend, dengan fallback estimasi resmi Merauke
    final apiPrice = json['pricePerDay'] ?? json['dailyPrice'];
    int rate = 400000;
    if (apiPrice != null) {
      rate = (apiPrice is num)
          ? apiPrice.round()
          : (num.tryParse(apiPrice.toString().trim())?.round() ?? 400000);
    } else {
      final upName = rawName.toUpperCase();
      if (upName.contains('FORTUNER')) {
        rate = 900000;
      } else if (upName.contains('HILUX')) {
        rate = 850000;
      } else if (upName.contains('INNOVA')) {
        rate = 600000;
      } else if (upName.contains('XPANDER')) {
        rate = 550000;
      } else if (upName.contains('RUSH') || upName.contains('TERIOS')) {
        rate = 500000;
      } else if (upName.contains('VELOZ')) {
        rate = 450000;
      } else if (upName.contains('CARRY') ||
          upName.contains('PICKUP') ||
          rawCategory.toUpperCase() == 'COMMERCIAL') {
        rate = 350000;
      }
    }

    // Normalisasi kategori armada
    String normalizedCategory = 'MPV';
    final catUpper = rawCategory.toUpperCase();
    if (catUpper == 'COMMERCIAL') {
      normalizedCategory = 'Commercial';
    } else if (catUpper == 'SUV') {
      normalizedCategory = 'SUV';
    } else if (catUpper == 'PICKUP') {
      normalizedCategory = 'Pickup';
    }

    String bodyType = 'MPV Keluarga';
    if (normalizedCategory == 'SUV') {
      bodyType = 'SUV Tangguh';
    } else if (normalizedCategory == 'Pickup') {
      bodyType = 'D-Cab Ekspedisi';
    } else if (normalizedCategory == 'Commercial') {
      bodyType = 'Pick-up Niaga';
    }

    /*
     * Foto yang diunggah admin lewat dashboard, kalau ada.
     *
     * Bentuknya path relatif seperti '/api/v1/media/<uuid>'. Nilainya masih
     * perlu digabung dengan alamat backend sebelum bisa dimuat.
     */
    final fotoServerMentah = json['imageUrl']?.toString();
    final fotoServer = (fotoServerMentah != null && fotoServerMentah.isNotEmpty)
        ? fotoServerMentah
        : null;

    // Pemetaan gambar aset lokal fallback
    String cardImg = 'assets/images/avanza_card.webp';
    String? heroImg = 'assets/images/avanza_hero.webp';
    String? detailImg = 'assets/images/avanza_detail.webp';

    if (extId.contains('fortuner') ||
        rawName.toUpperCase().contains('FORTUNER')) {
      cardImg = 'assets/images/fortuner_card.webp';
      heroImg = null;
      detailImg = 'assets/images/fortuner_card.webp';
    } else if (extId.contains('hilux') ||
        rawName.toUpperCase().contains('HILUX')) {
      cardImg = 'assets/images/hilux_card.webp';
      heroImg = null;
      detailImg = 'assets/images/hilux_card.webp';
    } else if (extId.contains('innova') ||
        rawName.toUpperCase().contains('INNOVA')) {
      cardImg = 'assets/images/innova_card.webp';
      heroImg = null;
      detailImg = 'assets/images/innova_card.webp';
    } else if (extId.contains('carry') ||
        rawName.toUpperCase().contains('CARRY')) {
      cardImg = 'assets/images/hilux_card.webp';
      heroImg = null;
      detailImg = 'assets/images/hilux_card.webp';
    }

    /* Status ketersediaan diturunkan dari operationalStatus dan pesanan aktif.
       IN_SERVICE muncul setelah sewa selesai (masa pemeriksaan), jadi unit tidak
       langsung dianggap bisa dipesan lagi. */
    final opStatus =
        json['operationalStatus']?.toString().toUpperCase() ?? 'AVAILABLE';
    final bookingsList = json['bookings'] as List<dynamic>?;
    final bool hasActiveBooking =
        bookingsList != null && bookingsList.isNotEmpty;

    final VehicleAvailability availability;
    if (opStatus == 'IN_SERVICE') {
      availability = VehicleAvailability.pemeriksaan;
    } else if (opStatus == 'MAINTENANCE') {
      availability = VehicleAvailability.perawatan;
    } else if (opStatus == 'UNAVAILABLE') {
      availability = VehicleAvailability.tidakTersedia;
    } else if (opStatus == 'BOOKED' || hasActiveBooking) {
      availability = VehicleAvailability.disewa;
    } else {
      availability = VehicleAvailability.tersedia;
    }

    /* Unit tersedia tetap membawa keterangan skema sewa supaya kartu tidak
       kehilangan konteks; status lain cukup memakai labelnya. */
    final calculatedAvailability = availability == VehicleAvailability.tersedia
        ? 'Tersedia • Lepas Kunci'
        : vehicleAvailabilityLabel(availability);

    return VehicleModel(
      id: extId,
      name: rawName,
      plateNumber: rawPlate,
      category: normalizedCategory,
      seatCapacity: seating,
      transmission: trans == 'AUTOMATIC' || trans == 'Matic'
          ? 'Matic'
          : 'Manual',
      bodyType: bodyType,
      condition: vehicleConditionLabel(availability),
      availabilityTag: calculatedAvailability,
      isPopular: rawName.toUpperCase().contains('AVANZA'),
      pricePerDay: rate,
      /*
       * Foto dari server menang atas aset lokal.
       *
       * Aset di bawah hanya cadangan untuk unit yang belum punya foto di
       * server. Dulu nilainya selalu dipakai apa pun isinya, sehingga foto yang
       * sudah diunggah admin tidak pernah tampil, dan semua unit menampilkan
       * gambar Avanza.
       */
      imageUrl: fotoServer ?? cardImg,
      heroImageUrl: fotoServer ?? heroImg,
      detailImageUrl: fotoServer ?? detailImg,
      isFavorite: isFavorite,
      lastFetched: DateTime.now().toUtc().millisecondsSinceEpoch,
    );
  }

  VehicleModel copyWith({
    String? id,
    String? name,
    String? plateNumber,
    String? category,
    String? seatCapacity,
    String? transmission,
    String? bodyType,
    String? condition,
    String? availabilityTag,
    bool? isPopular,
    int? pricePerDay,
    String? imageUrl,
    String? heroImageUrl,
    String? detailImageUrl,
    bool? isFavorite,
    int? lastFetched,
    int? updatedAt,
  }) {
    return VehicleModel(
      id: id ?? this.id,
      name: name ?? this.name,
      plateNumber: plateNumber ?? this.plateNumber,
      category: category ?? this.category,
      seatCapacity: seatCapacity ?? this.seatCapacity,
      transmission: transmission ?? this.transmission,
      bodyType: bodyType ?? this.bodyType,
      condition: condition ?? this.condition,
      availabilityTag: availabilityTag ?? this.availabilityTag,
      isPopular: isPopular ?? this.isPopular,
      pricePerDay: pricePerDay ?? this.pricePerDay,
      imageUrl: imageUrl ?? this.imageUrl,
      heroImageUrl: heroImageUrl ?? this.heroImageUrl,
      detailImageUrl: detailImageUrl ?? this.detailImageUrl,
      isFavorite: isFavorite ?? this.isFavorite,
      lastFetched: lastFetched ?? this.lastFetched,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}
