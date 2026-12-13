import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

/// Status izin kamera atau galeri untuk unggah dokumen dan bukti pembayaran.
enum MediaPermissionStatus {
  granted,
  denied,
  permanentlyDenied,
}

class MediaPermissionService {
  const MediaPermissionService._();

  static const MethodChannel _deviceChannel = MethodChannel(
    'id.mobiljuragan.mobiljuragan_mobile/device',
  );

  /// Mengambil versi API Android agar `READ_MEDIA_IMAGES` (API 33+) dan
  /// `READ_EXTERNAL_STORAGE` (API 32 ke bawah) tidak saling tertukar.
  static Future<int?> getAndroidSdkInt() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _deviceChannel.invokeMethod<int>('getAndroidSdkInt');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<MediaPermissionStatus> requestCameraPermission({
    Future<PermissionStatus> Function()? onRequest,
  }) async {
    if (kIsWeb) return MediaPermissionStatus.granted;
    final status = await (onRequest ?? Permission.camera.request)();
    return mapPermissionStatus(status);
  }

  static Future<MediaPermissionStatus> requestGalleryPermission({
    Future<int?> Function()? onGetSdkInt,
    Future<PermissionStatus> Function()? onRequestPhotos,
    Future<PermissionStatus> Function()? onRequestStorage,
  }) async {
    if (kIsWeb) return MediaPermissionStatus.granted;
    final requestPhotos = onRequestPhotos ?? Permission.photos.request;
    final requestStorage = onRequestStorage ?? Permission.storage.request;

    if (!Platform.isAndroid) {
      final status = await requestPhotos();
      return mapPermissionStatus(status);
    }

    final sdkInt = await (onGetSdkInt ?? getAndroidSdkInt)();
    if (sdkInt != null) {
      final status = sdkInt >= 33 ? await requestPhotos() : await requestStorage();
      return mapPermissionStatus(status);
    }

    final photosStatus = mapPermissionStatus(await requestPhotos());
    if (photosStatus == MediaPermissionStatus.granted) {
      return photosStatus;
    }
    return mapPermissionStatus(await requestStorage());
  }

  /// Android 14+ mengembalikan `limited` saat pengguna memilih sebagian foto.
  static MediaPermissionStatus mapPermissionStatus(PermissionStatus status) {
    if (status.isGranted || status.isLimited) {
      return MediaPermissionStatus.granted;
    }
    if (status.isPermanentlyDenied || status.isRestricted) {
      return MediaPermissionStatus.permanentlyDenied;
    }
    return MediaPermissionStatus.denied;
  }

  static Future<bool> openSettings() => openAppSettings();
}
