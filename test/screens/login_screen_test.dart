import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobiljuragan_mobile/controllers/auth_controller.dart';
import 'package:mobiljuragan_mobile/screens/auth/login_screen.dart';
import 'package:provider/provider.dart';

void main() {
  Widget buildTestApp({
    Future<bool> Function(Uri uri)? onLaunchUrl,
    Size viewport = const Size(320, 568),
    double textScale = 1.3,
  }) {
    return ChangeNotifierProvider<AuthController>(
      create: (_) => AuthController(),
      child: MaterialApp(
        builder: (context, widget) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            size: viewport,
            textScaler: TextScaler.linear(textScale),
          ),
          child: widget!,
        ),
        home: LoginScreen(onLaunchUrl: onLaunchUrl),
      ),
    );
  }

  testWidgets(
    'LoginScreen menampilkan subjudul pilihan cara masuk dan nomor CS resmi pada small phone',
    (WidgetTester tester) async {
      await tester.pumpWidget(buildTestApp());

      expect(
        find.text(
          'Masukkan nomor WhatsApp Anda yang terdaftar untuk memilih cara masuk.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('menerima kode masuk (OTP)'), findsNothing);

      await tester.ensureVisible(find.text('Hubungi CS'));
      await tester.tap(find.text('Hubungi CS'));
      await tester.pumpAndSettle();

      expect(find.text('Pusat Bantuan CS Merauke'), findsOneWidget);
      expect(find.text('+62 819-1977-5940'), findsOneWidget);
      expect(find.textContaining('812-4800-9921'), findsNothing);
    },
  );

  testWidgets(
    'Hubungi via WhatsApp membuka URI WhatsApp langsung dan fallback ke wa.me bila gagal',
    (WidgetTester tester) async {
      final dipanggil = <Uri>[];

      await tester.pumpWidget(
        buildTestApp(
          onLaunchUrl: (uri) async {
            dipanggil.add(uri);
            return uri.scheme == 'https';
          },
        ),
      );

      await tester.ensureVisible(find.text('Hubungi CS'));
      await tester.tap(find.text('Hubungi CS'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Hubungi via WhatsApp'));
      await tester.pumpAndSettle();

      expect(dipanggil, [
        Uri.parse('whatsapp://send?phone=6281919775940'),
        Uri.parse('https://wa.me/6281919775940'),
      ]);
      expect(find.textContaining('Tidak dapat membuka WhatsApp'), findsNothing);
    },
  );

  testWidgets(
    'Hubungi via WhatsApp menampilkan pesan bantuan bila tidak ada aplikasi yang bisa membuka URI',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        buildTestApp(
          onLaunchUrl: (_) async => false,
        ),
      );

      await tester.ensureVisible(find.text('Hubungi CS'));
      await tester.tap(find.text('Hubungi CS'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Hubungi via WhatsApp'));
      await tester.pumpAndSettle();

      expect(
        find.text(
          'Tidak dapat membuka WhatsApp. Hubungi CS di +62 819-1977-5940.',
        ),
        findsOneWidget,
      );
    },
  );
}
