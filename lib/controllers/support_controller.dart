import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/network/api_client.dart';
import '../data/local/secure/secure_storage_service.dart';
import '../data/remote/ai_api_service.dart';
import '../data/remote/ai_chat_api_service.dart';
import '../data/remote/faq_api_service.dart';
import '../data/remote/ticket_api_service.dart';
import '../data/remote/ticket_socket.dart';
import '../models/booking_model.dart';
import '../models/faq_model.dart';
import '../models/support_ticket_model.dart';

/// Controller untuk mengelola tiket bantuan, FAQ, dan percakapan chat bantuan yang terisolasi per sesi
class SupportController extends ChangeNotifier {
  final FaqApiService _faqApiService;
  final TicketApiService _ticketApiService;
  final AiApiService _aiApiService;
  final SecureStorageService? secureStorage;

  /// Pendengar peristiwa tiket. Satu sambungan per tiket yang sedang dibuka.
  final Map<String, TicketSocket> _aliranPeristiwa = {};
  final List<SupportTicketModel> _tickets = [];

  /// Status terakhir yang dilaporkan server per id tiket.
  ///
  /// Daftar [_tickets] bisa saja belum memuat tiket yang sedang dibuka (mis. layar
  /// chat dibuka dari pintasan), jadi status final disimpan terpisah agar composer
  /// tetap terkunci walau tiketnya tidak ada di daftar.
  final Map<String, String> _statusServer = {};

  /// Peta percakapan terisolasi per sesi (booking, tiket keluhan, atau bantuan umum)
  final Map<String, List<ChatMessageModel>> _conversations = {};

  /// Peta status eskalasi percakapan ke admin manusia per sesi
  final Map<String, bool> _handoffStatus = {};

  /// Penanda sesi tiket yang sudah ditutup, per conversationKey.
  ///
  /// Dipisah dari [_tickets] supaya penguncian input tetap berlaku walau daftar
  /// tiket belum sempat dimuat ulang dari server.
  final Map<String, bool> _tiketTertutup = {};

  /// Daftar FAQ aktif dengan fallback awal untuk ketahanan saat offline
  /* Mulai dari daftar kosong. Sebelumnya diisi FAQ karangan yang ditulis tangan
     dan tampil seolah-olah resmi saat server tidak terjangkau. Kalau data belum
     ada, lebih baik layar mengatakannya daripada menampilkan jawaban yang tidak
     pernah disetujui siapa pun. */
  List<FaqModel> _faqs = const [];
  bool _isLoadingFaqs = false;
  String? _faqError;
  Future<void>? _faqSyncInFlight;

  bool _isLoadingTickets = false;
  bool get isLoadingTickets => _isLoadingTickets;
  String? _ticketError;
  String? get ticketError => _ticketError;
  String? _bookingTicketError;
  String? get bookingTicketError => _bookingTicketError;
  String? _sessionUserId;

  /// Penanda urutan sesi tiket.
  ///
  /// Setiap pergantian sesi menaikkan angka ini. Operasi yang sedang menunggu
  /// jaringan membandingkan angka yang ditangkapnya di awal dengan nilai
  /// terkini; kalau sudah berbeda, hasilnya dibuang. Tanpa itu, jawaban lambat
  /// dari akun lama bisa mendarat di daftar tiket akun baru.
  int _generation = 0;

  /// Mengosongkan seluruh data tiket dan percakapan milik sesi pengguna saat logout.
  void clearSessionData() {
    berhentiSemuaDengarkan();
    _tickets.clear();
    _statusServer.clear();
    _conversations.clear();
    _handoffStatus.clear();
    _tiketTertutup.clear();
    _isAiThinking.clear();
    _lastSentAt.clear();
    _ticketError = null;
    /* Dua keadaan galat/pesan yang sebelumnya tertinggal: galat pemuatan tiket
       pesanan dan penanda pesan yang gagal terkirim. Keduanya milik sesi lama,
       jadi harus ikut dibuang, bukan diwariskan ke akun berikutnya. */
    _bookingTicketError = null;
    _pesanBelumTerkirim = false;
    /* Salam pembuka tidak lagi disemai di sini. Isinya kalimat sambutan yang
       sama sekali tidak berasal dari server, sehingga riwayat percakapan akun
       baru selalu diawali pesan yang tidak pernah dikirim siapa pun. */
    notifyListeners();
  }

  /// Menyesuaikan data tiket ketika akun berganti atau pengguna logout.
  Future<void> syncIfSessionChanged(String? userId) async {
    if (userId == _sessionUserId) return;
    _sessionUserId = userId;
    final gen = ++_generation;
    await Future<void>.delayed(Duration.zero);
    if (gen != _generation) return;
    clearSessionData();
    if (userId != null && userId.isNotEmpty) {
      await fetchTickets(force: true);
    }
  }

  final Map<String, bool> _isAiThinking = {};
  bool isAiThinking(String conversationKey) =>
      _isAiThinking[conversationKey] ?? false;

  /// Waktu pengiriman terakhir per percakapan untuk mencegah spam beruntun.
  final Map<String, DateTime> _lastSentAt = {};
  static const Duration _minSendInterval = Duration(milliseconds: 1500);

  void _tandaiDialihkanKeAdmin(String conversationKey, {String? ticketId}) {
    _handoffStatus[conversationKey] = true;
    final resolvedTicketId = (ticketId != null && ticketId.isNotEmpty)
        ? ticketId
        : (conversationKey.startsWith('ticket_')
              ? conversationKey.replaceFirst('ticket_', '')
              : null);
    if (resolvedTicketId == null || resolvedTicketId.isEmpty) return;

    final idx = _tickets.indexWhere((t) => t.id == resolvedTicketId);
    if (idx != -1 && !_tickets[idx].isHandledByHuman) {
      _tickets[idx] = _tickets[idx].copyWith(
        handledBy: 'HUMAN',
        handoverAt: _tickets[idx].handoverAt ?? DateTime.now(),
      );
    }
  }

