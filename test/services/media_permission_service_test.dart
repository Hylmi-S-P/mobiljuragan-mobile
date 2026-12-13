import 'package:flutter_test/flutter_test.dart';
import 'package:mobiljuragan_mobile/services/media_permission_service.dart';
import 'package:permission_handler/permission_handler.dart';

void main() {
  group('MediaPermissionService', () {
    test('mapPermissionStatus menerima granted dan limited sebagai granted', () {
      expect(
        MediaPermissionService.mapPermissionStatus(PermissionStatus.granted),
        MediaPermissionStatus.granted,
      );
      expect(
        MediaPermissionService.mapPermissionStatus(PermissionStatus.limited),
        MediaPermissionStatus.granted,
      );
    });

    test('mapPermissionStatus membedakan denied dan permanentlyDenied', () {
      expect(
        MediaPermissionService.mapPermissionStatus(PermissionStatus.denied),
        MediaPermissionStatus.denied,
      );
      expect(
        MediaPermissionService.mapPermissionStatus(
          PermissionStatus.permanentlyDenied,
        ),
        MediaPermissionStatus.permanentlyDenied,
      );
    });

    test('requestCameraPermission meneruskan hasil izin kamera', () async {
      final granted = await MediaPermissionService.requestCameraPermission(
        onRequest: () async => PermissionStatus.granted,
      );
      final denied = await MediaPermissionService.requestCameraPermission(
        onRequest: () async => PermissionStatus.denied,
      );
      final permanent = await MediaPermissionService.requestCameraPermission(
        onRequest: () async => PermissionStatus.permanentlyDenied,
      );

      expect(granted, MediaPermissionStatus.granted);
      expect(denied, MediaPermissionStatus.denied);
      expect(permanent, MediaPermissionStatus.permanentlyDenied);
    });
  });
}