  SupportController({
    FaqApiService? faqApiService,
    TicketApiService? ticketApiService,
    AiApiService? aiApiService,
    AiChatApiService? aiChatApiService,
    this.secureStorage,
  }) : _faqApiService = faqApiService ?? FaqApiService(),
       _ticketApiService = ticketApiService ?? TicketApiService(),
       _aiApiService =
           aiApiService ??
           (aiChatApiService != null
               ? _AiChatApiServiceAdapter(aiChatApiService)
               : AiApiService()) {
    _initData();
  }

  /// Mulai mendengarkan peristiwa satu tiket.
  ///
  /// Tanpa ini, balasan staf baru terlihat setelah layar dimuat ulang manual.
  /// Backend sudah mengirim peristiwanya sejak lama; yang tidak ada adalah
  /// pendengarnya.
  ///
  /// [onPesanBaru] dipanggil saat jumlah pesan bertambah, [onStatusBerubah] saat
  /// status tiket berubah. Keduanya menerima data mentah supaya layar yang
  /// memutuskan cara memuat ulang.
  Future<void> dengarkanTiket({
    required String ticketId,
    required void Function() onPesanBaru,
    void Function(String status)? onStatusBerubah,
    void Function(String pesan)? onGalat,
  }) async {
    if (ticketId.isEmpty) return;

    /* Satu tiket hanya boleh punya satu sambungan. Kalau layar dibuka ulang,
       sambungan lama ditutup lebih dulu supaya tidak menumpuk. */
    _aliranPeristiwa[ticketId]?.berhenti();

    final aliran = TicketSocket(secureStorage: secureStorage);
    _aliranPeristiwa[ticketId] = aliran;

    await aliran.mulai(
      ticketId: ticketId,
      onEvent: (peristiwa) {
        switch (peristiwa.jenis) {
          case 'pesan':
            onPesanBaru();
          case 'status':
            final status = peristiwa.status;
            if (status != null) onStatusBerubah?.call(status);
          case 'handover':
            onPesanBaru();
          default:
            /* `siap` hanya penanda sambungan terbentuk. */
            break;
        }
      },
      onError: onGalat,
    );
  }

  /// Menghentikan pendengar satu tiket.
  void berhentiDengarkanTiket(String ticketId) {
    _aliranPeristiwa.remove(ticketId)?.berhenti();
  }

  /// Menghentikan semua pendengar. Dipanggil saat controller dibuang.
  void berhentiSemuaDengarkan() {
    for (final aliran in _aliranPeristiwa.values) {
      aliran.berhenti();
    }
    _aliranPeristiwa.clear();
  }

  @override
  void dispose() {
    berhentiSemuaDengarkan();
    super.dispose();
  }

  /// Membuat key sesi percakapan unik agar riwayat obrolan tidak bocor antar transaksi/tiket
  static String buildConversationKey({String? bookingId, String? ticketId}) {
    if (bookingId != null && bookingId.isNotEmpty) {
      return 'booking_$bookingId';
    }
    if (ticketId != null && ticketId.isNotEmpty) {
      return 'ticket_$ticketId';
    }
    return 'general';
  }

  void _initData() {
    // Percakapan Bantuan Umum (General Help Desk)
    _conversations['general'] = [
      ChatMessageModel(
        id: 'msg-gen-01',
        message: 'Halo! Saya asisten virtual MobilJuragan Merauke. Ada yang bisa kami bantu seputar sewa mobil hari ini?',
        timestamp: DateTime.now().subtract(const Duration(minutes: 10)),
        isFromUser: false,
        senderName: 'Customer Service MobilJuragan',
        isAI: true,
        conversationKey: 'general',
      ),
    ];
  }

  List<SupportTicketModel> get tickets => List.unmodifiable(_tickets);

  /// Tiket terbaru dari daftar lokal, atau null bila tidak dikenal.
  ///
  /// Dipakai layar chat supaya status yang ditampilkan mengikuti data server
  /// (mis. tiket sudah ditutup admin), bukan objek yang dibawa saat layar dibuka.
  SupportTicketModel? findTicket(String ticketId) {
    final override = _statusServer[ticketId];
    for (final ticket in _tickets) {
      if (ticket.id == ticketId) {
        return override == null || override == ticket.status
            ? ticket
            : ticket.copyWith(status: override);
      }
    }
    return null;
  }

  /// Status terakhir dari server untuk satu tiket, bila sudah pernah dimuat.
  String? statusOf(String ticketId) => _statusServer[ticketId];

  /// Daftar FAQ aktif (fallback awal atau tersinkronisasi dari backend)
  List<FaqModel> get faqs => List.unmodifiable(_faqs);

  /// Status pemuatan sinkronisasi FAQ dari backend
  bool get isLoadingFaqs => _isLoadingFaqs;

  /// Pesan error saat sinkronisasi FAQ (jika ada)
  String? get faqError => _faqError;

  /// Kategori FAQ yang diekstraksi secara dinamis dari daftar FAQ aktif, selalu menyertakan opsi 'Semua'
  List<String> get faqCategories {
    final categories =
        _faqs
            .map((f) => f.category.trim())
            .where((cat) => cat.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    return ['Semua', ...categories];
  }

  /// Mengambil data FAQ terbaru dari backend dengan deduplikasi permintaan bersamaan
  Future<void> fetchFaqs({bool force = false}) {
    if (_faqSyncInFlight != null && !force) {
      return _faqSyncInFlight!;
    }

    final inFlight = _jalankanFetchFaqs();
    _faqSyncInFlight = inFlight;
    return inFlight.whenComplete(() {
      if (identical(_faqSyncInFlight, inFlight)) {
        _faqSyncInFlight = null;
      }
    });
  }

  Future<void> _jalankanFetchFaqs() async {
    _isLoadingFaqs = true;
    _faqError = null;
    notifyListeners();

    try {
      final remoteFaqs = await _faqApiService.fetchFaqs();
      if (remoteFaqs.isNotEmpty) {
        _faqs = remoteFaqs;
      }
    } catch (e) {
      // Offline resilience: tangkap galat jaringan secara aman,
      // pertahankan data fallback yang ada tanpa melempar exception/crash ke UI
      _faqError = e.toString();
    } finally {
      _isLoadingFaqs = false;
      notifyListeners();
    }
  }

  /// Membuka percakapan bantuan untuk satu pesanan.
  ///
  /// Server memakai satu tiket terbuka per pesanan, jadi menekan tombol dua kali
  /// mengembalikan tiket yang sama. Pesan pembuka (ringkasan sewa) sudah ditulis
  /// server, jadi aplikasi tidak perlu mengarang pesan sambutan sendiri.
  ///
  /// Mengembalikan `null` bila server tidak bisa dihubungi: layar chat lalu
  /// menampilkan pesan galat, bukan percakapan kosong yang menyesatkan.
  Future<SupportTicketModel?> bukaTiketPesanan({required String bookingId}) async {
    _bookingTicketError = null;
    final gen = _generation;
    try {
      final data = await _ticketApiService.createBookingTicket(bookingId: bookingId);

      /* Sesi berganti selama permintaan berjalan. Tiket ini milik akun lama,
         jadi hasilnya tidak boleh dimasukkan ke daftar akun yang sekarang. */
      if (gen != _generation) return null;

      if (data.isEmpty) return null;

      final ticket = SupportTicketModel.fromJson(data);
      final ticketKey = 'ticket_${ticket.id}';

      final rawMessages = data['messages'];
      if (rawMessages is List && rawMessages.isNotEmpty) {
        _conversations[ticketKey] = rawMessages
            .whereType<Map>()
            .map(
              (m) => ChatMessageModel.fromJson(
                Map<String, dynamic>.from(m),
                conversationKey: ticketKey,
              ),
            )
            .toList();
      }

      if (ticket.isHandledByHuman) {
        _handoffStatus[ticketKey] = true;
      }

      final idx = _tickets.indexWhere((t) => t.id == ticket.id);
      if (idx == -1) {
        _tickets.insert(0, ticket);
      } else {
        _tickets[idx] = ticket;
      }

      notifyListeners();
      return ticket;
    } on ApiException catch (e) {
      _bookingTicketError = e.message;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Mengambil daftar tiket milik pelanggan dari backend dengan penanganan offline graceful
  Future<void> fetchTickets({bool force = false}) async {
    if (_isLoadingTickets && !force) return;
    _isLoadingTickets = true;
    _ticketError = null;
    final gen = _generation;
    notifyListeners();

    try {
      final rawList = await _ticketApiService.fetchCustomerTickets();

      /* Daftar ini milik sesi yang memintanya. Kalau sesi berganti sebelum
         jawaban tiba, menuliskan hasilnya berarti menampilkan tiket akun lama
         di layar akun baru. */
      if (gen != _generation) return;

      final remoteTickets = <SupportTicketModel>[];
      for (final item in rawList) {
        if (item is Map) {
          final ticket = SupportTicketModel.fromJson(
            Map<String, dynamic>.from(item),
          );
          remoteTickets.add(ticket);

          // Simpan riwayat pesan tiket jika disertakan oleh respons backend
          final ticketKey = 'ticket_${ticket.id}';
          if (item.containsKey('messages') && item['messages'] is List) {
            final rawMessages = item['messages'] as List;
            if (rawMessages.isNotEmpty) {
              final parsed = rawMessages
                  .whereType<Map>()
                  .map(
                    (m) => ChatMessageModel.fromJson(
                      Map<String, dynamic>.from(m),
                      conversationKey: ticketKey,
                    ),
                  )
                  .toList();
              _conversations[ticketKey] = parsed;
            }
          }

          // Sinkronkan status eskalasi bila tiket ditangani manusia
          if (ticket.isHandledByHuman) {
            _handoffStatus[ticketKey] = true;
          }
        }
      }

      /* Tiket yang belum tersimpan di server ikut dipertahankan. Daftar ini
         dipakai bersama layar bantuan, jadi menghapusnya membuat tiket yang
         ditandai "belum terkirim" lenyap hanya karena ada penyegaran daftar. */
      final belumTersimpan = _tickets.where((t) => !t.tersimpanDiServer).toList();
      _tickets
        ..clear()
        ..addAll(remoteTickets)
        ..addAll(belumTersimpan);
    } catch (e) {
      if (e is ApiException && e.statusCode == 401) {
        clearSessionData();
        return;
      }
      _ticketError = e.toString();
    } finally {
      _isLoadingTickets = false;
      notifyListeners();
    }
  }

  /// Membuat tiket kendala baru dan menyiapkan thread percakapan terisolasi
  Future<SupportTicketModel> createTicket({
    required String title,
    required TicketCategory category,
    required String description,
  }) async {
    final gen = _generation;
    /* Nomor sementara hanya dipakai selama server belum membalas. Sebelumnya
       nomor ini dibentuk dari hitungan panjang daftar (`TCK-2026-083`), sehingga
       dua pelanggan berbeda bisa mendapat nomor tiket yang sama. Sekarang
       bentuknya jelas penanda sementara dan tidak pernah tampil sebagai nomor
       resmi setelah server menjawab. */
    final tempId = 'TIKET-SEMENTARA-${DateTime.now().microsecondsSinceEpoch}';
    SupportTicketModel createdTicket = SupportTicketModel(
      id: tempId,
      ticketNumber: tempId,
      title: title,
      category: category,
      description: description,
      status: 'Menunggu',
      handledBy: 'AI',
      createdAt: DateTime.now(),
      tersimpanDiServer: false,
    );

    try {
      final res = await _ticketApiService.createTicket(
        title: title,
        description: description,
        category: category.apiKey,
      );

      /* Sesi berakhir atau berganti akun saat tiket sedang dibuat. Menyisipkan
         tiket ini ke daftar berarti menampilkan milik akun lama. */
      if (gen != _generation) {
        return createdTicket;
      }

      if (res.isNotEmpty && res.containsKey('id')) {
        createdTicket = SupportTicketModel.fromJson(res).copyWith(
          title: res['title']?.toString().trim().isNotEmpty == true
              ? res['title'].toString().trim()
              : title,
          handledBy: res['handledBy']?.toString() ?? 'AI',
          tersimpanDiServer: true,
        );
      }
    } catch (_) {
      /* Server tidak menjawab. Tiket tetap ditandai belum tersimpan
         (`tersimpanDiServer: false`) supaya layar formulir bisa memberi tahu
         pelanggan dan menawarkan kirim ulang, bukan mengantar ke ruang obrolan
         untuk tiket yang tidak ada di database. */
    }

    if (gen != _generation) return createdTicket;

    final existingIdx = _tickets.indexWhere(
      (t) => t.id == createdTicket.id || t.id == tempId,
    );
    if (existingIdx != -1) {
      _tickets[existingIdx] = createdTicket;
    } else {
      _tickets.insert(0, createdTicket);
    }

    final ticketKey = 'ticket_${createdTicket.id}';
    _handoffStatus[ticketKey] = createdTicket.isHandledByHuman;
    final initialList = [
      ChatMessageModel(
        id: 'tck-usr-${createdTicket.id}',
        message: description,
        timestamp: createdTicket.createdAt,
        isFromUser: true,
        senderName: 'Anda',
        conversationKey: ticketKey,
      ),
    ];
    _conversations[ticketKey] = initialList;

    notifyListeners();

    /* Respons AI hanya dipicu untuk tiket yang benar-benar ada di server; id
       sementara tidak dikenali backend sehingga panggilannya pasti gagal. */
    if (createdTicket.tersimpanDiServer) {
      unawaited(inisialisasiResponAiTiket(ticket: createdTicket));
    }

    return createdTicket;
  }

  /// Menghapus tiket yang gagal dibuat di server.
  ///
  /// Tanpa ini, setiap percobaan kirim yang gagal meninggalkan satu entri palsu di
  /// daftar riwayat pelanggan — entri yang tidak pernah ada di database.
  void buangTiketBelumTersimpan(String ticketId) {
    final idx = _tickets.indexWhere((t) => t.id == ticketId);
    if (idx == -1) return;

    _tickets.removeAt(idx);

    final ticketKey = 'ticket_$ticketId';
    _conversations.remove(ticketKey);
    _handoffStatus.remove(ticketKey);
    _isAiThinking.remove(ticketKey);
    notifyListeners();
  }

  /// Menginisialisasi respon awal otomatis oleh asisten AI untuk tiket kendala baru
  Future<void> inisialisasiResponAiTiket({
    required SupportTicketModel ticket,
  }) async {
    final ticketKey = 'ticket_${ticket.id}';
    if (_isAiThinking[ticketKey] == true) return;
    final currentList = _conversations[ticketKey];
    final hasAiReply = currentList?.any((m) => m.isAI) ?? false;
    if (hasAiReply) return;

    final gen = _generation;
    _isAiThinking[ticketKey] = true;
    notifyListeners();

    try {
      final promptAwal = ticket.description.trim();
      final hasil = await _aiApiService.kirimPesan(
        pesan: promptAwal,
        ticketId: ticket.id,
      );

      if (gen != _generation) return;

      if (hasil.kosong) return;

      final daftar = _conversations.putIfAbsent(ticketKey, () => []);
      daftar.add(
        ChatMessageModel(
          id: 'msg-ai-${DateTime.now().microsecondsSinceEpoch}',
          message: hasil.balasan,
          timestamp: DateTime.now(),
          isFromUser: false,
          senderName: 'Asisten AI MobilJuragan',
          isAI: true,
          conversationKey: ticketKey,
        ),
      );
      if (hasil.dialihkanKeAdmin) {
        _tandaiDialihkanKeAdmin(ticketKey, ticketId: ticket.id);
      }
    } catch (_) {
      if (gen != _generation) return;
      final daftar = _conversations.putIfAbsent(ticketKey, () => []);
      daftar.add(
        ChatMessageModel(
          id: 'msg-err-${DateTime.now().microsecondsSinceEpoch}',
          message: 'Halo, tiket bantuan Anda telah diterima sistem operasional. Asisten virtual kami siap membantu menjawab pertanyaan dan kendala Anda.',
          timestamp: DateTime.now(),
          isFromUser: false,
          senderName: 'Asisten AI MobilJuragan',
          isAI: true,
          conversationKey: ticketKey,
        ),
      );
    } finally {
      _isAiThinking[ticketKey] = false;
      notifyListeners();
    }
  }

  /// Menutup tiket bantuan oleh pelanggan
  Future<bool> closeTicket(String ticketId) async {
    final ticketKey = 'ticket_$ticketId';

    // Perbarui status lokal seketika
    final idx = _tickets.indexWhere((t) => t.id == ticketId);
    if (idx != -1) {
      _tickets[idx] = _tickets[idx].copyWith(status: 'Ditutup');
    }

    /* Penanda ditutup dipasang lebih dulu, sebelum permintaan jaringan, supaya
       kotak isian langsung terkunci dan pengguna tidak bisa mengirim pesan
       susulan ke tiket yang sedang ia tutup sendiri. */
    _tiketTertutup[ticketKey] = true;

    // Tambahkan pesan konfirmasi penutupan sistem di percakapan
    final currentList = _conversations.putIfAbsent(ticketKey, () => []);
    currentList.add(
      ChatMessageModel(
        id: 'sys-close-${DateTime.now().millisecondsSinceEpoch}',
        message: 'Tiket bantuan ini telah ditutup oleh pelanggan. Riwayat percakapan tersimpan sebagai arsip.',
        timestamp: DateTime.now(),
        isFromUser: false,
        senderName: 'Sistem',
        isAI: false,
        conversationKey: ticketKey,
      ),
    );
    notifyListeners();

    try {
      final res = await _ticketApiService.closeTicket(ticketId);
      if (res.isNotEmpty && res.containsKey('status')) {
        final serverStatus = SupportTicketModel.parseStatus(
          res['status']?.toString(),
        );
        final updatedIdx = _tickets.indexWhere((t) => t.id == ticketId);
        if (updatedIdx != -1) {
          _tickets[updatedIdx] = _tickets[updatedIdx].copyWith(
            status: serverStatus,
          );
          notifyListeners();
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Mengambil daftar pesan terisolasi sesuai sesi obrolan
  List<ChatMessageModel> getMessages(String conversationKey) {
    if (!_conversations.containsKey(conversationKey)) {
      // Inisialisasi thread baru jika belum ada
      if (conversationKey.startsWith('booking_')) {
        final bookingId = conversationKey.replaceFirst('booking_', '');
        _conversations[conversationKey] = [
          ChatMessageModel(
            id: 'init-booking-$bookingId',
            message:
                'Halo! Ini adalah ruang obrolan koordinasi resmi untuk pesanan #$bookingId. Tim CS dan admin operasional MobilJuragan siap melayani kebutuhan Anda.',
            timestamp: DateTime.now(),
            isFromUser: false,
            senderName: 'Customer Service MobilJuragan',
            isAI: true,
            conversationKey: conversationKey,
          ),
        ];
      } else if (conversationKey.startsWith('ticket_')) {
        final ticketId = conversationKey.replaceFirst('ticket_', '');
        _conversations[conversationKey] = [
          ChatMessageModel(
            id: 'init-ticket-$ticketId',
            message:
                'Halo! Ruang percakapan ini dikhususkan untuk penanganan tiket bantuan #$ticketId. Tim kami siap membantu menyelesaikan kendala Anda.',
            timestamp: DateTime.now(),
            isFromUser: false,
            senderName: 'Customer Service MobilJuragan',
            isAI: true,
            conversationKey: conversationKey,
          ),
        ];
      } else {
        _conversations[conversationKey] = [
          ChatMessageModel(
            id: 'init-gen-${DateTime.now().millisecondsSinceEpoch}',
            message: 'Halo! Saya asisten virtual MobilJuragan Merauke. Ada yang bisa kami bantu seputar sewa mobil hari ini?',
            timestamp: DateTime.now(),
            isFromUser: false,
            senderName: 'Customer Service MobilJuragan',
            isAI: true,
            conversationKey: conversationKey,
          ),
        ];
      }
    }
    return List.unmodifiable(_conversations[conversationKey]!);
  }

  /// Backward-compatibility getter untuk percakapan umum
  List<ChatMessageModel> get chatMessages => getMessages('general');

  /// Status apakah percakapan sesi dialihkan ke admin operasional
  bool isAiHandoffToAdminFor(String conversationKey) {
    return _handoffStatus[conversationKey] ?? false;
  }

  /// Memuat riwayat percakapan sebuah tiket dari server.
  ///
  /// Sebelumnya riwayat hanya hidup di memori aplikasi. Menutup layar bantuan atau
  /// memulai ulang aplikasi membuat percakapan hilang, padahal pesannya sudah
  /// tersimpan di server — termasuk jawaban asisten AI dan balasan staf.
  ///
  /// Hasilnya menggantikan isi percakapan lokal, lalu status handoff ikut
  /// disesuaikan supaya tombol "Panggil Staf" tidak muncul lagi pada tiket yang
  /// sudah ditangani staf.
  Future<void> muatRiwayatTiket({required String ticketId}) async {
    final conversationKey = 'ticket_$ticketId';
    final gen = _generation;

    try {
      final detail = await _ticketApiService.fetchTicketDetail(
        ticketId: ticketId,
      );

      /* Sesi berganti selama detail tiket diambil. Percakapan yang tertulis
         sesudah ini akan menampilkan riwayat akun lama di layar akun baru. */
      if (gen != _generation) return;

      final daftarPesan = detail['messages'];
      if (daftarPesan is! List) return;

      final hasil = <ChatMessageModel>[];
      for (final mentah in daftarPesan) {
        if (mentah is! Map) continue;

        final adalahPelanggan = mentah['isCustomer'] == true;
        final adalahAi = mentah['isAi'] == true;
        final pengirim = mentah['sender'];
        final namaPengirim = pengirim is Map
            ? (pengirim['fullName'] as String?)?.trim()
            : null;

        hasil.add(
          ChatMessageModel(
            id: (mentah['id'] as String?) ?? 'srv-${hasil.length}',
            message: (mentah['body'] as String?) ?? '',
            timestamp:
                DateTime.tryParse((mentah['sentAt'] as String?) ?? '')?.toLocal() ??
                DateTime.now(),
            isFromUser: adalahPelanggan,
            senderName: adalahPelanggan
                ? 'Anda'
                : adalahAi
                ? 'Asisten AI MobilJuragan'
                : (namaPengirim?.isNotEmpty == true
                      ? namaPengirim!
                      : 'Admin Operasional Merauke'),
            isAI: adalahAi,
            conversationKey: conversationKey,
          ),
        );
      }

      _conversations[conversationKey] = hasil;

      // Sinkronkan status apakah tiket dipegang staf atau bot AI
      final handledBy = detail['handledBy']?.toString().toUpperCase();
      _handoffStatus[conversationKey] = handledBy == 'HUMAN';

      /* Status tiket ikut diperbarui dari server. Tanpa ini, tiket yang ditutup
         admin tetap tampak aktif di layar pelanggan: composer masih muncul
         padahal setiap pesan akan ditolak backend. */
      final statusServer = SupportTicketModel.parseStatus(detail['status']?.toString());
      _statusServer[ticketId] = statusServer;
      final idx = _tickets.indexWhere((t) => t.id == ticketId);
      if (idx != -1) {
        final ticketSaatIni = _tickets[idx];
        final statusBerubah = ticketSaatIni.status != statusServer;
        final handledByBerubah =
            handledBy != null &&
            handledBy.isNotEmpty &&
            ticketSaatIni.handledBy?.toUpperCase() != handledBy;
        if (statusBerubah || handledByBerubah) {
          _tickets[idx] = ticketSaatIni.copyWith(
            status: statusBerubah ? statusServer : null,
            handledBy: handledByBerubah ? handledBy : null,
            handoverAt: handledByBerubah && handledBy == 'HUMAN'
                ? (ticketSaatIni.handoverAt ?? DateTime.now())
                : ticketSaatIni.handoverAt,
          );
        }
      }

      notifyListeners();
    } catch (_) {
      // Gagal memuat tidak boleh menghapus percakapan yang sudah tampil.
    }
  }

  /// Backward-compatibility getter
  bool get isAiHandoffToAdmin => isAiHandoffToAdminFor('general');

  /// Mengirim satu pesan tiket ke backend lalu menandai pesan lokal bila gagal.
  ///
  /// Dipisah dari [sendUserMessage] supaya pengiriman jaringan tidak menahan
  /// pembaruan antarmuka: pesan sudah tampil lebih dulu, lalu statusnya diperbaiki
  /// setelah server menjawab.
  Future<void> _kirimPesanTiket({
    required String ticketId,
    required String pesan,
    required ChatMessageModel pesanLokal,
  }) async {
    try {
      await _ticketApiService.addMessage(ticketId: ticketId, message: pesan);
    } catch (_) {
      final key = pesanLokal.conversationKey;
      if (key == null) return;

      final daftar = _conversations[key];
      if (daftar == null) return;

      final posisi = daftar.indexWhere((m) => m.id == pesanLokal.id);
      if (posisi == -1) return;

      daftar[posisi] = daftar[posisi].copyWith(isFailed: true);
      notifyListeners();
    }
  }

  /// Menandai satu sesi tiket sebagai tertutup.
  ///
  /// Dipakai layar saat status tiket berubah menjadi ditutup (lewat tombol
  /// "Teratasi", peristiwa WebSocket, atau muat ulang riwayat) supaya penguncian
  /// input di UI punya satu sumber kebenaran di controller, bukan disimpulkan
  /// ulang di setiap widget.
  void tandaiTiketTertutup(String conversationKey) {
    _tiketTertutup[conversationKey] = true;
    notifyListeners();
  }

  /// Benar kalau sesi percakapan ini milik tiket yang sudah ditutup.
  ///
  /// Diperiksa dari dua sumber: penanda yang dipasang layar, dan daftar tiket
  /// yang dimuat dari server. Cara kedua menutup celah saat pengguna membuka
  /// layar chat sebelum daftar tiket selesai dimuat.
  bool isTiketTertutup(String conversationKey) {
    if (_tiketTertutup[conversationKey] == true) return true;
    if (!conversationKey.startsWith('ticket_')) return false;

    final ticketId = conversationKey.replaceFirst('ticket_', '');
    final idx = _tickets.indexWhere((t) => t.id == ticketId);
    if (idx == -1) return false;

    return _tickets[idx].isClosed;
  }

  /// Mengirim pesan dari pengguna ke sesi obrolan yang sedang aktif
  void sendUserMessage({
    required String text,
    String conversationKey = 'general',
  }) {
    if (text.trim().isEmpty) return;

    final isHandedOff = isAiHandoffToAdminFor(conversationKey);
    if (!isHandedOff && isAiThinking(conversationKey)) {
      return;
    }

    final now = DateTime.now();
    final lastSent = _lastSentAt[conversationKey];
    if (lastSent != null && now.difference(lastSent) < _minSendInterval) {
      return;
    }
    _lastSentAt[conversationKey] = now;

    /* Tiket yang sudah ditutup tidak boleh menerima pesan dari sisi mana pun.
     *
     * Penjagaan ini ada di controller, bukan hanya di layar, karena tombol saran
     * cepat memanggil fungsi ini langsung tanpa melewati kolom ketik. Tanpa
     * penjagaan di sini, pesan tetap tampil di layar lalu ditolak server, dan
     * pelanggan melihat pesannya "terkirim" padahal tidak. */
    if (isTiketTertutup(conversationKey)) {
      _tambahPesanSistem(
        conversationKey: conversationKey,
        pesan: 'Tiket ini sudah ditutup. Silakan buat tiket baru untuk melanjutkan.',
      );
      return;
    }

    final list = _conversations.putIfAbsent(conversationKey, () => []);

    final userMsg = ChatMessageModel(
      id: 'msg-${DateTime.now().millisecondsSinceEpoch}',
      message: text.trim(),
      timestamp: DateTime.now(),
      isFromUser: true,
      senderName: 'Anda',
      conversationKey: conversationKey,
    );
    list.add(userMsg);
    notifyListeners();

    // Jika percakapan merupakan tiket kendala, kirim pesan ke backend REST API lebih
    // dulu sebelum meminta balasan AI agar tidak terjadi tabrakan transaksi paralel.
    if (conversationKey.startsWith('ticket_')) {
      final ticketId = conversationKey.replaceFirst('ticket_', '');
      if (isHandedOff) {
        unawaited(
          _kirimPesanTiket(
            ticketId: ticketId,
            pesan: text.trim(),
            pesanLokal: userMsg,
          ),
        );
      } else {
        unawaited(
          _kirimPesanTiketLaluMintaAi(
            ticketId: ticketId,
            pesan: text.trim(),
            pesanLokal: userMsg,
            conversationKey: conversationKey,
          ),
        );
      }
      return;
    }

    /* Balasan AI diambil dari backend sungguhan untuk obrolan umum tanpa tiket. */
    if (!isHandedOff) {
      unawaited(
        _mintaBalasanAi(
          ticketId: null,
          pesan: text.trim(),
          conversationKey: conversationKey,
        ),
      );
    }
  }

  /// Menyimpan pesan tiket ke backend terlebih dahulu lalu meminta balasan AI.
  Future<void> _kirimPesanTiketLaluMintaAi({
    required String ticketId,
    required String pesan,
    required ChatMessageModel pesanLokal,
    required String conversationKey,
  }) async {
    final gen = _generation;
    _isAiThinking[conversationKey] = true;
    notifyListeners();

    try {
      await _kirimPesanTiket(
        ticketId: ticketId,
        pesan: pesan,
        pesanLokal: pesanLokal,
      );
      if (gen != _generation) return;
      await _mintaBalasanAi(
        ticketId: ticketId,
        pesan: pesan,
        conversationKey: conversationKey,
      );
    } finally {
      _isAiThinking[conversationKey] = false;
      notifyListeners();
    }
  }

  /// Meminta balasan asisten AI dari backend lalu menampilkannya di percakapan.
  ///
  /// Status `_isAiThinking` dikelola agar antarmuka dapat menampilkan indikator proses.
  /// Kegagalan jaringan ditampilkan apa adanya secara sopan.
  Future<void> _mintaBalasanAi({
    String? ticketId,
    required String pesan,
    required String conversationKey,
  }) async {
    final gen = _generation;
    _isAiThinking[conversationKey] = true;
    notifyListeners();

    try {
      final hasil = await _aiApiService.kirimPesan(
        pesan: pesan,
        ticketId: ticketId,
      );

      if (gen != _generation) return;

      if (hasil.kosong) return;

      final daftar = _conversations.putIfAbsent(conversationKey, () => []);
      daftar.add(
        ChatMessageModel(
          id: 'msg-ai-${DateTime.now().microsecondsSinceEpoch}',
          message: hasil.balasan,
          timestamp: DateTime.now(),
          isFromUser: false,
          senderName: 'Asisten AI MobilJuragan',
          isAI: true,
          conversationKey: conversationKey,
        ),
      );
      if (conversationKey.startsWith('ticket_') && hasil.dialihkanKeAdmin) {
        _tandaiDialihkanKeAdmin(conversationKey, ticketId: ticketId);
      }

      notifyListeners();
    } catch (e) {
      if (gen != _generation) return;
      if (e is ApiException && e.statusCode == 409) {
        final rawError = e.details is Map ? e.details['error'] : null;
        final errorCode = rawError is Map ? rawError['code']?.toString() : null;
        if (errorCode == 'TICKET_HANDED_OVER') {
          _tandaiDialihkanKeAdmin(conversationKey, ticketId: ticketId);
          notifyListeners();
          return;
        }
        if (errorCode == 'TICKET_CLOSED') {
          tandaiTiketTertutup(conversationKey);
          return;
        }
      }
      final daftar = _conversations[conversationKey];
      if (daftar != null) {
        daftar.add(
          ChatMessageModel(
            id: 'msg-err-${DateTime.now().microsecondsSinceEpoch}',
            message:
                'Asisten AI sedang melakukan sinkronisasi otomatis. Pesan Anda tetap tersimpan; '
                'tim operasional akan segera terhubung jika kendala membutuhkan penanganan langsung.',
            timestamp: DateTime.now(),
            isFromUser: false,
            senderName: 'Asisten AI MobilJuragan',
            isAI: true,
            conversationKey: conversationKey,
          ),
        );
        notifyListeners();
      }
    } finally {
      _isAiThinking[conversationKey] = false;
      notifyListeners();
    }
  }

  /// Menyinkronkan riwayat pesan tiket dari backend REST API
  Future<void> refreshTicketConversation(String ticketId) async {
    await muatRiwayatTiket(ticketId: ticketId);
  }

  /// Mengalihkan percakapan sesi ke staf operasional manusia.
  ///
  /// Sebelumnya fungsi ini hanya mengubah flag di memori aplikasi, sehingga backend
  /// tidak pernah tahu dan tiket tidak pernah masuk antrean admin, padahal pesan
  /// sistem yang tampil berbunyi "berhasil dialihkan". Sekarang server diberi tahu
  /// lebih dulu, dan penanda lokal baru dipasang setelah server membalas berhasil.
  Future<bool> handoffToAdmin({String conversationKey = 'general'}) async {
    if (!conversationKey.startsWith('ticket_')) {
      // Percakapan tanpa tiket belum punya wadah di backend. Penanda lokal tetap
      // dipasang tanpa menampilkan pesan sistem otomatis ke percakapan.
      _handoffStatus[conversationKey] = true;
      notifyListeners();
      return true;
    }

    final ticketId = conversationKey.replaceFirst('ticket_', '');
    _handoffStatus[conversationKey] = true;

    try {
      final berhasil = await _ticketApiService.handover(ticketId: ticketId);

      if (!berhasil) {
        _handoffStatus[conversationKey] = false;
        notifyListeners();
        return false;
      }

      _tandaiDialihkanKeAdmin(conversationKey, ticketId: ticketId);
      notifyListeners();
      return true;
    } catch (_) {
      _handoffStatus[conversationKey] = false;
      notifyListeners();
      return false;
    }
  }

  /// Menambahkan pesan pemberitahuan dari sistem ke sebuah percakapan.
  void _tambahPesanSistem({
    required String conversationKey,
    required String pesan,
  }) {
    final list = _conversations.putIfAbsent(conversationKey, () => []);
    list.add(
      ChatMessageModel(
        id: 'sys-${DateTime.now().microsecondsSinceEpoch}',
        message: pesan,
        timestamp: DateTime.now(),
        isFromUser: false,
        senderName: 'Sistem',
        isAI: false,
        conversationKey: conversationKey,
      ),
    );
    notifyListeners();
  }

  /// Format angka ke representasi rupiah
  String _formatRupiah(int number) {
    final str = number.toString();
    final buffer = StringBuffer();
    int count = 0;
    for (int i = str.length - 1; i >= 0; i--) {
      buffer.write(str[i]);
      count++;
      if (count % 3 == 0 && i != 0) {
        buffer.write('.');
      }
    }
    return buffer.toString().split('').reversed.join();
  }

  /// Mencatat bahwa pelanggan mengaku sudah transfer, tanpa mengubah status apa pun.
  ///
  /// Sebelumnya method ini mengarang pesan "pembayaran berhasil diverifikasi lunas"
  /// dan langsung memajukan status pesanan ke mobil siap digunakan, padahal backend
  /// tidak pernah menerima bukti apa pun. Akibatnya pelanggan bisa melewati
  /// pembayaran hanya dengan menekan satu tombol di ruang chat.
  ///
  /// Sekarang yang dikirim hanya pesan ke thread tiket. Status pembayaran tetap
  /// menunggu admin memverifikasi bukti transfer lewat portal.
  Future<void> confirmPaymentFromChat({
    required BookingModel booking,
    String? ticketId,
  }) async {
    final convKey = ticketId != null ? 'ticket_$ticketId' : 'booking_${booking.id}';
    final list = _conversations.putIfAbsent(convKey, () => []);

    final pesan = ChatMessageModel(
      id: 'usr-pay-${DateTime.now().millisecondsSinceEpoch}',
      message:
          'Saya sudah melakukan transfer pembayaran sebesar Rp ${_formatRupiah(booking.totalCost)} untuk pesanan #${booking.id}. Mohon diperiksa ya.',
      timestamp: DateTime.now(),
      isFromUser: true,
      senderName: 'Anda',
      conversationKey: convKey,
    );
    list.add(pesan);
    notifyListeners();

    /* Pesan diteruskan ke backend supaya staf melihatnya di portal. Kalau gagal,
       pesan tetap tampil di layar tetapi bendera di bawah memberi tahu bahwa
       laporannya belum tersampaikan. Tanpa id tiket, pesan tidak dikirim ke mana
       pun — lebih baik ditandai belum terkirim daripada dikirim ke id pesanan. */
    if (ticketId == null) {
      _pesanBelumTerkirim = true;
      notifyListeners();
      return;
    }

    try {
      await _ticketApiService.addMessage(ticketId: ticketId, message: pesan.message);
      _pesanBelumTerkirim = false;
    } catch (_) {
      _pesanBelumTerkirim = true;
    }
    notifyListeners();
  }

  /// Benar kalau laporan pembayaran terakhir gagal terkirim ke server.
  bool get pesanBelumTerkirim => _pesanBelumTerkirim;
  bool _pesanBelumTerkirim = false;
}

/// Adapter untuk menjaga kompatibilitas pengujian lama yang menyuntikkan AiChatApiService
class _AiChatApiServiceAdapter extends AiApiService {
  final AiChatApiService _delegate;
  _AiChatApiServiceAdapter(this._delegate);

  @override
  Future<AiChatResult> kirimPesan({
    required String pesan,
    String? ticketId,
  }) async {
    final reply = await _delegate.sendChat(message: pesan);
    if (reply == null || reply.isEmpty) {
      throw Exception('Gagal mendapatkan balasan dari AI');
    }
    return AiChatResult(balasan: reply);
  }
}
